import Foundation

/// Real AI enrichment: understand (title/summary/tags) then classify (route to
/// a collection), serialized on a private actor so back-to-back pastes queue up
/// instead of hammering the user's API.
///
/// Degradation rules (never lose data):
/// - no provider/route configured -> skip the whole step, item stays as-is;
/// - understand fails to call/parse -> keep rule-stage metadata, still classify;
/// - classify fails / returns null / no candidates -> Inbox;
/// - unexpected throw -> status = .failed, but written data stays.
final class LiveAIEnrichmentService: AIEnrichmentService, @unchecked Sendable {
    private let store: ItemStore
    private let providers: ProviderStore
    private let queue = EnrichmentQueue()

    init(store: ItemStore, providers: ProviderStore) {
        self.store = store
        self.providers = providers
    }

    func enrich(itemID: String) async {
        await queue.run { [store, providers] in
            await Self.process(itemID: itemID, store: store, providers: providers)
        }
    }

    /// Serial one-at-a-time execution of enrichment jobs.
    private actor EnrichmentQueue {
        func run(_ job: @Sendable () async -> Void) async {
            await job()
        }
    }

    // MARK: - Pipeline

    private static func process(itemID: String, store: ItemStore, providers: ProviderStore) async {
        guard let item = try? store.item(id: itemID) else { return }

        // Skip everything when no usable route exists for either feature.
        let understandRoute = resolve(.understand, item: item, providers: providers)
        let classifyRoute = resolve(.classify, item: item, providers: providers)
        guard understandRoute != nil || classifyRoute != nil else { return }

        try? store.updateItem(id: itemID) { $0.status = .enriching }
        do {
            if let route = understandRoute {
                try await understand(item: item, route: route, store: store)
            }
            if let route = classifyRoute {
                try await classify(item: item, route: route, store: store)
            }
            try? store.updateItem(id: itemID) { $0.status = .done }
        } catch {
            try? store.updateItem(id: itemID) { $0.status = .failed }
        }
    }

    /// Resolves the feature route; classify falls back to the understand binding.
    /// Returns nil when unbound, the provider is gone, or no API key is stored.
    private static func resolve(_ feature: Feature, item: Item, providers: ProviderStore)
        -> (endpoint: AIClient.Endpoint, modelRecord: ProviderModel?)? {
        var resolved = try? providers.resolvedRoute(for: feature)
        if resolved == nil, feature == .classify {
            resolved = try? providers.resolvedRoute(for: .understand)
        }
        guard let resolved,
              let endpoint = try? AIClient.endpoint(provider: resolved.provider, model: resolved.model)
        else { return nil }
        return (endpoint, resolved.modelRecord)
    }

    // MARK: - understand

    private struct UnderstandResult: Decodable {
        var title: String?
        var summary: String?
        var tags: [String]?
    }

