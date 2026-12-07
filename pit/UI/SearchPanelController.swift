import AppKit
import SwiftUI

/// Owns the Spotlight-style ⌘K floating panel: a borderless, non-activating
/// NSPanel hosting SearchPanelView, toggled by ⌘K (local event monitor),
/// closed by ESC or focus loss. Arrow keys / ⏎ / ⌘⏎ are intercepted while
/// the panel is key so they work even with the text field focused.
@MainActor
final class SearchPanelController {
    private let panelModel: SearchPanelModel
    private let library: LibraryModel

    private var panel: NSPanel?
    private var hotkeyMonitor: Any?
    private var keyMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?

    init(store: ItemStore, providers: ProviderStore, library: LibraryModel, pipeline: PastePipeline) {
        self.library = library
        let panelModel = SearchPanelModel(store: store, providers: providers,
                                          library: library, pipeline: pipeline)
        self.panelModel = panelModel
        panelModel.close = { [weak self] in self?.close() }
    }

    // MARK: - Monitors

    func startMonitoring() {
        // Safety net: the panel may become key while the app itself stays
        // inactive (nonactivating panel). If the app deactivates, the panel
        // must close — a key window owned by an inactive app confuses
        // system-level keyboard routing (⌘Tab, input-source switching).
        if resignActiveObserver == nil {
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.close() }
            }
        }
        // ⌘K toggles the panel from anywhere in the app.
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command],
                  event.charactersIgnoringModifiers?.lowercased() == "k"
            else { return event }
            Task { @MainActor in self.toggle() }
            return nil
        }
        // While the panel is key, arrows / ⏎ / ⌘⏎ / ⎋ drive the result list
        // (the focused NSTextField would otherwise swallow them).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isKeyWindow else { return event }
            // While an IME is composing (marked text), the input method owns
            // Return/arrows/ESC/⌘V — don't intercept.
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            switch event.keyCode {
            case 125:  // down arrow
                self.panelModel.moveSelection(by: 1)
                return nil
            case 126:  // up arrow
                self.panelModel.moveSelection(by: -1)
                return nil
            case 36, 76:  // return / keypad enter
                if self.panelModel.clipboardContent != nil {
                    // Preview card visible: ⏎ = quick-add, ⌘⏎ = add too
                    // (AI enrichment runs in the shared pipeline either way).
                    self.panelModel.quickAddFromClipboard()
                } else if event.modifierFlags.contains(.command) {
                    self.panelModel.askAI()
                } else {
                    self.panelModel.openSelected()
                }
                return nil
            case 9:  // v
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command] {
                    // ⌘V in the panel = same ingest path as everywhere else.
                    self.panelModel.pasteFromClipboard()
                    return nil
                }
                return event
            case 53:  // escape: dismiss the preview card first, then the panel
                if self.panelModel.clipboardContent != nil {
                    self.panelModel.dismissClipboardPreview()
                } else {
                    self.close()
                }
                return nil
            default:
                return event
            }
        }
    }

    // MARK: - Show / close

    func toggle() {
        if panel?.isVisible == true { close() } else { show() }
    }

    func show() {
        if panel == nil { panel = makePanel() }
        guard let panel else { return }
        position(panel)
        panelModel.didPresent()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.orderOut(nil)
    }

    // MARK: - Panel construction

    private func makePanel() -> NSPanel {
        let panel = SearchPanel(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 640, height: 480)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // shadow is drawn by the SwiftUI glass surface
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        // Shares the app's LibraryModel environment with the main window.
        panel.contentViewController = NSHostingController(
            rootView: SearchPanelView(panel: panelModel).environment(library))

        // Clicking outside (panel resigns key) closes it.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
        return panel
    }

    /// Horizontally centered, roughly a quarter down from the top of the screen.
    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { panel.center(); return }
        let frame = screen.visibleFrame
        let origin = CGPoint(
            x: frame.midX - panel.frame.width / 2,
            y: frame.maxY - frame.height * 0.22 - panel.frame.height)
        panel.setFrameOrigin(origin)
    }
}

/// Borderless panel that is allowed to become key (required for text input).
private final class SearchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
