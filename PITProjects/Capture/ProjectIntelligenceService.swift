import CoreGraphics
import Foundation
import ImageIO
import NaturalLanguage
import Vision

// MARK: - Bounded Concurrency Limiter for Background Vision OCR & Summarization

private actor IntelligenceLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int = 2) {
        self.limit = max(1, limit)
    }

    func withPermit<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await work()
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
            waiters.removeFirst().resume()
        } else {
            running = max(0, running - 1)
        }
    }
}

// MARK: - Local Apple Vision OCR + Image Scene Classifier + Semantic Summarizer & Labeler

final class ProjectIntelligenceService: AIEnrichmentService, @unchecked Sendable {
    private let store: ProjectStore
    private let limiter = IntelligenceLimiter(limit: 2)

    init(store: ProjectStore) {
        self.store = store
    }

    func enrich(itemID: String) async {
        await enrich(itemID: itemID, force: false)
    }

    func enrich(itemID: String, force: Bool) async {
        await limiter.withPermit {
            await self.performEnrichment(itemID: itemID, force: force)
        }
    }

    /// Quietly indexes all existing items that have not yet received OCR / summaries / labels.
    func backfillUnenrichedItems(
        force: Bool = false,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async {
        let candidateIDs: [String] = (try? await store.items.db.read { db in
            if force {
                return try String.fetchAll(db, sql: """
                    SELECT id FROM items WHERE status = 'done' ORDER BY created_at DESC
                    """)
            }
            // Items missing tags OR images without OCR contentText/summary
            return try String.fetchAll(db, sql: """
                SELECT items.id FROM items
                WHERE items.status = 'done'
                  AND (
                    NOT EXISTS (SELECT 1 FROM item_tags WHERE item_tags.item_id = items.id)
                    OR (items.type = 'image' AND (items.summary IS NULL OR items.summary = ''))
                  )
                ORDER BY items.created_at DESC
                """)
        }) ?? []

        let total = candidateIDs.count
        guard total > 0 else {
            onProgress?(0, 0)
            return
        }

        onProgress?(0, total)
        var completed = 0
        for id in candidateIDs {
            if Task.isCancelled { break }
            await enrich(itemID: id, force: force)
            completed += 1
            onProgress?(completed, total)
        }
    }

    // MARK: - Per-Item Enrichment Pipeline

    private func performEnrichment(itemID: String, force: Bool) async {
        guard let item = try? store.items.item(id: itemID), item.status == .done else { return }

        // 1. Visual Analysis (Vision OCR + Scene Classification + Brightness/Aspect) for any visual media or cover thumb
        let visualURL: URL? = switch item.type {
        case .image:
            item.fileURL ?? item.thumbURL
        case .video, .link, .text:
            item.thumbURL
        }

        let visualResult: VisualAnalysis? = if let visualURL, FileManager.default.fileExists(atPath: visualURL.path) {
            Self.analyzeImage(at: visualURL)
        } else {
            nil
        }

        // 2. Gather link preview extra context if applicable
        let linkPreview = (item.type == .link) ? (try? store.linkPreview(for: itemID)) : nil

        // 3. Build clean OCR text, upgraded title, concise summary, and 2–4 high-signal labels
        let ocrText = visualResult?.ocrText ?? ""
        let existingTitle = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingSummary = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let combinedCorpus = Self.buildCorpus(item: item, ocrText: ocrText, linkPreview: linkPreview)
        let labels = Self.generateLabels(
            item: item,
            corpus: combinedCorpus,
            visual: visualResult,
            linkPreview: linkPreview
        )

        let upgradedTitle = Self.resolveTitle(
            item: item,
            existingTitle: existingTitle,
            ocrLines: visualResult?.ocrLines ?? [],
            labels: labels,
            linkPreview: linkPreview,
            force: force
        )

        let upgradedSummary = Self.resolveSummary(
            item: item,
            existingSummary: existingSummary,
            resolvedTitle: upgradedTitle,
            ocrLines: visualResult?.ocrLines ?? [],
            labels: labels,
            linkPreview: linkPreview,
            force: force
        )

        // 4. Persist OCR / Title / Summary safely (NEVER overwrite `.link` URL or `.text` document/note contentText!)
        let shouldWriteOCRToContent = (item.type == .image || item.type == .video) && !ocrText.isEmpty
        let titleChanged = upgradedTitle != existingTitle && !upgradedTitle.isEmpty
        let summaryChanged = upgradedSummary != existingSummary && !upgradedSummary.isEmpty

        if shouldWriteOCRToContent || titleChanged || summaryChanged {
            try? store.items.updateItem(id: itemID) { current in
                if shouldWriteOCRToContent {
                    if force || (current.contentText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                        current.contentText = ocrText
                    }
                }
                if titleChanged {
                    current.title = upgradedTitle
                }
                if summaryChanged {
                    current.summary = upgradedSummary
                }
            }
        }

        // 5. Persist AI labels while respecting any user-curated tags
        if !labels.isEmpty {
            let hasUserTags = (try? store.items.hasUserTags(for: itemID)) ?? false
            if !hasUserTags {
                try? store.items.setTags(labels, for: itemID, source: .ai)
            }
        }
    }

    // MARK: - Apple Vision OCR + Scene Classification

    private struct VisualAnalysis: Sendable {
        let ocrLines: [String]
        let ocrText: String
        let sceneIdentifiers: [String]
        let aspectRatio: CGFloat
        let isDarkSurface: Bool
    }

    private static func analyzeImage(at url: URL) -> VisualAnalysis? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else { return nil }

        let aspect = CGFloat(cgImage.width) / CGFloat(cgImage.height)
        let isDark = estimateIsDark(cgImage)

        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = true
        textRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
        textRequest.minimumTextHeight = 0.012

        let classifyRequest = VNClassifyImageRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([textRequest, classifyRequest])

        // Sort OCR observations top-to-bottom (Vision origin is bottom-left, so higher Y = higher on screen)
        let rawObservations = (textRequest.results ?? []).sorted { a, b in
            let yDiff = a.boundingBox.midY - b.boundingBox.midY
            if abs(yDiff) > 0.018 { return a.boundingBox.midY > b.boundingBox.midY }
            return a.boundingBox.minX < b.boundingBox.minX
        }

        var cleanedLines: [String] = []
        var seen = Set<String>()
        for obs in rawObservations {
            guard let candidate = obs.topCandidates(1).first,
                  candidate.confidence >= 0.35 else { continue }
            let line = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !isStatusBarNoise(line) else { continue }
            let normalized = line.lowercased()
            if seen.insert(normalized).inserted {
                cleanedLines.append(line)
            }
        }

        let scenes = (classifyRequest.results ?? [])
            .filter { $0.confidence >= 0.24 }
            .prefix(8)
            .map { $0.identifier.lowercased() }

        return VisualAnalysis(
            ocrLines: cleanedLines,
            ocrText: cleanedLines.joined(separator: "\n"),
            sceneIdentifiers: Array(scenes),
            aspectRatio: aspect,
            isDarkSurface: isDark
        )
    }

