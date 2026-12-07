import AppKit
import AVFoundation

/// Lightweight actor-based semaphore bounding concurrent heavy file/thumbnail ingestion jobs.
private actor AsyncConcurrencyLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            running = max(0, running - 1)
        }
    }
}

/// Watches ⌘V inside the app window, classifies the pasteboard contents by rule,
/// inserts a `pending` item immediately, then processes it asynchronously.
/// Rule processing never drops content: failures degrade to a done item with
/// whatever metadata we managed to get.
final class PastePipeline: @unchecked Sendable {
    /// Posted (main thread) with `object` = message String when a paste can't be handled.
    static let unsupportedNotification = Notification.Name("PastePipelineUnsupported")

    private let store: ItemStore
    private let ai: any AIEnrichmentService
    private let directories: DatabaseManager.Directories
    private let readLinkPage: (@Sendable (String, LinkPage, LinkMetadata) -> Void)?
    private let ingestionLimiter = AsyncConcurrencyLimiter(limit: 4)
    private var eventMonitor: Any?

    init(store: ItemStore, ai: any AIEnrichmentService, directories: DatabaseManager.Directories,
         readLinkPage: (@Sendable (String, LinkPage, LinkMetadata) -> Void)? = nil) {
        self.store = store
        self.ai = ai
        self.directories = directories
        self.readLinkPage = readLinkPage
    }

    // MARK: - ⌘V monitoring

