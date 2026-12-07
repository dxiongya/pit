import Foundation

struct ProjectLinkPreview: Codable, Sendable {
    struct Attachment: Codable, Sendable, Identifiable {
        enum Kind: String, Codable, Sendable { case image, video }

        let kind: Kind
        let url: URL
        let poster: URL?
        var id: URL { url }
    }

    struct OutboundLink: Codable, Sendable, Identifiable {
        let title: String
        let url: URL
        var id: URL { url }
    }

    struct QuotedPost: Codable, Sendable {
        let author: String?
        let handle: String?
        let text: String?
        let source: URL?
    }

    let title: String?
    let author: String?
    let handle: String?
    let text: String?
    let source: URL
    let attachments: [Attachment]
    let links: [OutboundLink]
    let quoted: QuotedPost?

    init(title: String?, author: String?, handle: String?, text: String?,
         source: URL, attachments: [Attachment], links: [OutboundLink],
         quoted: QuotedPost? = nil) {
        self.title = title
        self.author = author
        self.handle = handle
        self.text = text
        self.source = source
        self.attachments = attachments
        self.links = links
        self.quoted = quoted
    }
}

enum ProjectLinkReader {
    static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
    static let mobileBrowserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    static func read(_ url: URL) async throws -> ProjectLinkPreview {
        let source = XPostReader.publicPostURL(url) ?? url
        if let attachment = directAttachment(at: source) {
            return preview(source: source, attachments: [attachment])
        }

        let page: LinkPage
        do {
            page = try await fetchBrowserPage(at: source, limit: LinkMetadataFetcher.richPageLimit)
        } catch {
            try Task.checkCancellation()
            if XPostReader.postID(for: source) != nil {
                if let syn = try? await XPostReader.syndicationPost(at: source) { return syn }
                return try await XPostReader.embeddedText(at: source)
            }
            throw error
        }

        let metadata = richMetadata(in: page)
        if let parsed = preview(from: page, metadata: metadata) { return parsed }

        let image = metadata.imageURL
        if let postURL = XPostReader.publicPostURL(page.url) ?? XPostReader.publicPostURL(source) {
            try Task.checkCancellation()
            if let syn = try? await XPostReader.syndicationPost(at: postURL) { return syn }
            if let embedded = try? await XPostReader.embeddedText(at: postURL) {
                let attachments = metadata.videoURL.map { [ProjectLinkPreview.Attachment(kind: .video, url: $0, poster: image)] }
                    ?? image.map { [ProjectLinkPreview.Attachment(kind: .image, url: $0, poster: nil)] } ?? []
                return ProjectLinkPreview(title: nil, author: embedded.author, handle: embedded.handle,
                                          text: embedded.text, source: postURL, attachments: attachments,
                                          links: embedded.links)
            }
        }

        guard let fallback = webpagePreview(metadata, source: page.url) else {
            throw URLError(.cannotParseResponse)
        }
        return fallback
    }

    static func preview(from page: LinkPage, metadata: LinkMetadata) -> ProjectLinkPreview? {
        if let attachment = directAttachment(at: page.url, mimeType: page.mimeType) {
            return preview(source: page.url, attachments: [attachment])
        }
        if let post = XPostReader.publicPostURL(page.url) {
            return XPostReader.parse(page.html, source: post)
        }
        if XHSReader.isXHSHost(page.url), let note = XHSReader.parse(page.html, source: page.url, metadata: metadata) {
            return note
        }
        return webpagePreview(metadata, source: page.url)
    }