    /// Samples a tiny 16×16 downsample to detect dark-mode UI / night photography in < 0.1ms.
    private static func estimateIsDark(_ cgImage: CGImage) -> Bool {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let rgb = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: rgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var lumaSum: Double = 0
        let count = size * size
        for i in 0..<count {
            let r = Double(pixels[i * 4])
            let g = Double(pixels[i * 4 + 1])
            let b = Double(pixels[i * 4 + 2])
            lumaSum += (0.299 * r + 0.587 * g + 0.114 * b)
        }
        return (lumaSum / Double(count)) < 88.0
    }

    private static func isStatusBarNoise(_ line: String) -> Bool {
        let lower = line.lowercased()
        if line.count <= 1 { return true }
        // Phone status bar clocks, carrier badges, battery percentages
        let noiseSet: Set<String> = [
            "5g", "4g", "lte", "3g", "wifi", "wi-fi", "hd", "vpn", "sos",
            "9:41", "100%", "•••", "...", "×", "✕", "←", "→", "<", ">", "+", "-", "?", "!"
        ]
        if noiseSet.contains(lower) { return true }
        // Bare clock time like "12:35" or "1:18" or bare 2-digit battery like "69"
        if line.range(of: #"^\d{1,2}:\d{2}\s*[◄◀►▶]?$"#, options: .regularExpression) != nil { return true }
        if line.range(of: #"^\d{1,3}%?$"#, options: .regularExpression) != nil { return true }
        // Tiny punctuation-only junk
        if line.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) && $0.value < 0x4E00 }) {
            return true
        }
        return false
    }

    // MARK: - Title & Summary Generation

    private static func buildCorpus(item: Item, ocrText: String, linkPreview: ProjectLinkPreview?) -> String {
        var parts: [String] = []
        if let title = item.title, !isGenericTitle(title) { parts.append(title) }
        if let summary = item.summary, !summary.isEmpty { parts.append(summary) }
        if item.type == .text, let content = item.contentText, !content.isEmpty {
            parts.append(String(content.prefix(1600)))
        }
        if !ocrText.isEmpty { parts.append(String(ocrText.prefix(1600))) }
        if let preview = linkPreview {
            if let t = preview.title { parts.append(t) }
            if let txt = preview.text { parts.append(String(txt.prefix(1000))) }
            if let q = preview.quoted?.text { parts.append(String(q.prefix(400))) }
        }
        return parts.joined(separator: "\n")
    }

    private static func isGenericTitle(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        let genericExact: Set<String> = [
            "图片", "视频", "链接", "笔记", "文件", "image", "photo", "video", "screenshot", "untitled",
            "x.com", "twitter.com", "xiaohongshu.com", "xhslink.com"
        ]
        if genericExact.contains(lower) { return true }
        if lower.hasPrefix("file://") || lower.hasPrefix("http://") || lower.hasPrefix("https://") { return true }
        // Camera / screenshot / WeChat / Twitter media hash / UUID filenames:
        // e.g. IMG_3240, CleanShot 2026-..., WechatIMG123, HW2r53OagAA7qKV
        let patterns = [
            #"^(img|dsc|pxl|mvimg|wechatimg|mmexport|wx_camera|photo|pic|image|video|vid|mov)[_\-\s]?\d+"#,
            #"^(screenshot|screen shot|cleanshot|截屏|屏幕快照|微信图片|录屏)[\s_\-\d]"#,
            #"^[0-9a-f]{8}-[0-9a-f]{4}-"#,
            #"^\d{8,}"#,
            #"^(?=.*[a-z])(?=.*\d)[a-z0-9_-]{11,}$"#,
        ]
        for p in patterns {
            if lower.range(of: p, options: .regularExpression) != nil { return true }
        }
        return false
    }

    private static func resolveTitle(
        item: Item,
        existingTitle: String,
        ocrLines: [String],
        labels: [String],
        linkPreview: ProjectLinkPreview?,
        force: Bool
    ) -> String {
        // Keep meaningful user/document/voice/post titles intact
        if !force && !existingTitle.isEmpty && !isGenericTitle(existingTitle) {
            return existingTitle
        }

        // 1. URL file path notes like file:///.../旅行规划-20261119/index.html -> decode readable Chinese filename/parent
        if item.type == .text, let raw = item.contentText?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.lowercased().hasPrefix("file://"),
           let decoded = raw.removingPercentEncoding,
           let url = URL(string: raw) {
            let last = url.deletingPathExtension().lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            let candidate = (last.lowercased() == "index" || last.isEmpty) ? parent : last
            let clean = (candidate.removingPercentEncoding ?? candidate)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != "/" {
                return String(clean.prefix(28))
            }
            _ = decoded
        }

        // 2. Link preview headline
        if let t = linkPreview?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return truncateClean(t, maxChars: 28)
        }

        // 3. Best headline from Vision OCR lines (prefer concise informative title line near the top!)
        if let bestOCR = pickBestHeadline(from: ocrLines) {
            return truncateClean(bestOCR, maxChars: 26)
        }

        // 4. Text note first clean clause
        if item.type == .text, let content = item.contentText {
            let lines = content.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("http") && !$0.lowercased().hasPrefix("file://") }
            if let first = lines.first {
                return truncateClean(first, maxChars: 26)
            }
        }

        // 5. Fallback descriptive visual title from labels (never leave as "IMG_3240"!)
        let descriptive = labels.filter { $0 != "图片" && $0 != "视频" && $0 != "链接" }.prefix(2)
        if !descriptive.isEmpty {
            let joined = descriptive.joined(separator: " · ")
            return item.type == .video ? "\(joined)视频" : "\(joined)参考"
        }

        return existingTitle
    }

    private static func resolveSummary(
        item: Item,
        existingSummary: String,
        resolvedTitle: String,
        ocrLines: [String],
        labels: [String],
        linkPreview: ProjectLinkPreview?,
        force: Bool
    ) -> String {
        // Never clobber structured voice memo duration ("语音灵感 · 0:18") or document size summary
        if item.isVoiceMemo || (item.isDocumentFile && !existingSummary.isEmpty && !force) {
            return existingSummary
        }
        if !force && !existingSummary.isEmpty && existingSummary != resolvedTitle {
            return existingSummary
        }

        // 1. Build crisp summary from OCR lines (skipping the exact line already chosen as title)
        let remainingOCR = ocrLines.filter { line in
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 3 else { return false }
            return !resolvedTitle.localizedCaseInsensitiveContains(clean)
                && !clean.localizedCaseInsensitiveContains(resolvedTitle)
        }
        if !remainingOCR.isEmpty {
            let joined = remainingOCR.prefix(3).joined(separator: " · ")
            return truncateClean(joined, maxChars: 82)
        }

        // 2. Link preview text excerpt
        if let text = linkPreview?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            let compact = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            if compact != resolvedTitle {
                return truncateClean(compact, maxChars: 82)
            }
        }

        // 3. Long note summary
        if item.type == .text, let content = item.contentText {
            let lines = content.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != resolvedTitle }
            if !lines.isEmpty {
                return truncateClean(lines.prefix(2).joined(separator: " · "), maxChars: 82)
            }
        }

        // 4. Visual-only fallback summary from detected labels
        if !labels.isEmpty {
            return labels.prefix(3).joined(separator: " · ")
        }
        return existingSummary
    }

    private static func pickBestHeadline(from lines: [String]) -> String? {
        // Prefer early lines (top 8) with good semantic density (4...32 chars, not pure numbers/prices/coords)
        let topCandidates = lines.prefix(10).filter { line in
            if line.count < 2 { return false }
            // Skip price tags like "¥3,960", "¥330", "P ¥1,700", "256km"
            if line.range(of: #"^[P¥$€£\s\d,\.\+\-\?]+$"#, options: .regularExpression) != nil { return false }
            if line.lowercased().hasPrefix("http") { return false }
            return true
        }
        if let ideal = topCandidates.first(where: { $0.count >= 4 && $0.count <= 30 }) {
            return ideal
        }
        return topCandidates.first
    }

    private static func truncateClean(_ text: String, maxChars: Int) -> String {
        let single = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > maxChars else { return single }
        return String(single.prefix(maxChars - 1)) + "…"
    }

    // MARK: - Smart Multi-Dimensional Label Generator (2–4 Crisp Labels per Asset)

    private static func generateLabels(
        item: Item,
        corpus: String,
        visual: VisualAnalysis?,
        linkPreview: ProjectLinkPreview?
    ) -> [String] {
        var tags: [String] = []
        var seen = Set<String>()

        func add(_ label: String) {
            let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 14 else { return }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                tags.append(clean)
            }
        }

        let lower = corpus.lowercased()

        // 1. Platform / Format Labels
        if item.type == .link, let url = item.contentText.flatMap({ URL(string: $0) }) {
            if XPostReader.postID(for: url) != nil { add("X帖子") }
            else if XHSReader.isXHSHost(url) { add("小红书") }
            if linkPreview?.attachments.contains(where: { $0.kind == .video }) == true {
                add("视频参考")
            }
        } else if item.type == .video {
            add(item.title?.hasPrefix("录屏") == true ? "屏幕录制" : "视频参考")
        } else if item.isVoiceMemo {
            add("语音灵感")
        } else if item.isDocumentFile {
            let ext = item.fileExtension
            if ["csv", "tsv", "xls", "xlsx", "numbers"].contains(ext) { add("数据表格") }
            else if ["ppt", "pptx", "key"].contains(ext) { add("演示文稿") }
            else if ext == "pdf" { add("PDF文档") }
            else if ["md", "markdown", "txt", "doc", "docx"].contains(ext) { add("文档笔记") }
            else if ["svg", "psd", "ai", "sketch", "fig"].contains(ext) { add("设计稿") }
        }

        // 2. Domain / Semantic Keyword Rules (High-precision Chinese + English creative & productivity taxonomy)
        let keywordRules: [(String, [String])] = [
            ("地图导航", ["地图", "路线", "导航", "服务区", "公里", "停车", "地标", "street", "map", "maps.google", "parking", "代官山", "惠比寿", "涩谷", "高速"]),
            ("旅行攻略", ["旅行", "行程", "赏桂", "攻略", "景点", "酒店", "住宿", "出发", "trips", "travel", "santorini", "paris", "雷峰塔", "西湖", "满觉陇", "杭州"]),
            ("App界面", ["ui", "app", "界面", "交互", "prototype", "screen", "profile", "explore", "feed", "search", "点亮地标", "auren studio", "wandeer"]),
            ("网页设计", ["web", "landing", "website", "index.html", "网页", "官网", "desktop", "dashboard"]),
            ("对话截图", ["发消息", "待核实事项", "给我推荐", "帮我调整", "复制", "chat", "message", "reply"]),
            ("美食探店", ["美食", "餐厅", "烤肉", "浓汤", "咖啡", "pizza", "bar", "restaurant", "korean", "food", "cafe", "dining"]),
            ("动效参考", ["motion", "frames", "ffmpeg", "animation", "动效", "转场", "关键帧", "gsap"]),
            ("AI工具", ["claude", "gpt", "ai", "agent", "llm", "prompt", "bot", "gemini", "内容由ai生成"]),
            ("技术开发", ["swift", "python", "react", "github", "api", "traefik", "docker", "json", "sql", "代码", "日志", "报错"]),
            ("插画IP", ["hi!", "mascot", "illustration", "卡通", "插画", "吉祥物", "表情", "鸭"]),
            ("设计灵感", ["design", "studio", "style", "风格", "配色", "排版", "图标", "logo", "品牌"]),
        ]

        for (label, triggers) in keywordRules {
            if triggers.contains(where: { lower.contains($0) }) {
                add(label)
            }
            if tags.count >= 4 { break }
        }

        // 3. Visual Scene & Form-Factor Signals from Apple Vision
        if let visual, tags.count < 4 {
            let scenes = Set(visual.sceneIdentifiers)
            // Portrait phone screen aspect ratio (approx 9:19.5 ~ 9:16)
            if visual.aspectRatio >= 0.42 && visual.aspectRatio <= 0.58 && !visual.ocrLines.isEmpty {
                add("移动端截图")
            }
            if visual.isDarkSurface && (scenes.contains(where: { $0.contains("map") || $0.contains("screenshot") || $0.contains("screen") }) || tags.contains("App界面") || tags.contains("地图导航")) {
                add("暗色界面")
            }

            let sceneMap: [(String, [String])] = [
                ("地图导航", ["map", "cartography"]),
                ("插画设计", ["cartoon", "illustration", "drawing", "anime", "art", "graphic"]),
                ("建筑摄影", ["architecture", "building", "cityscape", "skyline", "bridge", "tower"]),
                ("美食探店", ["food", "meal", "restaurant", "dish", "drink", "coffee"]),
                ("自然风景", ["landscape", "mountain", "beach", "ocean", "sky", "forest", "sunset", "nature"]),
                ("人物摄影", ["portrait", "person", "people", "crowd"]),
                ("数据图表", ["chart", "graph", "diagram", "spreadsheet", "table"]),
                ("文字资料", ["document", "text", "page", "book", "newspaper"]),
            ]
            for (label, keys) in sceneMap {
                if scenes.contains(where: { id in keys.contains(where: { id.contains($0) }) }) {
                    add(label)
                }
                if tags.count >= 4 { break }
            }
        }

        // 4. Named Entity Extraction (Place / Organization names via Apple NaturalLanguage NLTagger)
        if tags.count < 4 && !corpus.isEmpty {
            let entities = extractNamedEntities(from: String(corpus.prefix(800)))
            for entity in entities {
                add(entity)
                if tags.count >= 4 { break }
            }
        }

        // 5. Ensure every item has at least 1 clean fallback label
        if tags.isEmpty {
            switch item.type {
            case .image: add("视觉参考")
            case .video: add("视频参考")
            case .link: add("网页收藏")
            case .text: add("文字笔记")
            }
        }

        return Array(tags.prefix(4))
    }

    private static func extractNamedEntities(from text: String) -> [String] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        var results: [String] = []
        var seen = Set<String>()

        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: options) { tag, range in
            guard let tag, tag == .placeName || tag == .organizationName else { return true }
            let token = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.count >= 2, token.count <= 10,
                  !token.lowercased().hasPrefix("http"),
                  token.range(of: #"^\d+$"#, options: .regularExpression) == nil else { return true }
            if seen.insert(token.lowercased()).inserted {
                results.append(token)
            }
            return results.count < 2
        }
        return results
    }
}
