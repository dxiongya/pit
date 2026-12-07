import Foundation

/// Scriptable smoke checks for pure logic that doesn't need a real API key:
/// JSON extraction from messy model output and route-resolution degradation.
/// Run with: `pit -selftest` — prints results, exits non-zero on failure.
enum SelfTest {
    struct Sample: Decodable {
        var title: String?
        var tags: [String]?
    }

    static func run() -> Int32 {
        var failures = 0

        func check(_ name: String, _ condition: Bool) {
            print("\(condition ? "PASS" : "FAIL"): \(name)")
            if !condition { failures += 1 }
        }

        // extractJSON: clean JSON
        let clean = LiveAIEnrichmentService.extractJSON(
            Sample.self, from: #"{"title": "hi", "tags": ["a", "b"]}"#)
        check("clean JSON decodes", clean?.title == "hi" && clean?.tags == ["a", "b"])

        // extractJSON: fenced with prose around it
        let fenced = LiveAIEnrichmentService.extractJSON(
            Sample.self, from: "Sure! Here you go:\n```json\n{\"title\": \"t\"}\n```\nHope that helps")
        check("fenced JSON decodes", fenced?.title == "t")

        // extractJSON: garbage -> nil (degradation path, must not throw/crash)
        let garbage = LiveAIEnrichmentService.extractJSON(Sample.self, from: "no json here at all")
        check("garbage returns nil", garbage == nil)

        // Route resolution with nothing configured -> nil (skip path)
        do {
            let manager = try DatabaseManager(inMemory: true)
            let providers = ProviderStore(db: manager.dbQueue)
            let missing = try providers.resolvedRoute(for: .understand)
            check("unbound route resolves to nil", missing == nil)

            // Provider/model/route CRUD + cascade delete
            let provider = try providers.createProvider(
                name: "T", kind: .openai, baseURL: nil, apiKey: nil)
            let model = try providers.addModel(providerID: provider.id, model: "gpt-4o-mini")
            check("first model becomes default", model.isDefault)
            try providers.setRoute(feature: .understand, providerID: provider.id, model: model.model)
            let resolved = try providers.resolvedRoute(for: .understand)
            check("bound route resolves", resolved?.model == "gpt-4o-mini"
                  && resolved?.modelRecord?.isDefault == true)
            try providers.deleteProvider(id: provider.id)
            let afterDelete = try providers.resolvedRoute(for: .understand)
            let modelsLeft = try providers.models(for: provider.id)
            check("delete cascades models and unbinds route",
                  afterDelete == nil && modelsLeft.isEmpty)
        } catch {
            check("in-memory provider store", false)
        }

        // Tag editing: normalize/dedup, FTS tags sync, orphan cleanup
        do {
            let manager = try DatabaseManager(inMemory: true)
            let store = ItemStore(db: manager.dbQueue)
            let now = Date().timeIntervalSince1970
            let item = Item(id: "i1", type: .text, contentText: "hello world",
                            filePath: nil, thumbPath: nil, sourceURL: nil,
                            title: "t", summary: nil, collectionID: nil,
                            status: .done, createdAt: now, updatedAt: now)
            try store.insertItem(item)
            try store.addTag("  Foo ", for: "i1", source: .user)
            try store.addTag("FOO", for: "i1", source: .user)   // duplicate, case-insensitive
            try store.addTag("bar", for: "i1", source: .user)
            var names = try store.tags(for: "i1").map(\.name)
            check("tags normalized and deduplicated", names == ["bar", "foo"])
            check("hasUserTags after user add", (try store.hasUserTags(for: "i1")))

            let hits = try store.snapshot(for: ItemFilter(search: "foo")).items.map(\.id)
            check("FTS finds item by tag", hits == ["i1"])

            let suggestions = try store.tagSuggestions(matching: "F").map(\.name)
            check("suggestions match case-insensitively", suggestions == ["foo"])

            try store.removeTag("FOO", for: "i1")
            names = try store.tags(for: "i1").map(\.name)
            check("remove is case-insensitive", names == ["bar"])
            let afterRemove = try store.snapshot(for: ItemFilter(search: "foo")).items
            check("FTS tags column updated after remove", afterRemove.isEmpty)

            try store.removeTag("bar", for: "i1")
            let remaining = try store.snapshot(for: ItemFilter()).tags
            check("orphan tags cleaned up", remaining.isEmpty)
        } catch {
            check("tag editing store", false)
        }

        // Search ranking: title match outranks body match even when older
        do {
            let manager = try DatabaseManager(inMemory: true)
            let store = ItemStore(db: manager.dbQueue)
            let now = Date().timeIntervalSince1970
            func textItem(_ id: String, _ title: String, _ body: String?, _ at: TimeInterval) -> Item {
                Item(id: id, type: .text, contentText: body, filePath: nil, thumbPath: nil,
                     sourceURL: nil, title: title, summary: nil, collectionID: nil,
                     status: .done, createdAt: at, updatedAt: at)
            }
            // Older but matched in the title; newer but matched only in the body.
            try store.insertItem(textItem("iA", "swift tips", nil, now - 100))
            try store.insertItem(textItem("iB", "random note", "learning swift daily", now))
            let ranked = try store.search.items(matching: ItemFilter(search: "swift")).map(\.id)
            check("title match ranks above body match", ranked.first == "iA")

            let latest = try store.search.recent(limit: 10).map(\.id)
            check("empty query returns newest first", latest == ["iB", "iA"])

            let segments = SearchPanelModel.parseAnswer("看这个 [[iA]] 和 [[iB]] 就知道")
            check("answer refs parsed", segments.count == 5
                  && segments[0].kind == .text("看这个 ")
                  && segments[1].kind == .itemRef("iA")
                  && segments[2].kind == .text(" 和 ")
                  && segments[3].kind == .itemRef("iB")
                  && segments[4].kind == .text(" 就知道"))
            check("unclosed ref stays literal",
                  SearchPanelModel.parseAnswer("broken [[nope").count == 1)
        } catch {
            check("search service", false)
        }

        // Keychain round-trip is exercised only in the real app (needs a keychain
        // context); skipped here.
        print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }
}