    /// Fetches a page with a standard Safari User-Agent & Accept-Language so Xiaohongshu (mobile H5), X, and modern sites return full OG / hydrated HTML.
    static func fetchBrowserPage(at url: URL, limit: Int) async throws -> LinkPage {
        var request = URLRequest(url: url, timeoutInterval: 10)
        let ua = XHSReader.isXHSHost(url) ? mobileBrowserUserAgent : browserUserAgent
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        defer { bytes.task.cancel() }
        if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        let responseURL = response.url ?? url
        let mimeType = response.mimeType?.lowercased()
        if let mimeType, !mimeType.hasPrefix("text/"), mimeType != "application/xhtml+xml" {
            return LinkPage(url: responseURL, mimeType: mimeType, html: "")
        }

        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= limit { break }
        }
        return LinkPage(url: responseURL, mimeType: mimeType, html: String(decoding: data, as: UTF8.self))
    }

    /// Extends LinkMetadataFetcher.metadata with twitter:image / description fallbacks.
    static func richMetadata(in page: LinkPage) -> LinkMetadata {
        var meta = LinkMetadataFetcher.metadata(in: page)
        if meta.imageURL == nil {
            meta.imageURL = firstMetaContent(names: ["twitter:image", "twitter:image:src", "og:image:secure_url"], in: page.html)
                .flatMap { LinkMetadataFetcher.webURL($0, relativeTo: page.url) }
        }
        if meta.description == nil {
            meta.description = firstMetaContent(names: ["twitter:description", "description"], in: page.html)?.decodingHTMLEntities
        }
        if meta.title == nil {
            meta.title = firstMetaContent(names: ["twitter:title"], in: page.html)?.decodingHTMLEntities
        }
        return meta
    }

    private static func firstMetaContent(names: [String], in html: String) -> String? {
        guard let tagRegex = try? NSRegularExpression(pattern: #"<meta\b[^>]*>"#, options: .caseInsensitive) else { return nil }
        let ns = html as NSString
        for match in tagRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range)
            guard let key = attr("property", in: tag) ?? attr("name", in: tag),
                  names.contains(key.lowercased()),
                  let content = attr("content", in: tag),
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            return content
        }
        return nil
    }

    private static func attr(_ name: String, in tag: String) -> String? {
        let pattern = name + #"\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = tag as NSString
        guard let m = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<m.numberOfRanges where m.range(at: i).location != NSNotFound {
            return ns.substring(with: m.range(at: i))
        }
        return nil
    }

    private static func webpagePreview(_ metadata: LinkMetadata, source: URL) -> ProjectLinkPreview? {
        let image = metadata.imageURL
        var attachments = [ProjectLinkPreview.Attachment]()
        if let video = metadata.videoURL {
            attachments.append(.init(kind: .video, url: video, poster: image))
        } else if let image {
            attachments.append(.init(kind: .image, url: image, poster: nil))
        }
        guard metadata.title != nil || metadata.description != nil || !attachments.isEmpty else { return nil }
        return preview(source: source, title: metadata.title, text: metadata.description, attachments: attachments)
    }

    private static func directAttachment(at url: URL, mimeType: String? = nil) -> ProjectLinkPreview.Attachment? {
        let ext = url.pathExtension.lowercased()
        if mimeType?.hasPrefix("image/") == true || MediaProcessing.imageExtensions.contains(ext) {
            return .init(kind: .image, url: url, poster: nil)
        }
        if mimeType?.hasPrefix("video/") == true || mimeType?.contains("mpegurl") == true
            || LinkMetadataFetcher.isVideoURL(url) {
            return .init(kind: .video, url: url, poster: nil)
        }
        return nil
    }

    private static func preview(source: URL, title: String? = nil, text: String? = nil,
                                attachments: [ProjectLinkPreview.Attachment]) -> ProjectLinkPreview {
        .init(title: title, author: nil, handle: nil, text: text,
              source: source, attachments: attachments, links: [])
    }
}

// MARK: - Xiaohongshu / RedNote Rich Parser (xhslink.cn & xiaohongshu.com)

