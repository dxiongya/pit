import SwiftUI

/// Custom entry point: the state workaround must run BEFORE AppKit's launch
/// machinery reads restoration data (doing it in PitApp.init is too late —
/// the stale frame in the temp savedState wins over defaultSize).
@main
enum PitMain {
    static func main() {
        // This machine's WindowManager restoration record for local.pit got
        // corrupted during development (repeated SIGKILLs), which makes
        // AppKit's restore path swallow the initial window entirely — even
        // for a trivial WindowGroup. Ignoring persisted state avoids it.
        UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")
        // ignoreState redirects saved state to a temp dir that persists across
        // launches and would restore a stale window frame (overriding
        // defaultSize) — remove it on every launch, before AppKit reads it.
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory.appending(path: "local.pit.savedState"))
        PitApp.main()
    }
}

struct PitApp: App {
    @State private var model: LibraryModel
    @State private var settings: SettingsModel
    private let pipeline: PastePipeline
    private let searchPanel: SearchPanelController

    init() {
        // Scriptable logic checks (JSON extraction / route degradation); see SelfTest.
        if CommandLine.arguments.contains("-selftest") {
            exit(SelfTest.run())
        }
        // Database/bootstrap failures are unrecoverable at this stage;
        // crash loudly during development instead of running with a broken store.
        let manager = DatabaseManager.shared
        let store = ItemStore(db: manager.dbQueue)
        let providerStore = ProviderStore(db: manager.dbQueue)
        let pipeline = PastePipeline(store: store,
                                     ai: LiveAIEnrichmentService(store: store, providers: providerStore),
                                     directories: manager.directories)
        self.pipeline = pipeline
        let libraryModel = LibraryModel(store: store)
        _model = State(initialValue: libraryModel)
        _settings = State(initialValue: SettingsModel(providerStore: providerStore))
        let searchPanel = SearchPanelController(
            store: store, providers: providerStore, library: libraryModel, pipeline: pipeline)
        self.searchPanel = searchPanel
        pipeline.startMonitoring()
        searchPanel.startMonitoring()
    }

    var body: some Scene {
        WindowGroup("pit") {
            ContentView()
                .environment(model)
                .environment(settings)
                .tint(Theme.Colors.accent)
                .preferredColorScheme(.dark)
                // Ideal size doubles as the launch size: with window-state
                // persistence bypassed, SwiftUI fits the window to the
                // content's ideal frame (defaultSize alone loses to it).
                .frame(minWidth: 860, idealWidth: 1200,
                       minHeight: 560, idealHeight: 760)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 760)
    }
}
