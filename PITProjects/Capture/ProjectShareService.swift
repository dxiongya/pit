import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Share Link Types & Persistent Config

enum ShareExpiry: Int, CaseIterable, Identifiable, Sendable {
    case sevenDays = 604_800
    case thirtyDays = 2_592_000
    case permanent = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .sevenDays: "7 天有效（推荐）"
        case .thirtyDays: "30 天有效"
        case .permanent: "长期有效"
        }
    }

    var shortLabel: String {
        switch self {
        case .sevenDays: "7 天"
        case .thirtyDays: "30 天"
        case .permanent: "长期"
        }
    }
}

struct ShareRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let url: String
    let endpoint: String
    let itemCount: Int
    let createdAt: Date
    let expiresAt: Date?

    var isExpired: Bool {
        if let expiresAt { return expiresAt < Date() }
        return false
    }

    var expirySummary: String {
        guard let expiresAt else { return "长期有效" }
        let remaining = expiresAt.timeIntervalSinceNow
        if remaining <= 0 { return "已过期" }
        let days = Int(ceil(remaining / 86_400))
        if days <= 1 {
            let hours = max(1, Int(ceil(remaining / 3_600)))
            return "\(hours) 小时后过期"
        }
        return "\(days) 天后过期"
    }
}

enum ProjectShareError: LocalizedError {
    case missingEndpoint
    case missingToken
    case emptyItems
    case fileTooLarge(String)
    case serverError(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            "未配置分享服务器地址，请在「分享记录与设置」中填写 Worker URL。"
        case .missingToken:
            "未配置上传密钥，请在「分享记录与设置」中填写 SHARE_UPLOAD_TOKEN。"
        case .emptyItems:
            "没有可分享的素材。"
        case .fileTooLarge(let name):
            "文件「\(name)」超过 95 MB 上传限制。"
        case .serverError(let code, let detail):
            "分享服务返回错误 (\(code))：\(detail)"
        case .invalidResponse:
            "分享服务返回了无法解析的响应。"
        }
    }
}

enum ProjectShareConfig {
    static let defaultEndpoint = "https://pit-share.chongqiangchen.workers.dev"
    static let endpointKey = "pit.share.endpoint"
    static let tokenKey = "pit.share.token"
    static let historyKey = "pit.share.history.v1"

