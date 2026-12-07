import AppKit
import Foundation

/// Minimal Open Graph metadata fetcher: downloads the page (10s timeout),
/// scans `<meta>` tags for og:title / og:description / og:image.
struct LinkMetadata: Sendable {
    var title: String?
    var description: String?
    var imageURL: URL?
    var videoURL: URL?
}

struct LinkPage: Sendable {
    let url: URL
    let mimeType: String?
    let html: String
}

enum LinkMetadataFetcher {
    static let metadataPageLimit = 500_000
    static let richPageLimit = 1_500_000

    static func page(at url: URL, limit: Int) async throws -> LinkPage {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (Macintosh) pit/0.1", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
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

    static func metadata(in page: LinkPage) -> LinkMetadata {
        var meta = LinkMetadata()
        var video: String?
        var videoType: String?
        for tag in metaTags(in: page.html) {
            guard let name = attribute("property", in: tag) ?? attribute("name", in: tag),
                  let content = attribute("content", in: tag) else { continue }
            switch name.lowercased() {
            case "og:title":
                meta.title = meta.title ?? content.decodingHTMLEntities
            case "og:description":
                meta.description = meta.description ?? content.decodingHTMLEntities
            case "og:image":
                meta.imageURL = meta.imageURL ?? webURL(content, relativeTo: page.url)
            case "og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream":
                video = video ?? content
            case "og:video:type", "twitter:player:stream:content_type":
                videoType = videoType ?? content.lowercased()
            default:
                break
            }
        }
        if meta.title == nil {
            meta.title = htmlTitle(in: page.html)?.decodingHTMLEntities
        }
        if let video, let url = webURL(video, relativeTo: page.url),
           videoType?.hasPrefix("video/") == true || isVideoURL(url) {
            meta.videoURL = url
        }
        return meta
    }

    static func isVideoURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || MediaProcessing.videoExtensions.contains(ext)
    }

    static func webURL(_ raw: String, relativeTo page: URL? = nil) -> URL? {
        guard let url = URL(string: raw.decodingHTMLEntities, relativeTo: page)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    /// Downloads an image to disk; returns nil if the payload is not a decodable image.
    static func downloadImage(_ url: URL, to dest: URL) async throws -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (Macintosh) pit/0.1", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard NSImage(data: data) != nil else { return false }
        try data.write(to: dest, options: .atomic)
        return true
    }

    // MARK: - Tiny regex-based HTML helpers (no parser dependency)

    private static func metaTags(in html: String) -> [String] {
        matches(of: #"<meta\b[^>]*>"#, in: html)
    }

    private static func htmlTitle(in html: String) -> String? {
        guard let range = html.range(of: #"<title[^>]*>(.*?)</title>"#,
                                     options: [.regularExpression, .caseInsensitive]) else { return nil }
        let raw = html[range]
            .replacingOccurrences(of: #"</?title[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = name + #"\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = tag as NSString
        guard let m = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<m.numberOfRanges where m.range(at: i).location != NSNotFound {
            return ns.substring(with: m.range(at: i))
        }
        return nil
    }

    private static func matches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }
}

extension String {
    /// Decodes the handful of HTML entities commonly found in og tags.
    var decodingHTMLEntities: String {
        var s = self
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
        ]
        for (entity, value) in entities {
            s = s.replacingOccurrences(of: entity, with: value)
        }
        return s
    }
}
