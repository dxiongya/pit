import AppKit
import Foundation

/// State and actions for the ⌘K floating search panel: debounced instant
/// search via the shared SearchService, keyboard selection, open actions
/// (delegated to LibraryModel), and the AI Q&A mode reusing the
/// `understand` feature route.
@MainActor
@Observable
final class SearchPanelModel {
    /// One ordered piece of an AI answer; `itemRef` is a raw [[item-id]] marker.
    struct AnswerSegment: Sendable {
        enum Kind: Sendable, Equatable {
            case text(String)
            case itemRef(String)
        }
        let kind: Kind
    }

    var query = "" {
        didSet {
            // Note: the TextField binding writes back on focus, firing didSet
            // without a real change — guard on actual edits.
            guard query != oldValue else { return }
            // Typing means search intent — the preview card steps aside and
            // this pasteboard change is never re-prompted.
            if clipboardContent != nil { dismissClipboardPreview() }
            scheduleSearch()
        }
    }
    private(set) var results: [Item] = []
    private(set) var selectedIndex = 0
    private(set) var answerSegments: [AnswerSegment] = []
    private(set) var isAsking = false
    private(set) var askError: String?
    private(set) var aiAvailable = false
    /// Bumped every time the panel is shown; the view refocuses the field on change.
    private(set) var presentationCount = 0

    let store: ItemStore
    let providers: ProviderStore
    private let pipeline: PastePipeline
    private let library: LibraryModel
    /// Set by SearchPanelController; called before opening items.
    var close: () -> Void = {}

    // MARK: - Clipboard quick-add state

    /// Pasteboard contents offered for quick-add (nil = no card).
    private(set) var clipboardContent: PastePipeline.ClipboardContent?
    /// changeCount the user dismissed/ingested/typed over — never re-prompt it.
    private var handledChangeCount = -1
    /// Transient "已添加" feedback after a quick-add (auto-clears).
    private(set) var justAdded = false
    private var addedClearTask: Task<Void, Never>?

    private var searchTask: Task<Void, Never>?
    private var providerObserver: NSObjectProtocol?
    private var storeObserver: NSObjectProtocol?

