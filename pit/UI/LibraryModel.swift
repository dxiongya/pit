import Foundation
import SwiftUI

/// Drives the main window: holds sidebar selection / search / type filter,
/// queries the store, and reloads on any store change.
@MainActor
@Observable
final class LibraryModel {
    enum SidebarSelection: Hashable {
        case all, recent, inbox
        case collection(String)
        case tag(String)
    }

    var selection: SidebarSelection = .all { didSet { requestReload() } }
    var searchText = "" { didSet { requestReload() } }
    var typeFilter: ItemType? { didSet { requestReload() } }

    private(set) var snapshot = LibrarySnapshot()

    /// Shown when a paste can't be handled; auto-dismissed by the view.
    var unsupportedMessage: String?

    /// Item shown in the text-detail sheet.
    var textDetailItem: Item?
    /// Item whose tags are being edited (sheet presented from ContentView).
    var tagEditorItem: Item?
    /// Whether the new-collection sheet is presented.
    var showingCollectionEditor = false

    let store: ItemStore
    private var reloadTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Set only for store-data-change-driven reloads (paste/delete/enrich);
    /// selection/search/filter reloads stay instant. Consumed by `load()`.
    private var animateNextReload = false

    init(store: ItemStore) {
        self.store = store
        typeFilter = nil
        observers = [
            NotificationCenter.default.addObserver(
                forName: ItemStore.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.animateNextReload = true
                    self.requestReload()
                }
            },
            NotificationCenter.default.addObserver(
                forName: PastePipeline.unsupportedNotification, object: nil, queue: .main
            ) { [weak self] note in
                let message = note.object as? String
                Task { @MainActor in
                    self?.unsupportedMessage = message
                }
            },
        ]
        // LibraryModel lives for the whole app lifetime, so the observers are
        // intentionally never unregistered.
        requestReload()
    }

    /// Small debounce so typing in the search box doesn't query per keystroke.
    func requestReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            await self.load()
        }
    }

    private func load() async {
        let animate = animateNextReload
        animateNextReload = false
        let filter = ItemFilter(
            selection: selectionFilter,
            type: typeFilter,
            search: searchText)
        do {
            let result = try await Task.detached { [store] in
                try store.snapshot(for: filter)
            }.value
            if animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                withAnimation(Motion.uiSpring) { snapshot = result }
            } else {
                snapshot = result
            }
        } catch {
            assertionFailure("store query failed: \(error)")
        }
    }

    private var selectionFilter: ItemFilter.Selection {
        switch selection {
        case .all: return .all
        case .recent: return .recent
        case .inbox: return .inbox
        case .collection(let id): return .collection(id)
        case .tag(let id): return .tag(id)
        }
    }

    // MARK: - Actions

    func open(_ item: Item) {
        switch item.type {
        case .link:
            if let string = item.contentText, let url = URL(string: string) {
                NSWorkspace.shared.open(url)
            }
        case .image, .video:
            if let url = item.fileURL {
                QuickLookController.shared.open(url)
            }
        case .text:
            textDetailItem = item
        }
    }

    func delete(_ item: Item) {
        try? store.deleteItem(id: item.id)
    }

    func move(_ item: Item, to collection: PitCollection?) {
        try? store.move(itemID: item.id, toCollectionID: collection?.id)
    }

    func tags(for item: Item) -> [PitTag] {
        (try? store.tags(for: item.id)) ?? []
    }
}