enum XHSReader {
    static func isXHSHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host.contains("xiaohongshu.com") || host.contains("xhslink.com") || host.contains("xhslink.cn")
    }

    static func parse(_ html: String, source: URL, metadata: LinkMetadata) -> ProjectLinkPreview? {
        var title = cleanXHSTitle(metadata.title)
        var text = metadata.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        var author: String?
        var attachments: [ProjectLinkPreview.Attachment] = []
        var seenURLs = Set<URL>()

        // 1. Try parsing hydrated JSON inside window.__INITIAL_STATE__
        if let stateJSON = extractInitialStateJSON(from: html),
           let data = stateJSON.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let noteObj = findNoteDictionary(in: root) {
            if let noteTitle = (noteObj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !noteTitle.isEmpty {
                title = noteTitle
            }
            if let desc = (noteObj["desc"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                text = desc.replacingOccurrences(of: "[话题]#", with: "")
            }
            if let user = noteObj["user"] as? [String: Any],
               let nick = ((user["nickName"] as? String) ?? (user["nickname"] as? String))?
                   .trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
                author = nick
            }

            // Collect first image URL early so video posters use the note cover instead of empty OG
            var coverPoster: URL? = metadata.imageURL
            var galleryImages: [URL] = []
            if let imageList = noteObj["imageList"] as? [[String: Any]] {
                for entry in imageList {
                    let infoURL = (entry["infoList"] as? [[String: Any]])?
                        .first(where: { ($0["imageScene"] as? String) == "H5_DTL" })?["url"] as? String
                    let raw = (entry["urlDefault"] as? String)
                        ?? (entry["url"] as? String)
                        ?? infoURL
                        ?? (entry["urlPre"] as? String)
                    if let raw, let imgURL = normalizeImageURL(raw), !galleryImages.contains(imgURL) {
                        galleryImages.append(imgURL)
                    }
                }
                if coverPoster == nil { coverPoster = galleryImages.first }
            }

            // Video stream if present
            if let video = noteObj["video"] as? [String: Any],
               let media = video["media"] as? [String: Any],
               let stream = media["stream"] as? [String: Any] {
                let h264 = (stream["h264"] as? [[String: Any]]) ?? []
                if let master = h264.first?["masterUrl"] as? String,
                   let vURL = normalizeImageURL(master), seenURLs.insert(vURL).inserted {
                    attachments.append(.init(kind: .video, url: vURL, poster: coverPoster))
                }
            }

            // Full multi-image gallery
            for imgURL in galleryImages where seenURLs.insert(imgURL).inserted {
                attachments.append(.init(kind: .image, url: imgURL, poster: nil))
            }
        }

        // 2. Fallback to OG image/video if __INITIAL_STATE__ was gated
        if attachments.isEmpty {
            if let video = metadata.videoURL {
                attachments.append(.init(kind: .video, url: video, poster: metadata.imageURL))
            } else if let img = metadata.imageURL {
                attachments.append(.init(kind: .image, url: img, poster: nil))
            }
        }

        guard title != nil || text != nil || !attachments.isEmpty else { return nil }
        return ProjectLinkPreview(
            title: title,
            author: author,
            handle: nil,
            text: text,
            source: source,
            attachments: attachments,
            links: []
        )
    }

    private static func cleanXHSTitle(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        for suffix in [" - 小红书", " - rednote", " - RedNote"] {
            if title.hasSuffix(suffix) {
                title.removeLast(suffix.count)
            }
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeImageURL(_ raw: String) -> URL? {
        let cleaned = raw.replacingOccurrences(of: "\\u002F", with: "/")
        let normalized = cleaned.hasPrefix("http://")
            ? "https://" + cleaned.dropFirst("http://".count)
            : cleaned
        return URL(string: normalized)
    }

    private static func extractInitialStateJSON(from html: String) -> String? {
        guard let marker = html.range(of: "window.__INITIAL_STATE__=") else { return nil }
        let tail = html[marker.upperBound...]
        guard let scriptEnd = tail.range(of: "</script>") else { return nil }
        let raw = tail[..<scriptEnd.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
            .replacingOccurrences(of: ":undefined", with: ":null")
            .replacingOccurrences(of: ",undefined", with: ",null")
        return raw.hasPrefix("{") ? raw : nil
    }

    private static func findNoteDictionary(in root: [String: Any]) -> [String: Any]? {
        // Mobile H5 schema: root.noteData.data.noteData
        if let noteDataRoot = root["noteData"] as? [String: Any] {
            if let dataObj = noteDataRoot["data"] as? [String: Any],
               let inner = dataObj["noteData"] as? [String: Any], !inner.isEmpty {
                return inner
            }
            if let inner = noteDataRoot["noteData"] as? [String: Any], !inner.isEmpty {
                return inner
            }
        }
        // Desktop web schema: root.note.noteDetailMap[*].note
        if let noteSection = root["note"] as? [String: Any] {
            if let detailMap = noteSection["noteDetailMap"] as? [String: Any] {
                for value in detailMap.values {
                    if let wrapper = value as? [String: Any], let note = wrapper["note"] as? [String: Any] {
                        return note
                    }
                }
            }
            if let note = noteSection["note"] as? [String: Any] {
                return note
            }
        }
        return nil
    }
}
