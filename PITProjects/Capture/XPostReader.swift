import Foundation

/// Reads the public post data shipped with X's webpage and falls back to X's oEmbed endpoint.
enum XPostReader {
    private static let hosts: Set<String> = ["x.com", "www.x.com", "mobile.x.com",
                                             "twitter.com", "www.twitter.com", "mobile.twitter.com"]

    static func postID(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), hosts.contains(host) else { return nil }
        let parts = url.pathComponents
        guard let index = parts.firstIndex(where: { $0 == "status" || $0 == "statuses" }),
              parts.indices.contains(index + 1) else { return nil }
        let id = parts[index + 1]
        return !id.isEmpty && id.allSatisfy { $0.isASCII && $0.isNumber } ? id : nil
    }

    static func publicPostURL(_ url: URL) -> URL? {
        guard let id = postID(for: url) else { return nil }
        let prefix = url.pathComponents.dropFirst().prefix { $0 != "status" && $0 != "statuses" }
        let path = prefix.isEmpty ? "i/web" : prefix.joined(separator: "/")
        return URL(string: "https://x.com/\(path)/status/\(id)")
    }

    static func parse(_ html: String, source: URL) -> ProjectLinkPreview? {
        guard let id = postID(for: source) else { return nil }
        let decoder = JSONDecoder()
        for raw in captures(#"kind\s*:\s*"Result\.Ok"\s*,\s*value\s*:\s*("(?:[^"\\]|\\.)*")"#, in: html) {
            guard let json = try? decoder.decode(String.self, from: Data(raw.utf8)),
                  let payload = try? decoder.decode(PagePayload.self, from: Data(json.utf8)),
                  let result = payload.data.post?.result,
                  let preview = (result.tweet ?? result).preview(source: source, id: id)
            else { continue }
            return preview
        }
        return nil
    }

    /// Public X Syndication API fallback (supports full photos, videos, and quoted tweets when SSR HTML is unavailable).
    static func syndicationPost(at source: URL) async throws -> ProjectLinkPreview {
        guard let id = postID(for: source) else { throw URLError(.badURL) }
        var comps = URLComponents(string: "https://cdn.syndication.twimg.com/tweet-result")!
        comps.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "lang", value: "en"),
            URLQueryItem(name: "token", value: "4x"),
        ]
        guard let url = comps.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.resourceUnavailable)
        }
        let decoded = try JSONDecoder().decode(SyndicationTweet.self, from: data)
        return decoded.toPreview(source: source)
    }

    static func embeddedText(at source: URL) async throws -> ProjectLinkPreview {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "publish.twitter.com"
        endpoint.path = "/oembed"
        endpoint.queryItems = [
            URLQueryItem(name: "url", value: source.absoluteString),
            URLQueryItem(name: "omit_script", value: "true"),
            URLQueryItem(name: "dnt", value: "true")
        ]
        guard let url = endpoint.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8))
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw URLError(.resourceUnavailable)
        }
        let embed = try JSONDecoder().decode(EmbedPayload.self, from: data)
        guard let paragraph = captures(#"(?is)<p(?:\s[^>]*)?>(.*?)</p>"#, in: embed.html).first else {
            throw URLError(.cannotParseResponse)
        }
        let content = paragraph
            .replacingOccurrences(of: #"(?is)<a\b[^>]*>\s*pic\.twitter\.com/[^<]*</a>"#,
                                  with: "", options: .regularExpression)
        let text = content
            .replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .decodingHTMLEntities
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<URL>()
        let links: [ProjectLinkPreview.OutboundLink] = captures(#"(?is)<a\s+[^>]*href="([^"]+)""#, in: content)
            .compactMap { raw in
                guard let url = LinkMetadataFetcher.webURL(raw),
                      let host = url.host, !hosts.contains(host), seen.insert(url).inserted
                else { return nil }
                return .init(title: host, url: url)
            }
        return .init(title: nil, author: embed.authorName, handle: embed.authorURL?.lastPathComponent,
                     text: text, source: source, attachments: [], links: links)
    }

    private static func captures(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
    }

    private struct EmbedPayload: Decodable {
        let authorName: String?
        let authorURL: URL?
        let html: String

        enum CodingKeys: String, CodingKey {
            case html
            case authorName = "author_name"
            case authorURL = "author_url"
        }
    }

    private struct PagePayload: Decodable {
        struct Content: Decodable {
            struct Post: Decodable { let result: PostPayload? }

            let post: Post?

            enum CodingKeys: String, CodingKey { case post = "tweet_result_by_rest_id" }
        }

        let data: Content
    }

    private final class PostPayload: Decodable {
        struct Author: Decodable {
            struct Result: Decodable {
                struct Profile: Decodable {
                    let name: String?
                    let screenName: String?

                    enum CodingKeys: String, CodingKey {
                        case name
                        case screenName = "screen_name"
                    }
                }

                let core: Profile?
                let legacy: Profile?
            }

            struct User: Decodable { let result: Result? }

            let user: User?
            enum CodingKeys: String, CodingKey { case user = "user_results" }
        }

        struct TextPayload: Decodable {
            let fullText: String?
            let entities: Entities?
            let extendedEntities: Entities?

            enum CodingKeys: String, CodingKey {
                case entities
                case fullText = "full_text"
                case extendedEntities = "extended_entities"
            }
        }

        struct Entities: Decodable {
            let urls: [LinkedURL]?
            let media: [Medium]?
        }

        struct Note: Decodable {
            struct Results: Decodable {
                struct Result: Decodable {
                    let text: String?
                    let entities: Entities?

                    enum CodingKeys: String, CodingKey {
                        case text
                        case entities = "entity_set"
                    }
                }

                let result: Result?
            }

            let results: Results?
            enum CodingKeys: String, CodingKey { case results = "note_tweet_results" }
        }

        struct QuotedWrapper: Decodable {
            let result: PostPayload?
        }

        let id: String?
        let core: Author?
        let details: TextPayload?
        let legacy: TextPayload?
        let note: Note?
        let media: [Medium]?
        let urls: [LinkedURL]?
        let tweet: PostPayload?
        let quotedTweetResults: QuotedWrapper?
        let quotedStatusResult: QuotedWrapper?

        enum CodingKeys: String, CodingKey {
            case core, details, legacy, tweet
            case id = "rest_id"
            case note = "note_tweet"
            case media = "media_entities2"
            case urls = "url_entities"
            case quotedTweetResults = "quoted_tweet_results"
            case quotedStatusResult = "quoted_status_result"
        }

        func preview(source: URL, id: String, includeQuoted: Bool = true) -> ProjectLinkPreview? {
            guard self.id == id || !includeQuoted,
                  let rawText = note?.results?.result?.text ?? details?.fullText ?? legacy?.fullText
            else { return nil }
            let media = [media, legacy?.extendedEntities?.media, legacy?.entities?.media]
                .compactMap { $0 }.first { !$0.isEmpty } ?? []
            let urls = [note?.results?.result?.entities?.urls, urls, legacy?.entities?.urls]
                .compactMap { $0 }.flatMap { $0 }
            var text = rawText.decodingHTMLEntities
            for item in media {
                if let short = item.shortURL, !short.isEmpty {
                    text = text.replacingOccurrences(of: short, with: "")
                }
            }
            // X sometimes only gives index ranges for media. The final t.co URL
            // corresponds to the attached media when the rendered text omits it.
            if media.contains(where: { $0.shortURL == nil }) {
                let mediaLinks = Set(urls.compactMap(\.shortURL))
                let trailing = XPostReader.captures(#"(https://t\.co/[a-zA-Z0-9]+)\s*$"#, in: text).first
                if let trailing, !mediaLinks.contains(trailing), text.hasSuffix(trailing) {
                    text.removeLast(trailing.count)
                }
            }

            // Parse nested quoted tweet (quoted_tweet_results / quoted_status_result)
            var quotedPost: ProjectLinkPreview.QuotedPost? = nil
            var quotedAttachments: [ProjectLinkPreview.Attachment] = []
            var quotedStatusID: String? = nil
            if includeQuoted,
               let rawQuoted = quotedTweetResults?.result ?? quotedStatusResult?.result {
                let q = rawQuoted.tweet ?? rawQuoted
                if let qid = q.id {
                    quotedStatusID = qid
                    let qProfile = q.core?.user?.result
                    let qHandle = qProfile?.core?.screenName ?? qProfile?.legacy?.screenName
                    let qSource = URL(string: "https://x.com/\(qHandle ?? "i/web")/status/\(qid)")
                    if let qPreview = q.preview(source: qSource ?? source, id: qid, includeQuoted: false) {
                        quotedPost = ProjectLinkPreview.QuotedPost(
                            author: qPreview.author,
                            handle: qPreview.handle,
                            text: qPreview.text,
                            source: qSource
                        )
                        quotedAttachments = qPreview.attachments
                    }
                }
            }

            var seenLinks = Set<URL>()
            let links: [ProjectLinkPreview.OutboundLink] = urls.compactMap { entry in
                guard let raw = entry.expanded ?? entry.shortURL,
                      let url = LinkMetadataFetcher.webURL(raw), seenLinks.insert(url).inserted
                else { return nil }
                // Strip the redundant t.co quote-tweet permalink from body text & outbound chips
                if let quotedStatusID, XPostReader.postID(for: url) == quotedStatusID {
                    if let short = entry.shortURL, !short.isEmpty {
                        text = text.replacingOccurrences(of: short, with: "")
                    }
                    return nil
                }
                if let short = entry.shortURL, !short.isEmpty {
                    text = text.replacingOccurrences(of: short, with: entry.label ?? url.host ?? raw)
                }
                return .init(title: entry.label ?? url.host ?? raw, url: url)
            }
            var seenMedia = Set<URL>()
            let directAttachments = media.compactMap(\.attachment)
            let attachments = (directAttachments + quotedAttachments).filter { seenMedia.insert($0.url).inserted }
            let profile = core?.user?.result
            let handle: String? = if let screenName = profile?.core?.screenName {
                screenName
            } else {
                profile?.legacy?.screenName
            }
            return .init(title: nil, author: profile?.core?.name ?? profile?.legacy?.name,
                         handle: handle,
                         text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                         source: source, attachments: attachments, links: links,
                         quoted: quotedPost)
        }
    }

    private struct LinkedURL: Decodable {
        let shortURL: String?
        let expanded: String?
        let label: String?

        enum CodingKeys: String, CodingKey {
            case shortURL = "url"
            case expanded = "expanded_url"
            case label = "display_url"
        }
    }

    private struct Medium: Decodable {
        struct Video: Decodable {
            struct Variant: Decodable {
                let contentType: String?
                let bitrate: Int?
                let url: String

                enum CodingKeys: String, CodingKey {
                    case bitrate, url
                    case contentType = "content_type"
                }
            }

            let variants: [Variant]?
        }

        let imageURL: String?
        let shortURL: String?
        let video: Video?

        enum CodingKeys: String, CodingKey {
            case imageURL = "media_url_https"
            case shortURL = "url"
            case video = "video_info"
        }

        var attachment: ProjectLinkPreview.Attachment? {
            let poster = imageURL.flatMap { Self.cdnURL($0, host: "pbs.twimg.com") }
            let variants = video?.variants ?? []
            let mp4 = variants.filter { $0.contentType == "video/mp4" }
            let stream = mp4.filter { ($0.bitrate ?? 0) <= 3_000_000 }.max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
                ?? mp4.first ?? variants.first { $0.contentType?.lowercased().contains("mpegurl") == true }
            if let stream, let url = Self.cdnURL(stream.url, host: "video.twimg.com") {
                return .init(kind: .video, url: url, poster: poster)
            }
            if let poster { return .init(kind: .image, url: poster, poster: nil) }
            return nil
        }

        private static func cdnURL(_ raw: String, host: String) -> URL? {
            guard let url = URL(string: raw), url.scheme == "https", url.host == host else { return nil }
            return url
        }
    }

    private final class SyndicationTweet: Decodable {
        struct User: Decodable {
            let name: String?
            let screenName: String?
            enum CodingKeys: String, CodingKey {
                case name
                case screenName = "screen_name"
            }
        }

        let idStr: String?
        let text: String?
        let user: User?
        let mediaDetails: [Medium]?
        let quotedTweet: SyndicationTweet?

        enum CodingKeys: String, CodingKey {
            case text, user, mediaDetails
            case idStr = "id_str"
            case quotedTweet = "quoted_tweet"
        }

        func toPreview(source: URL, includeQuoted: Bool = true) -> ProjectLinkPreview {
            var body = (text ?? "").decodingHTMLEntities
            for m in mediaDetails ?? [] {
                if let short = m.shortURL, !short.isEmpty {
                    body = body.replacingOccurrences(of: short, with: "")
                }
            }
            var quotedPost: ProjectLinkPreview.QuotedPost? = nil
            var quotedAttachments: [ProjectLinkPreview.Attachment] = []
            if includeQuoted, let q = quotedTweet {
                let qSource = q.idStr.flatMap { URL(string: "https://x.com/\(q.user?.screenName ?? "i/web")/status/\($0)") }
                let qPreview = q.toPreview(source: qSource ?? source, includeQuoted: false)
                quotedPost = .init(author: qPreview.author, handle: qPreview.handle, text: qPreview.text, source: qSource)
                quotedAttachments = qPreview.attachments
            }
            var seen = Set<URL>()
            let direct = (mediaDetails ?? []).compactMap(\.attachment)
            let allMedia = (direct + quotedAttachments).filter { seen.insert($0.url).inserted }
            return .init(
                title: nil,
                author: user?.name,
                handle: user?.screenName,
                text: body.trimmingCharacters(in: .whitespacesAndNewlines),
                source: source,
                attachments: allMedia,
                links: [],
                quoted: quotedPost
            )
        }
    }
}