    static var endpoint: String {
        get {
            let raw = UserDefaults.standard.string(forKey: endpointKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let value = raw.isEmpty ? defaultEndpoint : raw
            return value.hasSuffix("/") ? String(value.dropLast()) : value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            UserDefaults.standard.set(cleaned, forKey: endpointKey)
        }
    }

    static var token: String {
        get {
            UserDefaults.standard.string(forKey: tokenKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tokenKey)
        }
    }

    static func loadHistory() -> [ShareRecord] {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let records = try? JSONDecoder().decode([ShareRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func saveHistory(_ records: [ShareRecord]) {
        let trimmed = Array(records.prefix(40))
        if let data = try? JSONEncoder().encode(trimmed) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}

// MARK: - Cloudflare Worker / xapi-workers Portable Share Client

struct ProjectShareService: Sendable {
    private static let maxUploadBytes = 95 * 1024 * 1024
    private static let imageCompressThresholdBytes = 4 * 1024 * 1024
    private static let userAgent = "pit-macOS/1.0"

    struct ShareInputItem: Sendable {
        let item: Item
        let tags: [String]
    }

    struct ManifestPayload: Encodable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        let ttlSeconds: Int
        let items: [ManifestItem]
    }

    struct ManifestItem: Encodable, Sendable {
        let id: String
        let type: String
        let title: String
        let summary: String
        let contentText: String
        let sourceURL: String
        let platform: String
        let mediaUrl: String
        let thumbUrl: String
        let fileName: String
        let mimeType: String
        let fileSize: Int64
        let duration: Double
        let tags: [String]
        let createdAt: String
    }

    private struct UploadResponse: Decodable {
        let ok: Bool
        let url: String?
        let error: String?
    }

    private struct CreateShareResponse: Decodable {
        let ok: Bool
        let id: String?
        let url: String?
        let expiresAt: String?
        let error: String?
    }

    struct HealthStatus: Decodable, Sendable {
        struct Bindings: Decodable, Sendable {
            let r2: Bool
            let kv: Bool
            let authConfigured: Bool
        }
        let ok: Bool
        let service: String?
        let version: String?
        let bindings: Bindings?
    }

    /// Uploads assets concurrently (max 4) and publishes a share manifest to KV.
    static func createShare(
        inputs: [ShareInputItem],
        title: String,
        expiry: ShareExpiry,
        endpoint: String,
        token: String,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> ShareRecord {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanEndpoint.isEmpty, URL(string: cleanEndpoint) != nil else {
            throw ProjectShareError.missingEndpoint
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw ProjectShareError.missingToken
        }
        let validInputs = Array(inputs.filter { $0.item.status != .pending }.prefix(200))
        guard !validInputs.isEmpty else {
            throw ProjectShareError.emptyItems
        }

        let shareId = generateShareID(length: 10)
        let total = validInputs.count
        onProgress?(0, total)

        let manifestItems = try await uploadAllItems(
            inputs: validInputs,
            shareId: shareId,
            endpoint: cleanEndpoint,
            token: cleanToken,
            onProgress: onProgress
        )

        let payload = ManifestPayload(
            id: shareId,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "pit 灵感分享" : title,
            subtitle: "",
            ttlSeconds: expiry.rawValue,
            items: manifestItems
        )

        let body = try JSONEncoder().encode(payload)
        var req = URLRequest(url: URL(string: "\(cleanEndpoint)/api/shares")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ProjectShareError.serverError(status, detail)
        }

        guard let parsed = try? JSONDecoder().decode(CreateShareResponse.self, from: data),
              parsed.ok,
              let finalID = parsed.id,
              let finalURL = parsed.url else {
            throw ProjectShareError.invalidResponse
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiresAt: Date? = parsed.expiresAt.flatMap { iso.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }

        return ShareRecord(
            id: finalID,
            title: payload.title,
            url: finalURL,
            endpoint: cleanEndpoint,
            itemCount: manifestItems.count,
            createdAt: Date(),
            expiresAt: expiresAt
        )
    }

    static func revokeShare(_ record: ShareRecord, token: String) async throws {
        let cleanEndpoint = record.endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEndpoint.isEmpty, let url = URL(string: "\(cleanEndpoint)/api/shares/\(record.id)") else {
            throw ProjectShareError.missingEndpoint
        }
        guard !cleanToken.isEmpty else {
            throw ProjectShareError.missingToken
        }

        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 25
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 404 else {
            let detail = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ProjectShareError.serverError(status, detail)
        }
    }

    static func checkHealth(endpoint: String) async throws -> HealthStatus {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanEndpoint)/health") else {
            throw ProjectShareError.missingEndpoint
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(data: data, encoding: .utf8) ?? "Unreachable"
            throw ProjectShareError.serverError(status, detail)
        }
        guard let parsed = try? JSONDecoder().decode(HealthStatus.self, from: data) else {
            throw ProjectShareError.invalidResponse
        }
        return parsed
    }

    // MARK: - Bounded Concurrent Per-Item Upload

    private static func uploadAllItems(
        inputs: [ShareInputItem],
        shareId: String,
        endpoint: String,
        token: String,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> [ManifestItem] {
        let total = inputs.count
        var results = Array<ManifestItem?>(repeating: nil, count: total)
        let maxConcurrency = 4
        var nextIndex = 0
        var completed = 0

        try await withThrowingTaskGroup(of: (Int, ManifestItem).self) { group in
            while nextIndex < min(maxConcurrency, total) {
                let idx = nextIndex
                let input = inputs[idx]
                nextIndex += 1
                group.addTask {
                    let built = try await prepareAndUpload(
                        input: input,
                        index: idx,
                        shareId: shareId,
                        endpoint: endpoint,
                        token: token
                    )
                    return (idx, built)
                }
            }

            while let (idx, built) = try await group.next() {
                results[idx] = built
                completed += 1
                onProgress?(completed, total)

                if nextIndex < total {
                    let nextIdx = nextIndex
                    let nextInput = inputs[nextIdx]
                    nextIndex += 1
                    group.addTask {
                        let nextBuilt = try await prepareAndUpload(
                            input: nextInput,
                            index: nextIdx,
                            shareId: shareId,
                            endpoint: endpoint,
                            token: token
                        )
                        return (nextIdx, nextBuilt)
                    }
                }
            }
        }

        return results.compactMap { $0 }
    }

    private static func prepareAndUpload(
        input: ShareInputItem,
        index: Int,
        shareId: String,
        endpoint: String,
        token: String
    ) async throws -> ManifestItem {
        let item = input.item
        let iso = ISO8601DateFormatter()
        let createdAtStr = iso.string(from: Date(timeIntervalSince1970: item.createdAt))

        var shareType = "text"
        var mediaUrl = ""
        var thumbUrl = ""
        var fileName = item.fileURL?.lastPathComponent ?? ""
        var mimeType = ""
        var fileSize: Int64 = 0
        var duration: Double = 0
        var sourceURL = item.sourceURL ?? ""
        var platform = ""
        var contentText = item.contentText ?? ""

        switch item.type {
        case .image:
            shareType = "image"
            if let sourceFile = item.fileURL ?? item.thumbURL,
               FileManager.default.fileExists(atPath: sourceFile.path) {
                let prepared = try prepareImageData(from: sourceFile)
                fileSize = Int64(prepared.data.count)
                mimeType = prepared.mimeType
                let key = String(format: "%03d_img.%@", index + 1, prepared.ext)
                mediaUrl = try await uploadBytes(
                    prepared.data,
                    shareId: shareId,
                    key: key,
                    contentType: prepared.mimeType,
                    endpoint: endpoint,
                    token: token
                )
            }

        case .video:
            shareType = "video"
            if let fileURL = item.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                let data = try readUploadableFile(at: fileURL)
                fileSize = Int64(data.count)
                let ext = fileURL.pathExtension.isEmpty ? "mp4" : fileURL.pathExtension.lowercased()
                mimeType = mimeTypeForExtension(ext)
                duration = await mediaDuration(for: fileURL)
                let key = String(format: "%03d_vid.%@", index + 1, ext)
                mediaUrl = try await uploadBytes(
                    data,
                    shareId: shareId,
                    key: key,
                    contentType: mimeType,
                    endpoint: endpoint,
                    token: token
                )
            }
            if let thumbFile = item.thumbURL, FileManager.default.fileExists(atPath: thumbFile.path) {
                let prepared = try prepareImageData(from: thumbFile)
                let key = String(format: "%03d_poster.%@", index + 1, prepared.ext)
                thumbUrl = try await uploadBytes(
                    prepared.data,
                    shareId: shareId,
                    key: key,
                    contentType: prepared.mimeType,
                    endpoint: endpoint,
                    token: token
                )
            }

        case .link:
            shareType = "link"
            if let url = item.contentText.flatMap(PastePipeline.singleLineHTTPURL) {
                sourceURL = url.absoluteString
                platform = platformLabel(for: url)
                contentText = ""
            }
            if let thumbFile = item.thumbURL, FileManager.default.fileExists(atPath: thumbFile.path) {
                let prepared = try prepareImageData(from: thumbFile)
                let key = String(format: "%03d_cover.%@", index + 1, prepared.ext)
                thumbUrl = try await uploadBytes(
                    prepared.data,
                    shareId: shareId,
                    key: key,
                    contentType: prepared.mimeType,
                    endpoint: endpoint,
                    token: token
                )
            }

        case .text:
            if item.isAudioFile, let fileURL = item.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                shareType = "audio"
                let data = try readUploadableFile(at: fileURL)
                fileSize = Int64(data.count)
                let ext = fileURL.pathExtension.isEmpty ? "m4a" : fileURL.pathExtension.lowercased()
                mimeType = mimeTypeForExtension(ext)
                duration = await mediaDuration(for: fileURL)
                let key = String(format: "%03d_voice.%@", index + 1, ext)
                mediaUrl = try await uploadBytes(
                    data,
                    shareId: shareId,
                    key: key,
                    contentType: mimeType,
                    endpoint: endpoint,
                    token: token
                )
            } else if item.isDocumentFile, let fileURL = item.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                let ext = fileURL.pathExtension.lowercased()
                shareType = (ext == "csv" || ext == "tsv") ? "csv" : "document"
                let data = try readUploadableFile(at: fileURL)
                fileSize = Int64(data.count)
                mimeType = mimeTypeForExtension(ext)
                let safeExt = ext.isEmpty ? "bin" : ext
                let key = String(format: "%03d_doc.%@", index + 1, safeExt)
                mediaUrl = try await uploadBytes(
                    data,
                    shareId: shareId,
                    key: key,
                    contentType: mimeType,
                    endpoint: endpoint,
                    token: token
                )
            } else {
                shareType = "text"
            }
        }

        return ManifestItem(
            id: item.id,
            type: shareType,
            title: item.title ?? "",
            summary: item.summary ?? "",
            contentText: contentText,
            sourceURL: sourceURL,
            platform: platform,
            mediaUrl: mediaUrl,
            thumbUrl: thumbUrl,
            fileName: fileName,
            mimeType: mimeType,
            fileSize: fileSize,
            duration: duration,
            tags: input.tags,
            createdAt: createdAtStr
        )
    }

    private static func uploadBytes(
        _ data: Data,
        shareId: String,
        key: String,
        contentType: String,
        endpoint: String,
        token: String
    ) async throws -> String {
        guard data.count <= maxUploadBytes else {
            throw ProjectShareError.fileTooLarge(key)
        }
        var comps = URLComponents(string: "\(endpoint)/api/upload")!
        comps.queryItems = [
            URLQueryItem(name: "shareId", value: shareId),
            URLQueryItem(name: "key", value: key),
        ]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data

        let (respData, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(data: respData, encoding: .utf8) ?? "Upload failed"
            throw ProjectShareError.serverError(status, detail)
        }
        guard let parsed = try? JSONDecoder().decode(UploadResponse.self, from: respData),
              parsed.ok,
              let url = parsed.url else {
            throw ProjectShareError.invalidResponse
        }
        return url
    }

    private static func readUploadableFile(at url: URL) throws -> Data {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if size > maxUploadBytes {
            throw ProjectShareError.fileTooLarge(url.lastPathComponent)
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// Keeps normal images lossless/original; transcodes huge (> 4 MB) non-GIF images into crisp 2400px JPEG for instant page loads.
    private static func prepareImageData(from url: URL) throws -> (data: Data, ext: String, mimeType: String) {
        let rawData = try readUploadableFile(at: url)
        let ext = url.pathExtension.lowercased()
        let keepRaw = ext == "gif" || ext == "webp" || ext == "svg" || rawData.count <= imageCompressThresholdBytes
        if keepRaw && !ext.isEmpty {
            return (rawData, ext, mimeTypeForExtension(ext))
        }

        if let source = CGImageSourceCreateWithData(rawData as CFData, nil) {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2400,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) {
                let out = NSMutableData()
                if let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
                    if CGImageDestinationFinalize(dest), out.length > 0, out.length < rawData.count {
                        return (out as Data, "jpg", "image/jpeg")
                    }
                }
            }
        }

        let fallbackExt = ext.isEmpty ? "jpg" : ext
        return (rawData, fallbackExt, mimeTypeForExtension(fallbackExt))
    }

    private static func mediaDuration(for url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        if let dur = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(dur)
            return secs.isFinite && secs > 0 ? secs : 0
        }
        return 0
    }

    private static func platformLabel(for url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        if host.contains("xiaohongshu") || host.contains("xhslink") { return "小红书" }
        if host == "x.com" || host.hasSuffix(".x.com") || host.contains("twitter.com") { return "X" }
        if host.contains("bilibili") || host.contains("b23.tv") { return "B站" }
        if host.contains("youtube") || host.contains("youtu.be") { return "YouTube" }
        if host.contains("figma.com") { return "Figma" }
        if host.contains("github.com") { return "GitHub" }
        if host.contains("dribbble.com") { return "Dribbble" }
        return host.replacingOccurrences(of: "www.", with: "")
    }

    private static func mimeTypeForExtension(_ ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "heic": "image/heic"
        case "svg": "image/svg+xml"
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        case "webm": "video/webm"
        case "m4a": "audio/mp4"
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "pdf": "application/pdf"
        case "csv": "text/csv; charset=utf-8"
        case "tsv": "text/tab-separated-values; charset=utf-8"
        case "txt": "text/plain; charset=utf-8"
        case "md": "text/markdown; charset=utf-8"
        case "json": "application/json; charset=utf-8"
        case "zip": "application/zip"
        default: "application/octet-stream"
        }
    }