    @MainActor
    func startMonitoring() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command],
                  event.charactersIgnoringModifiers?.lowercased() == "v"
            else { return event }
            // Let real text fields handle their own paste (e.g. the search box).
            // (The ⌘K panel intercepts ⌘V itself; see SearchPanelController.)
            if NSApp.keyWindow?.firstResponder is NSTextView { return event }
            self.ingestFromPasteboard()
            return event
        }
    }

    // MARK: - Classification (synchronous rules, per SPEC)

    /// What the pasteboard currently holds, without ingesting it.
    /// Used by the ⌘K panel's clipboard preview card.
    enum ClipboardContent {
        case image(NSImage)
        case imageFile(name: String)
        case videoFile(name: String)
        case documentFile(name: String, ext: String)
        case link(URL)
        case text(String)
    }

    /// Inspects the pasteboard with the same rules as `ingestFromPasteboard`.
    /// Returns nil for empty/unsupported content (no preview card then).
    func peekPasteboard() -> ClipboardContent? {
        let pb = NSPasteboard.general
        // Check file URLs BEFORE .png/.tiff because Finder writes a generic file-icon .tiff alongside file URLs!
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            for url in urls {
                let ext = url.pathExtension.lowercased()
                let label = urls.count > 1 ? "\(url.lastPathComponent) 等 \(urls.count) 项" : url.lastPathComponent
                if MediaProcessing.imageExtensions.contains(ext) {
                    return .imageFile(name: label)
                }
                if MediaProcessing.videoExtensions.contains(ext) {
                    return .videoFile(name: label)
                }
                if MediaProcessing.documentExtensions.contains(ext) {
                    return .documentFile(name: label, ext: ext)
                }
            }
            return nil  // unsupported file type: never fall back to Finder's generic .tiff file icon
        }
        if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
           let image = MediaProcessing.downsampledImage(from: data, maxPixelSize: 360, preserveOriginalSize: true) {
            return .image(image)
        }
        if let string = pb.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty {
            if let url = Self.singleLineHTTPURL(string) {
                return .link(url)
            }
            return .text(string)
        }
        return nil
    }

    /// A scoped caller can choose and persist the item's destination at insert time.
    typealias SaveItem = (Item) throws -> Void

    @discardableResult
    func ingestFromPasteboard(_ pasteboard: NSPasteboard = .general, save: SaveItem? = nil) -> Bool {
        // Always check file URLs BEFORE raw image data: copying a file in Finder puts Finder's generic PNG/icon .tiff on the pasteboard too!
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            var ingestedAny = false
            for url in urls {
                if ingestFile(url, save: save) != nil {
                    ingestedAny = true
                }
            }
            return ingestedAny
        }

        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
           let image = NSImage(data: data) {
            let item = newPendingItem(type: .image)
            guard insert(item, save: save) else { return false }
            Task { await processImage(itemID: item.id, image: image, sourceURL: nil) }
            return true
        }

        guard let string = pasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else {
            if save != nil { notifyUnsupported("剪贴板没有可添加的内容") }
            return false
        }

        if let url = Self.singleLineHTTPURL(string) {
            var item = newPendingItem(type: .link)
            item.contentText = string
            item.title = url.host
            guard insert(item, save: save) else { return false }
            Task { await processLink(itemID: item.id, url: url) }
        } else {
            var item = newPendingItem(type: .text)
            item.contentText = string
            item.title = Self.textTitle(for: string)
            item.summary = Self.textSummary(for: string)
            item.status = .done
            guard insert(item, save: save) else { return false }
            Task { await ai.enrich(itemID: item.id) }
        }
        return true
    }

    /// Reuse the same staging and thumbnail path for paste, file import and recordings.
    @discardableResult
    func ingestFile(_ url: URL, save: SaveItem? = nil) -> Task<Bool, Never>? {
        let ext = url.pathExtension.lowercased()
        let type: ItemType
        let isDocument: Bool
        if MediaProcessing.imageExtensions.contains(ext) {
            type = .image
            isDocument = false
        } else if MediaProcessing.videoExtensions.contains(ext) {
            type = .video
            isDocument = false
        } else if MediaProcessing.documentExtensions.contains(ext) {
            type = .text
            isDocument = true
        } else {
            notifyUnsupported("暂不支持 .\(ext.isEmpty ? "未知" : ext) 类型的文件")
            return nil
        }

        var item = newPendingItem(type: type)
        item.title = url.deletingPathExtension().lastPathComponent
        if isDocument {
            item.summary = MediaProcessing.documentTypeLabel(for: ext)
        }
        guard insert(item, save: save) else { return nil }
        let itemID = item.id
        let failureStatus: ItemStatus = save == nil ? .done : .failed
        let limiter = ingestionLimiter
        return Task {
            await limiter.withPermit {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if isDocument {
                    return await self.processDocumentFile(itemID: itemID, url: url, failureStatus: failureStatus)
                }
                if type == .image {
                    return await self.processImageFile(itemID: itemID, url: url, failureStatus: failureStatus)
                }
                return await self.processVideoFile(itemID: itemID, url: url, failureStatus: failureStatus)
            }
        }
    }

    private func insert(_ item: Item, save: SaveItem?) -> Bool {
        do {
            if let save {
                try save(item)
            } else {
                try store.insertItem(item)
            }
            return true
        } catch {
            notifyUnsupported(error.localizedDescription)
            return false
        }
    }

    // MARK: - Async processing

    private func processImage(itemID: String, image: NSImage, sourceURL: String?) async {
        do {
            let fileURL = directories.files.appending(path: "\(itemID).png")
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: fileURL, options: .atomic)
            var thumbPath: String?
            if let encoded = MediaProcessing.thumbnail(for: image) {
                let thumbURL = directories.thumbs.appending(path: "\(itemID).\(encoded.ext)")
                if (try? encoded.data.write(to: thumbURL, options: .atomic)) != nil {
                    thumbPath = thumbURL.path
                }
            }
            try store.updateItem(id: itemID) {
                $0.filePath = fileURL.path
                $0.thumbPath = thumbPath
                if let sourceURL { $0.sourceURL = sourceURL }
                $0.status = .done
            }
        } catch {
            // Content is still represented by the DB row; mark it done rather than stuck.
            try? store.updateItem(id: itemID) { $0.status = .done }
        }
        await ai.enrich(itemID: itemID)
    }

    private func processImageFile(itemID: String, url: URL, failureStatus: ItemStatus) async -> Bool {
        do {
            let fileURL = try MediaProcessing.stageFile(from: url, into: directories.files, id: itemID)
            var thumbPath: String?
            if let encoded = MediaProcessing.thumbnail(forFileURL: fileURL) {
                let thumbURL = directories.thumbs.appending(path: "\(itemID).\(encoded.ext)")
                if (try? encoded.data.write(to: thumbURL, options: .atomic)) != nil {
                    thumbPath = thumbURL.path
                }
            }
            try store.updateItem(id: itemID) {
                $0.filePath = fileURL.path
                $0.thumbPath = thumbPath
                $0.title = url.deletingPathExtension().lastPathComponent
                $0.status = .done
            }
        } catch {
            try? store.updateItem(id: itemID) { $0.status = failureStatus }
            if failureStatus == .done { await ai.enrich(itemID: itemID) }
            return false
        }
        await ai.enrich(itemID: itemID)
        return true
    }

    private func processVideoFile(itemID: String, url: URL, failureStatus: ItemStatus) async -> Bool {
        do {
            let fileURL = try MediaProcessing.stageFile(from: url, into: directories.files, id: itemID)
            let thumbPath = await Self.firstFrameThumbnail(of: fileURL, id: itemID, into: directories.thumbs)
            try store.updateItem(id: itemID) {
                $0.filePath = fileURL.path
                $0.thumbPath = thumbPath
                $0.title = url.deletingPathExtension().lastPathComponent
                $0.status = .done
            }
        } catch {
            try? store.updateItem(id: itemID) { $0.status = failureStatus }
            if failureStatus == .done { await ai.enrich(itemID: itemID) }
            return false
        }
        await ai.enrich(itemID: itemID)
        return true
    }

    private func processDocumentFile(itemID: String, url: URL, failureStatus: ItemStatus) async -> Bool {
        do {
            let fileURL = try MediaProcessing.stageFile(from: url, into: directories.files, id: itemID)
            let ext = fileURL.pathExtension.lowercased()
            let textPreview = MediaProcessing.textIndexExtensions.contains(ext)
                ? MediaProcessing.readTextPreview(from: fileURL, maxBytes: 65_536)
                : nil
            let summary = MediaProcessing.documentSummary(for: fileURL, textPreview: textPreview)
            var thumbPath: String?
            if let encoded = await MediaProcessing.quickLookThumbnail(for: fileURL) {
                let thumbURL = directories.thumbs.appending(path: "\(itemID).\(encoded.ext)")
                if (try? encoded.data.write(to: thumbURL, options: .atomic)) != nil {
                    thumbPath = thumbURL.path
                }
            }
            try store.updateItem(id: itemID) {
                $0.filePath = fileURL.path
                $0.thumbPath = thumbPath
                $0.title = url.deletingPathExtension().lastPathComponent
                $0.contentText = textPreview
                $0.summary = summary
                $0.status = .done
            }
        } catch {
            try? store.updateItem(id: itemID) { $0.status = failureStatus }
            if failureStatus == .done { await ai.enrich(itemID: itemID) }
            return false
        }
        await ai.enrich(itemID: itemID)
        return true
    }

    private func processLink(itemID: String, url: URL) async {
        do {
            let limit = readLinkPage == nil ? LinkMetadataFetcher.metadataPageLimit : LinkMetadataFetcher.richPageLimit
            let page = try await LinkMetadataFetcher.page(at: url, limit: limit)
            let meta = LinkMetadataFetcher.metadata(in: page)
            readLinkPage?(itemID, page, meta)
            var thumbPath: String?
            if let imageURL = meta.imageURL {
                let thumbURL = directories.thumbs.appending(path: "\(itemID).jpg")
                if let downloaded = try? await LinkMetadataFetcher.downloadImage(imageURL, to: thumbURL),
                   downloaded {
                    thumbPath = thumbURL.path
                }
            }
            try store.updateItem(id: itemID) {
                if let title = meta.title, !title.isEmpty { $0.title = title }
                if let description = meta.description, !description.isEmpty { $0.summary = description }
                if let thumbPath { $0.thumbPath = thumbPath }
                $0.status = .done
            }
        } catch {
            // Degrade: host as title, no summary. Content (URL) is never lost.
            try? store.updateItem(id: itemID) {
                if $0.title == nil || $0.title?.isEmpty == true { $0.title = url.host }
                $0.status = .done
            }
        }
        await ai.enrich(itemID: itemID)
    }

    /// Extracts the first video frame via AVFoundation (no content understanding in phase one).
    private static func firstFrameThumbnail(of fileURL: URL, id: String, into thumbsDir: URL) async -> String? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: MediaProcessing.maxThumbEdge, height: MediaProcessing.maxThumbEdge)
        guard let cgImage = try? await generator.image(at: .zero).image,
              let encoded = MediaProcessing.encodeThumbnail(cgImage) else { return nil }
        let thumbURL = thumbsDir.appending(path: "\(id).\(encoded.ext)")
        guard (try? encoded.data.write(to: thumbURL, options: .atomic)) != nil else { return nil }
        return thumbURL.path
    }

    // MARK: - Helpers

    private func newPendingItem(type: ItemType) -> Item {
        let now = Date().timeIntervalSince1970
        return Item(id: UUID().uuidString,
                    type: type,
                    contentText: nil,
                    filePath: nil,
                    thumbPath: nil,
                    sourceURL: nil,
                    title: nil,
                    summary: nil,
                    collectionID: nil,  // routed by AI classify; falls back to Inbox there
                    status: .pending,
                    createdAt: now,
                    updatedAt: now)
    }

    static func singleLineHTTPURL(_ string: String) -> URL? {
        guard !string.contains("\n"), !string.contains(" "),
              let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    /// First non-empty line, trimmed to a short title.
    static func textTitle(for text: String) -> String {
        let firstLine = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "笔记"
        return String(firstLine.prefix(60))
    }

    /// Long texts get a truncated summary.
    static func textSummary(for text: String) -> String? {
        text.count > 140 ? String(text.prefix(140)) + "…" : nil
    }

    private func notifyUnsupported(_ message: String) {
        NotificationCenter.default.post(
            name: Self.unsupportedNotification,
            object: message)
    }
}
