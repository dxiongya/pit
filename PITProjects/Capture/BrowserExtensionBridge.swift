import AppKit
import Foundation
import Network
import Observation
import os
import SwiftUI

extension Notification.Name {
    static let pitOpenChromeExtensionSheet = Notification.Name("pit.openChromeExtensionSheet")
}

struct ChromeProfile: Identifiable, Hashable, Sendable {
    let directory: String
    let name: String
    let isActive: Bool

    var id: String { directory }
}

// MARK: - Captured Payload from Chrome Extension

struct BrowserCapturePayload: Codable, Sendable {
    let url: String
    let source: String?
    let title: String?
    let author: String?
    let handle: String?
    let text: String?
    let images: [String]?
    let poster: String?
    let hasVideo: Bool?
}

struct BrowserCaptureOutcome: Sendable {
    enum State: String, Sendable {
        case saved
        case duplicate
        case failed
    }

    let state: State
    let destination: String
    let summary: String
    let itemID: String?
}

// MARK: - Local Loopback HTTP Bridge (127.0.0.1:47891) + Chrome Extension Installer

@MainActor
@Observable
final class BrowserExtensionBridge {
    static let port: UInt16 = 47891
    private static let tokenDefaultsKey = "pit.extension.bridgeToken.v1"
    private static let syncedCountKey = "pit.extension.syncedCount.v1"

    private(set) var isListening = false
    private(set) var lastError: String?
    private(set) var isExtensionConnected = false
    private(set) var lastHeartbeat: Date?
    private(set) var syncedCount: Int = UserDefaults.standard.integer(forKey: syncedCountKey)
    private(set) var lastCapturedTitle: String?
    private(set) var lastCapturedDestination: String?
    private(set) var lastCapturedAt: Date?