    private static func generateShareID(length: Int) -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }
}

// MARK: - Share History & Worker Server Settings Sheet

struct ShareManagerSheet: View {
    let library: ProjectLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var endpoint: String = ProjectShareConfig.endpoint
    @State private var token: String = ProjectShareConfig.token
    @State private var showServerConfig: Bool = ProjectShareConfig.token.isEmpty
    @State private var testStatus: String?
    @State private var testing = false
    @State private var revokingID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("分享链接与服务器")
                        .font(.system(size: 15, weight: .semibold))
                    Text("通过 Cloudflare Worker + R2 快速生成只读分享页，兼容 xapi-workers")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showServerConfig.toggle()
                    }
                } label: {
                    Label(showServerConfig ? "收起设置" : "服务器设置", systemImage: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(ProjectAppearance.pill, in: Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            if showServerConfig {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Worker 地址")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("https://pit-share.xxx.workers.dev", text: $endpoint)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12).monospaced())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("上传密钥 (SHARE_UPLOAD_TOKEN)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        SecureField("输入 Worker Secret", text: $token)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12).monospaced())
                    }

                    HStack(spacing: 8) {
                        Button {
                            saveConfig()
                            testConnection()
                        } label: {
                            HStack(spacing: 5) {
                                if testing {
                                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                                }
                                Text("保存并测试连接")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .padding(.horizontal, 11)
                            .frame(height: 26)
                            .background(ProjectAppearance.selectionBlue, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(testing)

                        if let testStatus {
                            Text(testStatus)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                }
                .padding(12)
                .background(ProjectAppearance.pill.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Divider()

            if library.shareHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("还没有生成过分享链接")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("在任意素材、多选卡片或文件夹上右键，选择「生成分享链接」即可一键生成。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(library.shareHistory) { record in
                            shareRow(record)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }

            HStack {
                Text("当前服务：\(ProjectShareConfig.endpoint)")
                    .font(.system(size: 10.5).monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("完成") {
                    saveConfig()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 500)
    }

    private func shareRow(_ record: ShareRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text("\(record.itemCount) 项")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(ProjectAppearance.pill, in: Capsule())
                }
                HStack(spacing: 6) {
                    Text(record.url)
                        .font(.system(size: 10.5).monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(record.expirySummary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(record.isExpired ? .red : .secondary)
                }
            }

            Spacer(minLength: 6)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.url, forType: .string)
                library.showNotice("已复制分享链接")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11.5))
                    .frame(width: 26, height: 26)
                    .background(ProjectAppearance.pill, in: Circle())
            }
            .buttonStyle(.plain)
            .help("复制链接")

            Button {
                if let url = URL(string: record.url) {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11.5))
                    .frame(width: 26, height: 26)
                    .background(ProjectAppearance.pill, in: Circle())
            }
            .buttonStyle(.plain)
            .help("在浏览器打开")

            Button {
                revokingID = record.id
                Task {
                    await library.revokeShare(record)
                    revokingID = nil
                }
            } label: {
                if revokingID == record.id {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 26, height: 26)
                } else {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.red.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .background(ProjectAppearance.pill, in: Circle())
                }
            }
            .buttonStyle(.plain)
            .disabled(revokingID != nil)
            .help("撤销分享并删除云端文件")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ProjectAppearance.pill.opacity(0.45), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func saveConfig() {
        ProjectShareConfig.endpoint = endpoint
        ProjectShareConfig.token = token
    }

    private func testConnection() {
        testing = true
        testStatus = "连接中…"
        let target = endpoint
        Task {
            do {
                let status = try await ProjectShareService.checkHealth(endpoint: target)
                let ready = status.ok && (status.bindings?.r2 == true) && (status.bindings?.kv == true)
                testStatus = ready ? "连接正常（R2 + KV 已就绪）" : "已连通，但缺少 R2/KV 绑定"
            } catch {
                testStatus = error.localizedDescription
            }
            testing = false
        }
    }
}