    private static func understand(item: Item,
                                   route: (endpoint: AIClient.Endpoint, modelRecord: ProviderModel?),
                                   store: ItemStore) async throws {
        var images: [AIImage] = []
        var userText = ""

        switch item.type {
        case .text:
            userText = "内容类型：文本笔记\n\n\(item.contentText ?? "")"
        case .link:
            userText = """
            内容类型：网页链接
            URL：\(item.contentText ?? "")
            标题：\(item.title ?? "")
            描述：\(item.summary ?? "")
            """
        case .image:
            // Vision input only when the bound model carries the IMG capability.
            if route.modelRecord?.capImg == true,
               let thumbPath = item.thumbPath,
               let data = try? Data(contentsOf: URL(fileURLWithPath: thumbPath)) {
                images.append(AIImage(base64: data.base64EncodedString(), mimeType: "image/png"))
                userText = "内容类型：图片（见图）。请基于图片内容生成元数据。"
            } else {
                // No vision model: fall back to whatever metadata we have.
                userText = "内容类型：图片\n文件名：\(item.title ?? "")\n来源：\(item.sourceURL ?? "")"
            }
        case .video:
            // Phase one: no video understanding; metadata only.
            userText = "内容类型：视频\n文件名：\(item.title ?? "")"
        }

        let request = AIChatRequest(
            system: """
            你是剪贴板内容的编目助手。根据用户给出的内容，返回严格 JSON（不要 markdown 代码围栏）：
            {"title": "...", "summary": "...", "tags": ["...", ...]}
            要求：title 不超过 12 个词；summary 用中文、不超过 2 句；tags 为 2–4 个英文小写短标签。
            """,
            userText: userText,
            images: images)

        // Call/parse failure degrades to rule-stage metadata; classify still runs.
        guard let reply = try? await AIClient.chat(endpoint: route.endpoint, request: request),
              let result = Self.extractJSON(UnderstandResult.self, from: reply) else { return }

        try store.updateItem(id: item.id) { item in
            // Keep a good rule-stage title: links that already have an og:title
            // (i.e. title differs from the bare host placeholder) are left alone.
            let hasGoodRuleTitle = item.type == .link
                && item.title != nil
                && item.title != URL(string: item.contentText ?? "")?.host
            if !hasGoodRuleTitle, let title = result.title, !title.isEmpty {
                item.title = title
            }
            if let summary = result.summary, !summary.isEmpty {
                item.summary = summary
            }
        }

        let tags = (result.tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        if !tags.isEmpty {
            // setTags replaces all item_tags rows; skip when the user curated any.
            let hasUserTags = (try? store.hasUserTags(for: item.id)) ?? true
            if !hasUserTags {
                try? store.setTags(Array(tags.prefix(4)), for: item.id, source: .ai)
            }
        }
    }

    // MARK: - classify

    private struct ClassifyResult: Decodable {
        var collectionID: String?

        enum CodingKeys: String, CodingKey {
            case collectionID = "collection_id"
        }
    }

    private static func classify(item: Item,
                                 route: (endpoint: AIClient.Endpoint, modelRecord: ProviderModel?),
                                 store: ItemStore) async throws {
        let candidates = (try? store.collections(allowedType: item.type)) ?? []
            .filter { !$0.isInbox }
        guard !candidates.isEmpty else {
            try moveToInbox(itemID: item.id, store: store)
            return
        }

        let candidateList = candidates.map {
            "- id: \($0.id) | name: \($0.name) | description: \($0.collectionDescription)"
        }.joined(separator: "\n")
        let request = AIChatRequest(
            system: """
            你是内容路由助手。根据条目的标题和摘要，从候选集合中选出最合适的一个。
            返回严格 JSON：{"collection_id": "<选中的集合id>"}；都不合适则返回 {"collection_id": null}。
            只能返回候选列表里的 id，不要编造。
            """,
            userText: """
            条目类型：\(item.type.rawValue)
            标题：\(item.title ?? "")
            摘要：\(item.summary ?? "")
            正文：\((item.contentText ?? "").prefix(500))

            候选集合：
            \(candidateList)
            """)

        guard let reply = try? await AIClient.chat(endpoint: route.endpoint, request: request),
              let result = Self.extractJSON(ClassifyResult.self, from: reply),
              let picked = result.collectionID,
              candidates.contains(where: { $0.id == picked }) else {
            try moveToInbox(itemID: item.id, store: store)
            return
        }
        try store.move(itemID: item.id, toCollectionID: picked)
    }

    private static func moveToInbox(itemID: String, store: ItemStore) throws {
        if let inbox = try store.inboxCollection() {
            try store.move(itemID: itemID, toCollectionID: inbox.id)
        }
    }

    // MARK: - JSON extraction

    /// Models often wrap JSON in ```json fences or add prose; grab the first
    /// balanced-looking {...} slice and decode it.
    static func extractJSON<T: Decodable>(_ type: T.Type, from text: String) -> T? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), end >= start else { return nil }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