    @ObservationIgnored private let library: ProjectLibrary
    @ObservationIgnored private weak var shelf: DesktopShelfController?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "local.pit.extension-bridge", qos: .userInitiated)
    @ObservationIgnored private let bridgeToken: String
    @ObservationIgnored private var heartbeatWatchdog: Task<Void, Never>?

    init(library: ProjectLibrary, shelf: DesktopShelfController) {
        self.library = library
        self.shelf = shelf
        if let existing = UserDefaults.standard.string(forKey: Self.tokenDefaultsKey), existing.count >= 24 {
            self.bridgeToken = existing
        } else {
            let fresh = Self.generateToken()
            UserDefaults.standard.set(fresh, forKey: Self.tokenDefaultsKey)
            self.bridgeToken = fresh
        }
    }

    var installDirectory: URL {
        URL.applicationSupportDirectory
            .appending(path: "PIT Projects", directoryHint: .isDirectory)
            .appending(path: "ChromeExtension", directoryHint: .isDirectory)
    }

    var isChromeInstalled: Bool {
        chromeAppURL != nil
    }

    /// Reads Chrome's Local State to list profiles (active/last-used first) so we can open chrome://extensions
    /// directly inside the user's chosen profile instead of triggering Chrome's "Who's using Chrome?" picker.
    func availableChromeProfiles() -> (profiles: [ChromeProfile], preferredDirectory: String?) {
        let localState = URL.applicationSupportDirectory
            .appending(path: "Google/Chrome/Local State")
        guard let data = try? Data(contentsOf: localState),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profileObj = root["profile"] as? [String: Any],
              let infoCache = profileObj["info_cache"] as? [String: [String: Any]] else {
            return ([], nil)
        }

        let lastUsed = profileObj["last_used"] as? String
        let activeList = Set((profileObj["last_active_profiles"] as? [String]) ?? [])

        var list: [ChromeProfile] = infoCache.map { dir, meta in
            let rawName = (meta["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let gaiaName = (meta["gaia_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let display = !rawName.isEmpty ? rawName : (!gaiaName.isEmpty ? gaiaName : dir)
            let isActive = (dir == lastUsed) || activeList.contains(dir)
            return ChromeProfile(directory: dir, name: display, isActive: isActive)
        }

        list.sort { a, b in
            if a.directory == lastUsed { return true }
            if b.directory == lastUsed { return false }
            if a.isActive != b.isActive { return a.isActive }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }

        let preferred = lastUsed ?? list.first?.directory
        return (list, preferred)
    }

    private var chromeAppURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")
            ?? [
                URL(fileURLWithPath: "/Applications/Google Chrome.app"),
                FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Google Chrome.app"),
            ].first(where: { FileManager.default.fileExists(atPath: $0.path) })
    }

    // MARK: - Lifecycle

    func start() {
        _ = try? syncExtensionFiles()
        guard listener == nil else { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: Self.port)!
            )
            let nwListener = try NWListener(using: params)
            nwListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        self.lastError = nil
                    case .failed(let error):
                        self.isListening = false
                        self.lastError = error.localizedDescription
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.isListening = false
                    default:
                        break
                    }
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            nwListener.start(queue: queue)
            listener = nwListener
        } catch {
            isListening = false
            lastError = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = nil
        isListening = false
    }

    // MARK: - Chrome Extension Bundle Sync & Guided Install

    /// Copies the bundled MV3 Chrome extension into ~/Library/Application Support/PIT Projects/ChromeExtension
    /// and writes a fresh local-only config.json containing the loopback port and per-device token.
    @discardableResult
    func syncExtensionFiles() throws -> URL {
        let dest = installDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        if let bundled = bundledExtensionURL() {
            let contents = try fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil)
            for srcItem in contents {
                let name = srcItem.lastPathComponent
                if name == "config.json" || name.hasPrefix(".") { continue }
                let targetItem = dest.appending(path: name)
                if fm.fileExists(atPath: targetItem.path) {
                    try fm.removeItem(at: targetItem)
                }
                try fm.copyItem(at: srcItem, to: targetItem)
            }
        }

        let config: [String: Any] = [
            "port": Int(Self.port),
            "token": bridgeToken,
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0",
        ]
        let configData = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try configData.write(to: dest.appending(path: "config.json"), options: .atomic)
        return dest
    }

    /// Syncs the extension folder, copies its path, reveals it in Finder, and opens chrome://extensions
    /// directly inside the selected Chrome profile (bypassing the multi-profile picker!).
    func launchChromeGuidedInstall(profileDirectory: String? = nil) {
        do {
            let folder = try syncExtensionFiles()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(folder.path, forType: .string)

            let resolvedProfile = profileDirectory ?? availableChromeProfiles().preferredDirectory

            // 1. Open chrome://extensions directly inside the target Chrome profile (skips Profile Picker!)
            if let chromeURL = chromeAppURL {
                let executable = chromeURL.appending(path: "Contents/MacOS/Google Chrome")
                if FileManager.default.isExecutableFile(atPath: executable.path) {
                    let proc = Process()
                    proc.executableURL = executable
                    var args: [String] = []
                    if let resolvedProfile, !resolvedProfile.isEmpty {
                        args.append("--profile-directory=\(resolvedProfile)")
                    }
                    args.append("chrome://extensions")
                    proc.arguments = args
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try? proc.run()
                } else {
                    NSWorkspace.shared.openApplication(at: chromeURL, configuration: .init())
                }
            }

            // 2. Highlight the unpacked ChromeExtension folder in Finder right alongside Chrome
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }

            library.showNotice("已打开 Chrome 扩展页并定位插件文件夹（路径已复制）")
        } catch {
            library.showNotice("准备 Chrome 插件失败：\(error.localizedDescription)")
        }
    }

    func revealExtensionFolder() {
        do {
            let folder = try syncExtensionFiles()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(folder.path, forType: .string)
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            library.showNotice("已定位插件文件夹并复制路径")
        } catch {
            library.showNotice(error.localizedDescription)
        }
    }

    private func bundledExtensionURL() -> URL? {
        if let res = Bundle.main.resourceURL?.appending(path: "PitChromeExtension", directoryHint: .isDirectory),
           FileManager.default.fileExists(atPath: res.appending(path: "manifest.json").path) {
            return res
        }
        return nil
    }

    // MARK: - HTTP Connection Handling (Background NW Queue)

    private nonisolated func accept(_ connection: NWConnection) {
        let token = bridgeToken
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data()) { [weak self] request in
            guard let self else {
                connection.cancel()
                return
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    connection.cancel()
                    return
                }
                let responseData = await self.route(request: request, expectedToken: token)
                connection.send(content: responseData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    self.queue.asyncAfter(deadline: .now() + 0.08) {
                        connection.cancel()
                    }
                })
            }
        }
    }

    private struct HTTPRequestData: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private nonisolated func receiveHTTPRequest(
        on connection: NWConnection,
        buffer: Data,
        completion: @escaping @Sendable (HTTPRequestData?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                completion(nil)
                return
            }
            var accumulated = buffer
            if let chunk, !chunk.isEmpty {
                accumulated.append(chunk)
            }
            if accumulated.count > 2_000_000 {
                completion(nil)
                return
            }

            if let parsed = Self.tryParseHTTPRequest(accumulated) {
                completion(parsed)
                return
            }

            if isComplete || error != nil {
                completion(Self.tryParseHTTPRequest(accumulated, allowIncompleteBody: true))
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: accumulated, completion: completion)
        }
    }

    private nonisolated static func tryParseHTTPRequest(_ data: Data, allowIncompleteBody: Bool = false) -> HTTPRequestData? {
        let sep = Data([13, 10, 13, 10]) // \r\n\r\n
        guard let range = data.range(of: sep) else { return nil }
        let headerData = data[..<range.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let bodyStart = range.upperBound
        let body = Data(data[bodyStart...])
        let expectedLength = Int(headers["content-length"] ?? "0") ?? 0
        if !allowIncompleteBody && body.count < expectedLength {
            return nil
        }
        let slicedBody = expectedLength > 0 ? Data(body.prefix(expectedLength)) : body
        return HTTPRequestData(method: method, path: path, headers: headers, body: slicedBody)
    }

    // MARK: - MainActor Request Routing

    private func route(request: HTTPRequestData?, expectedToken: String) async -> Data {
        guard let request else {
            return Self.httpJSONResponse(status: 400, payload: ["ok": false, "error": "Bad Request"])
        }

        if request.method == "OPTIONS" {
            return Self.httpOptionsResponse()
        }

        let destinationLabel = shelf?.resolvedDestination()?.label ?? library.currentTitle
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"

        if request.method == "GET" && (request.path == "/api/v1/ping" || request.path == "/api/v1/status") {
            let providedToken = request.headers["x-pit-token"] ?? ""
            let isAuthedExtension = (providedToken == expectedToken)
            if isAuthedExtension {
                markExtensionConnected(announceFirstConnect: !isExtensionConnected)
            }
            return Self.httpJSONResponse(status: 200, payload: [
                "ok": true,
                "app": "pit",
                "version": appVersion,
                "destination": destinationLabel,
                "syncedCount": syncedCount,
                "authorized": isAuthedExtension,
            ])
        }

        if request.method == "POST" && request.path == "/api/v1/capture" {
            let providedToken = request.headers["x-pit-token"] ?? ""
            guard providedToken == expectedToken else {
                return Self.httpJSONResponse(status: 401, payload: [
                    "ok": false,
                    "error": "Unauthorized extension token",
                ])
            }
            markExtensionConnected(announceFirstConnect: false)

            guard let payload = try? JSONDecoder().decode(BrowserCapturePayload.self, from: request.body) else {
                return Self.httpJSONResponse(status: 400, payload: [
                    "ok": false,
                    "error": "Invalid capture JSON",
                ])
            }

            let dest = shelf?.resolvedDestination()
            let outcome = library.ingestBrowserCapture(
                payload,
                intoProjectID: dest?.projectID,
                preferredGroupID: dest?.groupID
            )

            if outcome.state == .saved {
                syncedCount += 1
                UserDefaults.standard.set(syncedCount, forKey: Self.syncedCountKey)
            }
            if outcome.state == .saved || outcome.state == .duplicate {
                lastCapturedTitle = outcome.summary
                lastCapturedDestination = outcome.destination
                lastCapturedAt = Date()

                let isX = (payload.source == "x_bookmark")
                let isXHS = (payload.source == "xhs_share")
                let titleText = outcome.state == .duplicate
                    ? "已在「\(outcome.destination)」中"
                    : "已存入「\(outcome.destination)」"
                let subtitleText: String? = {
                    if isX {
                        if let handle = payload.handle, !handle.isEmpty {
                            return "\(handle) · X 书签"
                        }
                        return "X 书签已同步"
                    }
                    if isXHS {
                        if let author = payload.author, !author.isEmpty {
                            return "\(author) · 小红书"
                        }
                        return "小红书笔记已同步"
                    }
                    return outcome.summary.isEmpty ? nil : outcome.summary
                }()

                shelf?.showCaptureConfirmation(
                    title: titleText,
                    subtitle: subtitleText,
                    sourceIsX: isX
                )
            }

            return Self.httpJSONResponse(status: outcome.state == .failed ? 422 : 200, payload: [
                "ok": outcome.state != .failed,
                "status": outcome.state.rawValue,
                "destination": outcome.destination,
                "summary": outcome.summary,
                "syncedCount": syncedCount,
            ])
        }

        return Self.httpJSONResponse(status: 404, payload: ["ok": false, "error": "Not Found"])
    }

    private func markExtensionConnected(announceFirstConnect: Bool) {
        lastHeartbeat = Date()
        isExtensionConnected = true
        if announceFirstConnect {
            shelf?.showCaptureConfirmation(
                title: "Chrome 插件已连接",
                subtitle: "收藏 X 书签将自动存入 pit",
                sourceIsX: true
            )
        }
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = Task { @MainActor [weak self] in
            // Keep connected status active across normal browsing idle gaps (5 min window)
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled, let self else { return }
            if let last = self.lastHeartbeat, Date().timeIntervalSince(last) >= 295 {
                self.isExtensionConnected = false
            }
        }
    }

    private nonisolated static func httpOptionsResponse() -> Data {
        let headers = [
            "HTTP/1.1 204 No Content",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, X-Pit-Token",
            "Access-Control-Allow-Private-Network: true",
            "Content-Length: 0",
            "Connection: close",
        ].joined(separator: "\r\n") + "\r\n\r\n"
        return Data(headers.utf8)
    }

    private nonisolated static func httpJSONResponse(status: Int, payload: [String: Any]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":false}".utf8)
        let reason: String = switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 422: "Unprocessable Entity"
        default: "Error"
        }
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Headers: Content-Type, X-Pit-Token",
            "Access-Control-Allow-Private-Network: true",
            "Connection: close",
        ].joined(separator: "\r\n") + "\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        return out
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Chrome Extension Guided Install & Live Status Sheet