    init(store: ItemStore, providers: ProviderStore, library: LibraryModel, pipeline: PastePipeline) {
        self.store = store
        self.providers = providers
        self.library = library
        self.pipeline = pipeline
        providerObserver = NotificationCenter.default.addObserver(
            forName: ProviderStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAIAvailability() }
        }
        // New items (e.g. a quick-add) surface at the top of the recent list.
        storeObserver = NotificationCenter.default.addObserver(
            forName: ItemStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.performSearchNow() }
        }
        refreshAIAvailability()
    }

    /// Called every time the panel is shown.
    func didPresent() {
        presentationCount += 1
        refreshAIAvailability()
        refreshClipboardPreview()
        performSearchNow()
    }

    // MARK: - Clipboard preview

    /// Offers the current pasteboard for quick-add, unless it's the changeCount
    /// the user already dismissed/ingested/typed over.
    private func refreshClipboardPreview() {
        let changeCount = NSPasteboard.general.changeCount
        guard changeCount != handledChangeCount else {
            clipboardContent = nil
            return
        }
        clipboardContent = pipeline.peekPasteboard()
    }

    /// Explicit dismiss (× / ESC) or implicit dismiss (user started typing).
    func dismissClipboardPreview() {
        handledChangeCount = NSPasteboard.general.changeCount
        clipboardContent = nil
    }

    /// ⏎ on the preview card (also ⌘⏎ and ⌘V in the panel): ingest the
    /// pasteboard via the shared pipeline path; the panel stays open and the
    /// new item lands on top of the recent list via the store-change observer.
    func quickAddFromClipboard() {
        guard clipboardContent != nil else { return }
        handledChangeCount = NSPasteboard.general.changeCount
        clipboardContent = nil
        pipeline.ingestFromPasteboard()
        showAddedFeedback()
    }

    /// Explicit ⌘V inside the panel: ingest regardless of preview visibility.
    func pasteFromClipboard() {
        handledChangeCount = NSPasteboard.general.changeCount
        clipboardContent = nil
        pipeline.ingestFromPasteboard()
        showAddedFeedback()
    }

    private func showAddedFeedback() {
        justAdded = true
        addedClearTask?.cancel()
        addedClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.justAdded = false
        }
    }

    // MARK: - Instant search

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.performSearchNow()
        }
    }

    func performSearchNow() {
        let q = query
        let store = store
        Task { [weak self] in
            let items = await Task.detached {
                (try? store.search.items(matching: ItemFilter(search: q), limit: 30)) ?? []
            }.value
            guard let self, self.query == q else { return }  // stale response
            self.results = items
            self.selectedIndex = 0
        }
    }

    // MARK: - Selection / opening

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + results.count) % results.count
    }

    var selectedItem: Item? {
        results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
    }

    func openSelected() {
        if let item = selectedItem { open(item) }
    }

    func open(_ item: Item) {
        close()
        library.open(item)
    }

    func item(forID id: String) -> Item? {
        results.first { $0.id == id }
    }

    // MARK: - AI Q&A

    /// ⌘⏎ / sparkle button: ask the understand-bound model about the current
    /// query, passing the top FTS hits as context. One-shot (no streaming).
    func askAI() {
        guard aiAvailable, !isAsking else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isAsking = true
        askError = nil
        Task { [weak self] in
            guard let self else { return }
            defer { self.isAsking = false }
            do {
                guard let route = try self.providers.resolvedRoute(for: .understand),
                      let endpoint = try? AIClient.endpoint(provider: route.provider, model: route.model)
                else {
                    self.askError = "AI 未配置，请在设置中绑定「理解」功能"
                    return
                }
                let contextItems = Array(self.results.prefix(10))
                var contextLines: [String] = []
                for item in contextItems {
                    let tags = ((try? self.store.tags(for: item.id)) ?? []).map(\.name)
                    contextLines.append("""
                        - id: \(item.id)
                          标题: \(item.title ?? "（无）")
                          摘要: \(item.summary ?? "（无）")
                          标签: \(tags.joined(separator: ", "))
                        """)
                }
                let request = AIChatRequest(
                    system: """
                    你是个人资料库的问答助手。用户会给你一个问题和资料库中最相关的若干条目。
                    用中文简洁回答（不超过 5 句）。引用条目时必须用 [[条目id]] 的格式标记，\
                    且只能引用列表中出现的 id。如果条目与问题无关，直接说明没有找到相关内容。
                    """,
                    userText: """
                    问题：\(q)

                    相关条目（共 \(contextItems.count) 条）：
                    \(contextLines.isEmpty ? "（无）" : contextLines.joined(separator: "\n"))
                    """,
                    wantsJSON: false)
                let reply = try await AIClient.chat(endpoint: endpoint, request: request)
                self.answerSegments = Self.parseAnswer(reply)
            } catch {
                self.askError = error.localizedDescription
            }
        }
    }

    /// Splits an answer on [[item-id]] markers into text and reference segments.
    nonisolated static func parseAnswer(_ text: String) -> [AnswerSegment] {
        var segments: [AnswerSegment] = []
        var rest = text[...]
        while let open = rest.range(of: "[["),
              let closeRange = rest[open.upperBound...].range(of: "]]") {
            let prefix = rest[..<open.lowerBound]
            if !prefix.isEmpty { segments.append(AnswerSegment(kind: .text(String(prefix)))) }
            segments.append(AnswerSegment(kind: .itemRef(String(rest[open.upperBound..<closeRange.lowerBound]))))
            rest = rest[closeRange.upperBound...]
        }
        if !rest.isEmpty { segments.append(AnswerSegment(kind: .text(String(rest)))) }
        return segments
    }

    /// AI button is visible only when understand is bound AND an API key exists.
    private func refreshAIAvailability() {
        aiAvailable = ((try? providers.resolvedRoute(for: .understand))
            .flatMap { try? AIClient.endpoint(provider: $0.provider, model: $0.model) }) != nil
    }
}