struct ChromeExtensionSheet: View {
    let bridge: BrowserExtensionBridge
    @Environment(\.dismiss) private var dismiss
    @State private var copiedPath = false
    @State private var chromeProfiles: [ChromeProfile] = []
    @State private var selectedProfileDir: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header + Live Status Pill
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(ProjectAppearance.selectionBlue.opacity(0.14))
                        .frame(width: 42, height: 42)
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(ProjectAppearance.selectionBlue)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Chrome 快捷收藏插件")
                            .font(.system(size: 15, weight: .semibold))
                        statusBadge
                    }
                    Text("在 X 点击书签或在小红书点击分享（🔗）即可自动存入 pit，并可在插件弹窗里分别开关。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            // Live Sync Summary (once connected or synced)
            if bridge.isExtensionConnected || bridge.syncedCount > 0 {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已累计自动同步 \(bridge.syncedCount) 条灵感")
                            .font(.system(size: 12.5, weight: .medium))
                        if let title = bridge.lastCapturedTitle, let dest = bridge.lastCapturedDestination {
                            Text("最近存入「\(dest)」：\(title)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.green.opacity(0.24), lineWidth: 0.7)
                )
            }

            // 2-Step Guided Chrome Installation Card
            VStack(alignment: .leading, spacing: 11) {
                Text("2 步快速安装到 Google Chrome")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                stepRow(
                    number: "1",
                    title: "点击下方按钮，自动打开 Chrome 扩展页并定位插件文件夹",
                    detail: "请先打开 Chrome 扩展页右上角的「开发者模式」开关。"
                )

                stepRow(
                    number: "2",
                    title: "把访达中选中的「ChromeExtension」文件夹直接拖进 Chrome 页面",
                    detail: "或点击「加载已解压的扩展程序」→ 按 ⌘⇧G 后 ⌘V 粘贴已复制的路径。"
                )

                if chromeProfiles.count > 1 {
                    HStack(spacing: 8) {
                        Text("目标 Chrome 资料")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("", selection: $selectedProfileDir) {
                            ForEach(chromeProfiles) { profile in
                                Text(profile.isActive ? "\(profile.name)（常用）" : profile.name)
                                    .tag(profile.directory)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .frame(maxWidth: 220)
                        Spacer()
                    }
                    .padding(.top, 2)
                }

                HStack(spacing: 8) {
                    Button {
                        bridge.launchChromeGuidedInstall(
                            profileDirectory: selectedProfileDir.isEmpty ? nil : selectedProfileDir
                        )
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.app.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(bridge.isChromeInstalled ? "一键安装到 Chrome" : "导出插件文件夹")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(ProjectAppearance.selectionBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()

                    Button {
                        bridge.revealExtensionFolder()
                        copiedPath = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedPath = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: copiedPath ? "checkmark" : "folder")
                                .font(.system(size: 11.5))
                            Text(copiedPath ? "已定位并复制路径" : "在访达中显示")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.primary.opacity(0.88))
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(ProjectAppearance.pillHover, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                .padding(.top, 2)
            }
            .padding(14)
            .background(ProjectAppearance.pill.opacity(0.55), in: RoundedRectangle(cornerRadius: 13, style: .continuous))

            // Footer technical status
            HStack(spacing: 6) {
                Circle()
                    .fill(bridge.isListening ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(bridge.isListening
                     ? "本地接收服务已就绪 (127.0.0.1:\(BrowserExtensionBridge.port))"
                     : "本地接收服务未启动\(bridge.lastError.map { "：\($0)" } ?? "")")
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 490)
        .onAppear {
            let loaded = bridge.availableChromeProfiles()
            chromeProfiles = loaded.profiles
            if selectedProfileDir.isEmpty {
                selectedProfileDir = loaded.preferredDirectory ?? ""
            }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(bridge.isExtensionConnected ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(bridge.isExtensionConnected ? "已连接 Chrome" : "等待安装")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(bridge.isExtensionConnected ? Color.green : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            (bridge.isExtensionConnected ? Color.green.opacity(0.14) : ProjectAppearance.pill),
            in: Capsule()
        )
    }

    private func stepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(number)
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(ProjectAppearance.selectionBlue.opacity(0.9), in: Circle())
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
