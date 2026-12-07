import AppKit
import Carbon.HIToolbox
import Observation
import ServiceManagement
import SwiftUI

// MARK: - Zero-Permission Global Hotkeys (⌥⇧P Widget, ⌥⇧V Quick Paste, ⌥⇧R Voice Memo)

@MainActor
final class GlobalHotKeyCenter {
    static let shared = GlobalHotKeyCenter()

    private var handlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]

    private init() {}

    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        installHandlerIfNeeded()
        unregister(id: id)
        actions[id] = action

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x5049544B), id: id) // 'PITK'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs[id] = ref
        }
    }

    func unregister(id: UInt32) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        actions.removeValue(forKey: id)
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, _ in
                guard let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                if status == noErr {
                    let triggeredID = hotKeyID.id
                    Task { @MainActor in
                        GlobalHotKeyCenter.shared.fire(id: triggeredID)
                    }
                }
                return noErr
            },
            1,
            &eventSpec,
            nil,
            &handlerRef
        )
    }

    private func fire(id: UInt32) {
        actions[id]?()
    }
}

// MARK: - Universal Native AppKit Drag-and-Drop Host (Files, Web Images, URLs & Text!)

private final class ShelfDropContainerView: NSView {
    var onTargetChanged: ((Bool) -> Void)?
    var onPerformDrop: ((NSPasteboard) -> Bool)?

    private static let acceptedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .URL, .png, .tiff, .string
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(Self.acceptedTypes)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes(Self.acceptedTypes)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onTargetChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onTargetChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTargetChanged?(false)
        return onPerformDrop?(sender.draggingPasteboard) ?? false
    }
}

private final class FloatingShelfPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Native AppKit click-or-drag interaction surface for the collapsed floating orb:
/// short click expands the widget, dragging ≥ 3.5pt smoothly moves the panel across screens,
/// and right-click / drag-and-drop pass straight through to SwiftUI & ShelfDropContainerView.
private final class OrbDragClickNSView: NSView {
    var onClick: (() -> Void)?
    var onPressedChange: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        guard let window else { return }
        let startScreen = NSEvent.mouseLocation
        let startOrigin = window.frame.origin
        let dragThreshold: CGFloat = 3.5
        var didDrag = false

        onPressedChange?(true)

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            switch nextEvent.type {
            case .leftMouseDragged:
                let current = NSEvent.mouseLocation
                let dx = current.x - startScreen.x
                let dy = current.y - startScreen.y
                if !didDrag && hypot(dx, dy) >= dragThreshold {
                    didDrag = true
                    self.onPressedChange?(false)
                }
                if didDrag {
                    window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
                }
            case .leftMouseUp:
                self.onPressedChange?(false)
                if !didDrag {
                    let pt = self.convert(nextEvent.locationInWindow, from: nil)
                    if self.bounds.insetBy(dx: -8, dy: -8).contains(pt) {
                        self.onClick?()
                    }
                }
                stop.pointee = true
            default:
                break
            }
        }
    }
}

private struct OrbDragClickOverlay: NSViewRepresentable {
    let toolTip: String
    let onPressedChange: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> OrbDragClickNSView {
        let view = OrbDragClickNSView()
        view.toolTip = toolTip
        view.onPressedChange = onPressedChange
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: OrbDragClickNSView, context: Context) {
        if nsView.toolTip != toolTip {
            nsView.toolTip = toolTip
        }
        nsView.onPressedChange = onPressedChange
        nsView.onClick = onClick
    }
}

// MARK: - Persistent Desktop Quick Widget Controller

@MainActor
@Observable
final class DesktopShelfController {
    enum PinMode: String {
        case floating // Always on top above browsers/Finder for effortless drag & drop
        case desktop  // Pinned directly on the macOS desktop wallpaper layer like a native Desktop Widget

        var label: String {
            self == .floating ? "全局置顶" : "贴在桌面"
        }

        var toggled: PinMode {
            self == .floating ? .desktop : .floating
        }
    }

    enum WidgetStyle: String, CaseIterable {
        case orb   // Ultra-minimal 48×48 floating pit orb (drag-ready + 1-click expand)
        case pill  // Slim floating pill with live clipboard preview + voice + screen record
        case card  // Full desktop widget card

        var label: String {
            switch self {
            case .orb: "极简悬浮球"
            case .pill: "快捷胶囊"
            case .card: "桌面卡片"
            }
        }
    }

    private static let originXKey = "pit.shelf.originX"
    private static let originYKey = "pit.shelf.originY"
    private static let enabledKey = "pit.widget.enabled"
    private static let styleKey = "pit.widget.style"
    private static let compactKey = "pit.widget.compact"
    private static let pinModeKey = "pit.widget.pinMode"

    let library: ProjectLibrary
    let recorder: ProjectRecorder
    let voice: ProjectVoiceRecorder

    struct CaptureConfirmation: Equatable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let sourceIsX: Bool
    }

    private(set) var isVisible = false
    private(set) var style: WidgetStyle
    private(set) var pinMode: PinMode
    private(set) var isDragTargeted = false
    private(set) var feedbackMessage: String?
    private(set) var feedbackIsError = false
    private(set) var captureConfirmation: CaptureConfirmation?
    private(set) var launchAtLogin = false

    /// Optional pinned destination override; nil = follow active scope in pit.
    var pinnedProjectID: String?
    var pinnedGroupID: String?

    @ObservationIgnored private var panel: FloatingShelfPanel?
    @ObservationIgnored private var feedbackTask: Task<Void, Never>?
    @ObservationIgnored private var moveObserver: NSObjectProtocol?
    @ObservationIgnored private var onOpenMainWindow: (() -> Void)?
    @ObservationIgnored private var hotKeysConfigured = false

    init(library: ProjectLibrary, recorder: ProjectRecorder, voice: ProjectVoiceRecorder) {
        self.library = library
        self.recorder = recorder
        self.voice = voice
        if let raw = UserDefaults.standard.string(forKey: Self.styleKey),
           let saved = WidgetStyle(rawValue: raw) {
            self.style = saved
        } else {
            self.style = UserDefaults.standard.bool(forKey: Self.compactKey) ? .pill : .card
        }
        let savedMode = UserDefaults.standard.string(forKey: Self.pinModeKey) ?? PinMode.floating.rawValue
        self.pinMode = PinMode(rawValue: savedMode) ?? .floating
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    /// Starts the desktop widget & global hotkeys immediately at app launch (no need to open the main window!).
    func bootstrap(onOpenMainWindow: @escaping () -> Void) {
        self.onOpenMainWindow = onOpenMainWindow
        configureHotKeysIfNeeded()
        // Default to ON so the desktop widget is immediately ready on desktop without manually enabling it!
        let shouldShow: Bool
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            shouldShow = true
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
        } else {
            shouldShow = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        if shouldShow {
            show()
        }
    }

    func configureHotKeys(onOpenMainWindow: @escaping () -> Void) {
        self.onOpenMainWindow = onOpenMainWindow
        configureHotKeysIfNeeded()
    }

    private func configureHotKeysIfNeeded() {
        guard !hotKeysConfigured else { return }
        hotKeysConfigured = true
        let mods = UInt32(optionKey | shiftKey)

        // ⌥⇧P — Show / hide desktop quick widget
        GlobalHotKeyCenter.shared.register(id: 1, keyCode: UInt32(kVK_ANSI_P), modifiers: mods) { [weak self] in
            self?.toggle()
        }

        // ⌥⇧V — Instant clipboard stash from anywhere on macOS
        GlobalHotKeyCenter.shared.register(id: 2, keyCode: UInt32(kVK_ANSI_V), modifiers: mods) { [weak self] in
            self?.quickPasteFromAnywhere()
        }

        // ⌥⇧R — Instant voice memo capture from anywhere on macOS
        GlobalHotKeyCenter.shared.register(id: 3, keyCode: UInt32(kVK_ANSI_R), modifiers: mods) { [weak self] in
            self?.toggleVoiceCapture()
        }

        // ⌥⇧S — Instant screen recording start / stop from anywhere on macOS
        GlobalHotKeyCenter.shared.register(id: 4, keyCode: UInt32(kVK_ANSI_S), modifiers: mods) { [weak self] in
            self?.toggleScreenRecording()
        }
    }

    func show() {
        ensurePanel()
        applyPinMode()
        updatePanelSize(animated: false)
        panel?.orderFrontRegardless()
        isVisible = true
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        library.keepClipboardPollingInBackground = true
        library.startClipboardPolling()
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        library.keepClipboardPollingInBackground = false
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func setStyle(_ newStyle: WidgetStyle) {
        guard style != newStyle else { return }
        style = newStyle
        UserDefaults.standard.set(newStyle.rawValue, forKey: Self.styleKey)
        updatePanelSize(animated: true)
    }

    func toggleCompact() {
        setStyle(style == .card ? .pill : .card)
    }

    func togglePinMode() {
        pinMode = pinMode.toggled
        UserDefaults.standard.set(pinMode.rawValue, forKey: Self.pinModeKey)
        applyPinMode()
        showFeedback(pinMode == .floating ? "已切换：全局置顶悬浮" : "已切换：贴在桌面壁纸层")
    }

    func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                launchAtLogin = false
                showFeedback("已关闭开机自启")
            } else {
                try SMAppService.mainApp.register()
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                showFeedback(launchAtLogin ? "已开启开机自启（桌面常驻）" : "请在「系统设置 → 登录项」中允许 pit")
            }
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showFeedback("设置登录项失败，可将 pit 移入「应用程序」后重试", isError: true)
        }
    }

    func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = NSApp.windows.first(where: { !($0 is FloatingShelfPanel) && $0.canBecomeMain }) {
            existing.makeKeyAndOrderFront(nil)
        } else {
            onOpenMainWindow?()
        }
    }

    func resolvedDestination() -> (projectID: String, groupID: String?, label: String)? {
        if let pid = pinnedProjectID,
           let summary = library.projects.first(where: { $0.id == pid }) {
            if let gid = pinnedGroupID,
               let group = summary.groups.first(where: { $0.id == gid }) {
                return (pid, gid, group.name)
            }
            return (pid, nil, summary.project.name)
        }
        guard let target = library.ensureCaptureTarget() else { return nil }
        let label: String
        if let gid = target.preferredGroupID,
           let group = library.allGroups.first(where: { $0.id == gid }) {
            label = group.name
        } else {
            label = target.project.name
        }
        return (target.project.id, target.preferredGroupID, label)
    }

    func quickPasteFromAnywhere() {
        guard let dest = resolvedDestination() else {
            showFeedback("无法确定目标集合", isError: true)
            return
        }
        let ok = library.paste(from: .general, intoProjectID: dest.projectID, preferredGroupID: dest.groupID)
        if !isVisible { show() }
        if ok {
            showFeedback("已存入「\(dest.label)」")
        } else {
            showFeedback("剪贴板暂无可收藏内容", isError: true)
        }
    }

    func handleDrop(_ pasteboard: NSPasteboard) -> Bool {
        guard let dest = resolvedDestination() else {
            showFeedback("无法确定目标集合", isError: true)
            return false
        }
        let ok = library.ingestDroppedPasteboard(pasteboard, intoProjectID: dest.projectID, preferredGroupID: dest.groupID)
        if ok {
            showFeedback("已收入「\(dest.label)」")
        } else {
            showFeedback("暂不支持该拖入内容", isError: true)
        }
        return ok
    }

    func toggleVoiceCapture() {
        if voice.isRecording {
            voice.stopAndSave()
            updatePanelSize(animated: true)
            showFeedback("语音已整理保存")
            return
        }
        guard let dest = resolvedDestination() else { return }
        if !isVisible { show() }
        voice.start(intoProjectID: dest.projectID, preferredGroupID: dest.groupID)
        updatePanelSize(animated: true)
    }

    func toggleScreenRecording() {
        if recorder.phase == .recording {
            recorder.stop()
            showFeedback("正在保存录屏…")
            return
        }
        guard recorder.phase == .idle else { return }
        if let dest = resolvedDestination(),
           let project = library.projects.first(where: { $0.id == dest.projectID })?.project {
            recorder.chooseSource(in: project)
        } else if let target = library.ensureCaptureTarget() {
            recorder.chooseSource(in: target.project)
        }
    }

    func updatePanelSize(animated: Bool) {
        guard let panel else { return }
        let targetSize = desiredPanelSize
        var frame = panel.frame
        let dx = targetSize.width - frame.width
        let dy = targetSize.height - frame.height
        guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return }

        // Smart quadrant anchoring: right half anchors right edge, left half anchors left edge; top half anchors top edge!
        if let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            if frame.midX >= visible.midX {
                frame.origin.x -= dx
            }
            if frame.midY >= visible.midY {
                frame.origin.y -= dy
            }
            frame.size = targetSize
            frame.origin.x = max(visible.minX + 4, min(visible.maxX - frame.width - 4, frame.origin.x))
            frame.origin.y = max(visible.minY + 4, min(visible.maxY - frame.height - 4, frame.origin.y))
        } else {
            frame.origin.x -= dx
            frame.origin.y -= dy
            frame.size = targetSize
        }
        panel.setFrame(frame, display: true, animate: animated)
    }

    /// Generous transparent margin around the Liquid Glass surface so the drop shadow fades to 0% alpha before the panel edge (ZERO rectangular clip!).
    static let shadowInsets = EdgeInsets(top: 14, leading: 20, bottom: 24, trailing: 20)

    private var desiredPanelSize: CGSize {
        let extraW = Self.shadowInsets.leading + Self.shadowInsets.trailing
        let extraH = Self.shadowInsets.top + Self.shadowInsets.bottom
        if voice.isActive {
            return CGSize(width: 392 + extraW, height: 108 + extraH)
        }
        switch style {
        case .orb:
            if captureConfirmation != nil {
                return CGSize(width: 228 + extraW, height: 46 + extraH)
            }
            return CGSize(width: 46 + extraW, height: 46 + extraH)
        case .pill:
            let hasPreview = library.clipboardPreview != nil && recorder.phase != .recording
            let hasConfirm = captureConfirmation != nil
            return CGSize(width: ((hasPreview || hasConfirm) ? 372 : 268) + extraW, height: 44 + extraH)
        case .card:
            return CGSize(width: 268 + extraW, height: 178 + extraH)
        }
    }

    private func applyPinMode() {
        guard let panel else { return }
        switch pinMode {
        case .floating:
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        case .desktop:
            // Sits directly on the macOS desktop layer alongside Desktop icons & native widgets!
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        }
    }

    func showCaptureConfirmation(title: String, subtitle: String?, sourceIsX: Bool) {
        feedbackTask?.cancel()
        feedbackMessage = title
        feedbackIsError = false
        captureConfirmation = CaptureConfirmation(title: title, subtitle: subtitle, sourceIsX: sourceIsX)
        if isVisible {
            updatePanelSize(animated: true)
            panel?.orderFrontRegardless()
        }
        feedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled, let self else { return }
            self.captureConfirmation = nil
            self.feedbackMessage = nil
            if self.isVisible {
                self.updatePanelSize(animated: true)
            }
        }
    }

    private func showFeedback(_ message: String, isError: Bool = false) {
        feedbackTask?.cancel()
        captureConfirmation = nil
        feedbackMessage = message
        feedbackIsError = isError
        feedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.1))
            guard !Task.isCancelled, let self else { return }
            self.feedbackMessage = nil
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let initialSize = desiredPanelSize
        let origin = restoredOrigin(for: initialSize)
        let rect = NSRect(origin: origin, size: initialSize)

        let p = FloatingShelfPanel(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true

        let dropHost = ShelfDropContainerView(frame: NSRect(origin: .zero, size: initialSize))
        dropHost.autoresizingMask = [.width, .height]
        dropHost.onTargetChanged = { [weak self] targeted in
            Task { @MainActor [weak self] in
                self?.isDragTargeted = targeted
            }
        }
        dropHost.onPerformDrop = { [weak self] pb in
            self?.handleDrop(pb) ?? false
        }

        let hosting = NSHostingView(rootView: DesktopWidgetView(controller: self))
        hosting.frame = dropHost.bounds
        hosting.autoresizingMask = [.width, .height]
        dropHost.addSubview(hosting)
        p.contentView = dropHost

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: p,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let frame = self?.panel?.frame else { return }
                UserDefaults.standard.set(Double(frame.origin.x), forKey: Self.originXKey)
                UserDefaults.standard.set(Double(frame.origin.y), forKey: Self.originYKey)
            }
        }

        panel = p
        applyPinMode()
    }

    private func restoredOrigin(for size: CGSize) -> NSPoint {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if UserDefaults.standard.object(forKey: Self.originXKey) != nil,
           UserDefaults.standard.object(forKey: Self.originYKey) != nil {
            let x = CGFloat(UserDefaults.standard.double(forKey: Self.originXKey))
            let y = CGFloat(UserDefaults.standard.double(forKey: Self.originYKey))
            let clampedX = max(visible.minX + 12, min(visible.maxX - size.width - 12, x))
            let clampedY = max(visible.minY + 12, min(visible.maxY - size.height - 12, y))
            return NSPoint(x: clampedX, y: clampedY)
        }
        // Default cleanly in the upper-right desktop widget zone (like macOS Sonoma/Sequoia widgets!)
        return NSPoint(
            x: visible.maxX - size.width - 22,
            y: visible.maxY - size.height - 26
        )
    }
}

// MARK: - Genuine Behind-Window Desktop Glass Modifier

private struct DesktopWidgetGlassModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let rim = LinearGradient(
            stops: [
                .init(color: ProjectAppearance.glassInnerStroke, location: 0.0),
                .init(color: ProjectAppearance.glassMidStroke, location: 0.28),
                .init(color: ProjectAppearance.glassSideStroke, location: 0.62),
                .init(color: ProjectAppearance.glassBottomStroke, location: 1.0),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        content
            .background {
                ZStack {
                    VisualEffectSurface(
                        material: colorScheme == .dark ? .hudWindow : .popover,
                        blendingMode: .behindWindow,
                        cornerRadius: radius
                    )
                    ProjectAppearance.glassFill
                }
                .clipShape(shape)
            }
            .overlay(shape.strokeBorder(rim, lineWidth: 0.7).allowsHitTesting(false))
            .overlay(shape.stroke(ProjectAppearance.glassOuterStroke, lineWidth: 0.5).allowsHitTesting(false))
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.14), radius: 9, y: 4)
    }
}

/// Miniature vector tribute to the Concept F "pit" logo (warm ivory squircle + graphite pill + vermilion glass orb).
private struct PitMiniLogoMark: View {
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(Color(red: 0.96, green: 0.95, blue: 0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5)
                )

            // Dark graphite vertical pill
            Capsule()
                .fill(Color(red: 0.14, green: 0.16, blue: 0.20))
                .frame(width: size * 0.20, height: size * 0.62)
                .offset(x: -size * 0.14, y: size * 0.02)

            // Translucent vermilion glass circle overlapping to form "p"
            Circle()
                .fill(Color(red: 0.98, green: 0.36, blue: 0.24).opacity(0.84))
                .frame(width: size * 0.44, height: size * 0.44)
                .offset(x: size * 0.09, y: -size * 0.06)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Native macOS Desktop Quick Widget View

private struct DesktopWidgetView: View {
    let controller: DesktopShelfController
    @AppStorage("pit.studio.theme") private var themeRaw = StudioThemeMode.dark.rawValue
    @State private var hoveringThumb = false
    @State private var orbPressed = false

    private var themeMode: StudioThemeMode {
        StudioThemeMode(rawValue: themeRaw) ?? .dark
    }

    var body: some View {
        Group {
            if controller.voice.isActive {
                LiveVoiceRecorderBar(voice: controller.voice, compact: true)
            } else {
                switch controller.style {
                case .orb:
                    collapsedOrbWidget
                case .pill:
                    compactPillWidget
                case .card:
                    fullDesktopWidgetCard
                }
            }
        }
        .padding(DesktopShelfController.shadowInsets)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(themeMode.colorScheme)
        .contextMenu { widgetContextMenu }
        .onChange(of: controller.voice.phase) { _, _ in
            controller.updatePanelSize(animated: true)
        }
        .onChange(of: controller.library.clipboardPreview != nil) { _, _ in
            if controller.style == .pill {
                controller.updatePanelSize(animated: true)
            }
        }
        .onChange(of: controller.recorder.phase) { _, _ in
            if controller.style == .pill {
                controller.updatePanelSize(animated: true)
            }
        }
    }

    // MARK: Mode 0 — Ultra-Minimal Collapsed Floating Orb (50 × 50, Drag-Ready + 1-Click Expand!)

    private var collapsedOrbWidget: some View {
        let targeted = controller.isDragTargeted
        let recordingScreen = controller.recorder.phase == .recording
        let hasClipboard = controller.library.clipboardPreview != nil
        let targetName = controller.resolvedDestination()?.label ?? "灵感收集"

        let helpText = recordingScreen
            ? "正在录屏 · 点击停止并保存，拖动可移动位置 (⌥⇧S)"
            : "点击展开 pit 快捷胶囊，拖动可移动位置，或直接拖入任意文件/图片存入「\(targetName)」"

        return Group {
            if let confirmation = controller.captureConfirmation, !recordingScreen {
                // Smooth Dynamic-Island style "已存入" confirmation banner morphing out of the collapsed orb!
                HStack(spacing: 9) {
                    ZStack {
                        Circle()
                            .fill(Color.green.opacity(0.18))
                            .frame(width: 28, height: 28)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.green)
                    }
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(confirmation.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle = confirmation.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(width: 228, height: 46)
                .modifier(DesktopWidgetGlassModifier(radius: 23))
                .overlay(
                    Capsule()
                        .strokeBorder(Color.green.opacity(0.65), lineWidth: 1.2)
                        .allowsHitTesting(false)
                )
                .contentShape(Capsule())
                .onTapGesture {
                    controller.openMainWindow()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else {
                ZStack {
                    if recordingScreen {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(ProjectAppearance.ink, in: Circle())
                    } else if let _ = controller.feedbackMessage {
                        Image(systemName: controller.feedbackIsError ? "exclamationmark" : "checkmark")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(controller.feedbackIsError ? ProjectAppearance.ink : Color.green)
                    } else if targeted {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(ProjectAppearance.selectionBlue)
                    } else {
                        PitMiniLogoMark(size: 28)
                    }
                }
                .frame(width: 46, height: 46)
                .modifier(DesktopWidgetGlassModifier(radius: 23))
                .overlay(
                    Circle()
                        .strokeBorder(
                            (recordingScreen ? ProjectAppearance.ink : ProjectAppearance.selectionBlue)
                                .opacity((targeted || recordingScreen) ? 0.95 : 0),
                            lineWidth: 2
                        )
                        .allowsHitTesting(false)
                )
                .overlay(alignment: .topTrailing) {
                    // Subtle cobalt dot signals live clipboard content is waiting to be stashed!
                    if hasClipboard && !recordingScreen && !targeted && controller.feedbackMessage == nil {
                        Circle()
                            .fill(ProjectAppearance.selectionBlue)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.2))
                            .offset(x: -3, y: 3)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    OrbDragClickOverlay(
                        toolTip: helpText,
                        onPressedChange: { pressed in
                            orbPressed = pressed
                        },
                        onClick: {
                            if NSEvent.modifierFlags.contains(.option) {
                                controller.openMainWindow()
                            } else if recordingScreen {
                                controller.toggleScreenRecording()
                            } else {
                                controller.setStyle(.pill)
                            }
                        }
                    )
                    .clipShape(Circle())
                }
                .scaleEffect(orbPressed ? 0.93 : 1.0)
                .contentShape(Circle())
            }
        }
        .animation(.easeOut(duration: 0.16), value: controller.captureConfirmation?.id)
        .animation(.easeOut(duration: 0.12), value: orbPressed)
        .animation(.easeOut(duration: 0.14), value: targeted)
    }

    // MARK: Mode A — Standard Desktop Widget Card (264 × 176)

    private var fullDesktopWidgetCard: some View {
        let targetName = controller.resolvedDestination()?.label ?? "灵感收集"
        let targeted = controller.isDragTargeted
        let recordingScreen = controller.recorder.phase == .recording

        return VStack(spacing: 10) {
            // 1. Widget Header: pit brand + Destination Picker + Pin/Compact/Open buttons
            HStack(spacing: 6) {
                PitMiniLogoMark(size: 20)

                destinationPickerMenu(label: targetName, compact: false)

                Spacer(minLength: 2)

                widgetHeaderButton(
                    symbol: controller.pinMode == .floating ? "pin.fill" : "pin.slash",
                    active: controller.pinMode == .floating,
                    help: controller.pinMode == .floating
                        ? "当前：全局置顶（点击改为贴在桌面壁纸层）"
                        : "当前：贴在桌面（点击改为全局置顶悬浮）"
                ) {
                    controller.togglePinMode()
                }

                widgetHeaderButton(
                    symbol: "minus",
                    help: "收起为极简悬浮球"
                ) {
                    controller.setStyle(.orb)
                }

                widgetHeaderButton(
                    symbol: "arrow.down.right.and.arrow.up.left",
                    help: "收起为快捷胶囊"
                ) {
                    controller.setStyle(.pill)
                }

                widgetHeaderButton(
                    symbol: "arrow.up.forward.app",
                    help: "打开 pit 主窗口"
                ) {
                    controller.openMainWindow()
                }
            }

            // 2. Center Interactive Drop + Live Clipboard Preview Well
            centerDropAndClipboardWell(targetName: targetName, targeted: targeted)

            // 3. Bottom Quick Actions Row (Paste / Voice / Screen Record)
            let hasClipboardCTA = controller.library.clipboardPreview != nil && !targeted && controller.feedbackMessage == nil
            HStack(spacing: 6) {
                widgetActionPill(
                    title: "粘贴",
                    icon: "doc.on.clipboard",
                    accent: hasClipboardCTA ? nil : ProjectAppearance.selectionBlue,
                    help: "立即粘贴剪贴板到「\(targetName)」(⌥⇧V)"
                ) {
                    controller.quickPasteFromAnywhere()
                }

                widgetActionPill(
                    title: "语音",
                    icon: "mic.fill",
                    accent: nil,
                    help: "语音输入（保留原音频 + 整理文字 ⌥⇧R）"
                ) {
                    controller.toggleVoiceCapture()
                }

                widgetActionPill(
                    title: recordingScreen ? "停止" : "录屏",
                    icon: recordingScreen ? "stop.fill" : "record.circle",
                    accent: recordingScreen ? ProjectAppearance.ink : nil,
                    help: recordingScreen ? "停止并保存录屏" : "快捷录屏并存入 pit"
                ) {
                    controller.toggleScreenRecording()
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(DesktopWidgetGlassModifier(radius: 22))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(ProjectAppearance.selectionBlue.opacity(targeted ? 0.95 : 0), lineWidth: 2)
                .allowsHitTesting(false)
        )
        .animation(.easeOut(duration: 0.14), value: targeted)
    }

    @ViewBuilder
    private func centerDropAndClipboardWell(targetName: String, targeted: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)

        ZStack {
            shape
                .fill(targeted ? ProjectAppearance.selectionBlue.opacity(0.14) : ProjectAppearance.pill.opacity(0.75))
            shape
                .strokeBorder(
                    targeted ? ProjectAppearance.selectionBlue : ProjectAppearance.line,
                    style: StrokeStyle(lineWidth: targeted ? 1.5 : 0.8, dash: targeted ? [5, 3] : [])
                )

            if let confirmation = controller.captureConfirmation {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(confirmation.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle = confirmation.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .transition(.opacity)
            } else if let feedback = controller.feedbackMessage {
                HStack(spacing: 7) {
                    Image(systemName: controller.feedbackIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(controller.feedbackIsError ? ProjectAppearance.ink : Color.green)
                    Text(feedback)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .transition(.opacity)
            } else if targeted {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ProjectAppearance.selectionBlue)
                    Text("松开即存入「\(targetName)」")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            } else if let clip = controller.library.clipboardPreview {
                // Live Clipboard Quick-Stash Card right inside the Desktop Widget!
                liveClipboardMiniRow(clip)
                    .padding(.horizontal, 9)
            } else {
                VStack(spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("拖入文件、图片或链接")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.86))
                    }
                    Text("复制内容后也会自动出现在这里")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(height: 68)
    }

    private func liveClipboardMiniRow(_ content: PastePipeline.ClipboardContent) -> some View {
        let media = controller.library.clipboardMedia
        let summary = clipboardLabel(for: content, media: media)

        return HStack(spacing: 8) {
            ZStack {
                if let thumb = media?.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else if let favicon = media?.favicon {
                    ProjectAppearance.paper
                    Image(nsImage: favicon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                } else {
                    ProjectAppearance.pillHover
                    Image(systemName: summary.icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.82))
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ProjectAppearance.line, lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("剪贴板 · \(summary.tag)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                controller.quickPasteFromAnywhere()
            } label: {
                Text("存入")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(ProjectAppearance.selectionBlue, in: Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()

            Button {
                controller.library.dismissClipboardPreview()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("忽略此剪贴板预览")
        }
    }

    // MARK: Mode B — Ultra-Minimal Floating Pill (44pt Sleek Dynamic Island Proportions!)

    private var compactPillWidget: some View {
        let targetName = controller.resolvedDestination()?.label ?? "灵感收集"
        let targeted = controller.isDragTargeted
        let recordingScreen = controller.recorder.phase == .recording
        let clip = recordingScreen ? nil : controller.library.clipboardPreview
        let media = controller.library.clipboardMedia

        return HStack(spacing: 8) {
            // Left visual: pulsing red dot while recording, live clipboard thumbnail (hover reveals × dismiss), or Pit mark
            if recordingScreen {
                Circle()
                    .fill(ProjectAppearance.ink)
                    .frame(width: 8, height: 8)
                    .padding(.leading, 4)
            } else if let clip, !targeted, controller.feedbackMessage == nil {
                let info = clipboardLabel(for: clip, media: media)
                let thumbAspect: CGFloat = {
                    guard let t = media?.thumbnail, t.size.height > 0 else { return 1.0 }
                    return t.size.width / t.size.height
                }()
                let isExtremeStrip = thumbAspect > 2.2 || thumbAspect < 0.45
                ZStack {
                    if let thumb = media?.thumbnail {
                        if isExtremeStrip {
                            ProjectAppearance.paper
                            Image(nsImage: thumb)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .padding(2)
                        } else {
                            Image(nsImage: thumb)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFill()
                        }
                    } else if let favicon = media?.favicon {
                        ProjectAppearance.paper
                        Image(nsImage: favicon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                    } else {
                        ProjectAppearance.pillHover
                        Image(systemName: info.icon)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.84))
                    }

                    // Hovering thumbnail reveals clean dismiss button without taking extra horizontal space!
                    if hoveringThumb {
                        Color.black.opacity(0.58)
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: isExtremeStrip ? 38 : 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: isExtremeStrip ? 9 : 15, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: isExtremeStrip ? 9 : 15, style: .continuous)
                        .strokeBorder(ProjectAppearance.line, lineWidth: 0.5)
                )
                .onHover { hoveringThumb = $0 }
                .onTapGesture { controller.library.dismissClipboardPreview() }
                .help("点击忽略当前剪贴板预览")
            } else {
                Button {
                    controller.openMainWindow()
                } label: {
                    PitMiniLogoMark(size: 24)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("打开 pit 主窗口")
            }

            // Center: Recording / Feedback / Drop / Live Clipboard Title + Target Folder
            if recordingScreen {
                Text("正在录屏 · \(targetName)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let confirmation = controller.captureConfirmation {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(confirmation.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle = confirmation.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if let feedback = controller.feedbackMessage {
                HStack(spacing: 5) {
                    Image(systemName: controller.feedbackIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(controller.feedbackIsError ? ProjectAppearance.ink : Color.green)
                    Text(feedback)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if targeted {
                Text("松开存入「\(targetName)」")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ProjectAppearance.selectionBlue)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let clip {
                let info = clipboardLabel(for: clip, media: media)
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    destinationPickerMenu(label: targetName, compact: true, subtle: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                destinationPickerMenu(label: targetName, compact: true, subtle: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Right: Single focal CTA + whisper divider + bare airy monochrome icons (zero grey-circle clutter!)
            if recordingScreen {
                Button { controller.toggleScreenRecording() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("停止")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 24)
                    .background(ProjectAppearance.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("停止并保存录屏 (⌥⇧S)")
            } else {
                if clip != nil && !targeted && controller.feedbackMessage == nil {
                    Button { controller.quickPasteFromAnywhere() } label: {
                        Text("存入")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 24)
                            .background(ProjectAppearance.selectionBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("立即存入「\(targetName)」(⌥⇧V)")
                } else {
                    FloatingBarIconButton(
                        symbol: "doc.on.clipboard",
                        help: "一键粘贴剪贴板 (⌥⇧V)",
                        tint: ProjectAppearance.selectionBlue
                    ) {
                        controller.quickPasteFromAnywhere()
                    }
                }

                Rectangle()
                    .fill(ProjectAppearance.line)
                    .frame(width: 0.75, height: 14)

                HStack(spacing: 1) {
                    FloatingBarIconButton(
                        symbol: "mic",
                        help: "语音输入（原声 + 整理文字 ⌥⇧R）"
                    ) {
                        controller.toggleVoiceCapture()
                    }

                    FloatingBarIconButton(
                        symbol: "record.circle",
                        help: "录制屏幕 / 窗口 (⌥⇧S)",
                        disabled: controller.recorder.phase != .idle
                    ) {
                        controller.toggleScreenRecording()
                    }

                    FloatingBarIconButton(
                        symbol: "arrow.up.forward.app",
                        help: "打开 pit 主窗口"
                    ) {
                        controller.openMainWindow()
                    }

                    FloatingBarIconButton(
                        symbol: "minus",
                        help: "收起为悬浮球（右键可切换桌面卡片）"
                    ) {
                        controller.setStyle(.orb)
                    }
                }
            }
        }
        .padding(.leading, clip != nil && !targeted && controller.feedbackMessage == nil ? 7 : 10)
        .padding(.trailing, 8)
        .frame(height: 44)
        .modifier(DesktopWidgetGlassModifier(radius: 22))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    (recordingScreen
                     ? ProjectAppearance.ink
                     : (controller.captureConfirmation != nil ? Color.green : ProjectAppearance.selectionBlue))
                        .opacity((targeted || recordingScreen || controller.captureConfirmation != nil) ? 0.85 : 0),
                    lineWidth: controller.captureConfirmation != nil ? 1.3 : 1.8
                )
                .allowsHitTesting(false)
        )
        .animation(.easeOut(duration: 0.16), value: controller.captureConfirmation?.id)
        .animation(.easeOut(duration: 0.14), value: targeted)
    }

    // MARK: Shared Subviews & Menus

    private func destinationPickerMenu(label: String, compact: Bool, subtle: Bool = false) -> some View {
        Menu {
            Button {
                controller.pinnedProjectID = nil
                controller.pinnedGroupID = nil
            } label: {
                HStack {
                    Text("跟随主窗口目录")
                    if controller.pinnedProjectID == nil { Image(systemName: "checkmark") }
                }
            }

            if !controller.library.projects.isEmpty {
                Divider()
                ForEach(controller.library.projects) { summary in
                    let folders = summary.folders
                    if folders.isEmpty {
                        Button(summary.project.name) {
                            controller.pinnedProjectID = summary.project.id
                            controller.pinnedGroupID = nil
                        }
                    } else {
                        Menu(summary.project.name) {
                            Button("根目录（自动分类）") {
                                controller.pinnedProjectID = summary.project.id
                                controller.pinnedGroupID = nil
                            }
                            Divider()
                            ForEach(folders) { folder in
                                Button(folder.name) {
                                    controller.pinnedProjectID = summary.project.id
                                    controller.pinnedGroupID = folder.id
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            Text("\(label) ▾")
                .font(.system(size: subtle ? 10 : (compact ? 12 : 12.5), weight: subtle ? .medium : .semibold))
                .foregroundStyle(subtle ? Color.secondary : Color.primary)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .focusEffectDisabled()
        .help("切换默认存入的目标集合/文件夹")
    }

    private func widgetHeaderButton(symbol: String, active: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active ? ProjectAppearance.selectionBlue : Color.secondary)
                .frame(width: 22, height: 22)
                .background(active ? ProjectAppearance.selectionBlue.opacity(0.14) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private func widgetActionPill(title: String, icon: String, accent: Color?, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(accent != nil ? .white : Color.primary.opacity(0.88))
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(accent ?? ProjectAppearance.pillHover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    @ViewBuilder
    private var widgetContextMenu: some View {
        Button("打开 pit 主窗口") { controller.openMainWindow() }
        Divider()
        Button("一键粘贴剪贴板 (⌥⇧V)") { controller.quickPasteFromAnywhere() }
        Button(controller.voice.isRecording ? "停止并保存语音 (⌥⇧R)" : "语音输入 (⌥⇧R)") {
            controller.toggleVoiceCapture()
        }
        Button(controller.recorder.phase == .recording ? "停止并保存录屏 (⌥⇧S)" : "开始录屏 (⌥⇧S)") {
            controller.toggleScreenRecording()
        }
        Divider()
        ForEach(DesktopShelfController.WidgetStyle.allCases, id: \.self) { option in
            Button {
                controller.setStyle(option)
            } label: {
                if controller.style == option {
                    Label("形态：\(option.label)", systemImage: "checkmark")
                } else {
                    Text("形态：\(option.label)")
                }
            }
        }
        Button(controller.pinMode == .floating ? "层级：改为贴在桌面壁纸层" : "层级：改为全局置顶悬浮") {
            controller.togglePinMode()
        }
        Divider()
        Button {
            controller.toggleLaunchAtLogin()
        } label: {
            if controller.launchAtLogin {
                Label("开机自动启动（已开启）", systemImage: "checkmark")
            } else {
                Text("开机自动启动（桌面常驻）")
            }
        }
        Button("Chrome 插件（自动同步 X 书签）…") {
            controller.openMainWindow()
            NotificationCenter.default.post(name: .pitOpenChromeExtensionSheet, object: nil)
        }
        Divider()
        Button("隐藏桌面小组件 (⌥⇧P)") { controller.hide() }
    }

    private func clipboardLabel(
        for content: PastePipeline.ClipboardContent,
        media: ProjectLibrary.ClipboardRichMedia?
    ) -> (icon: String, title: String, tag: String) {
        switch content {
        case .image(let img):
            let w = Int(img.size.width), h = Int(img.size.height)
            return ("photo", "剪贴板图片", w > 0 ? "\(w)×\(h)" : "图片")
        case .imageFile(let name):
            return ("photo", name, "图片文件")
        case .videoFile(let name):
            return ("play.rectangle", name, "视频文件")
        case .documentFile(let name, let ext):
            let s = VaultIcons.documentStyle(for: ext)
            return (s.icon, name, s.badge)
        case .link(let url):
            let host = media?.host ?? url.host ?? "链接"
            return ("link", (media?.title?.isEmpty == false ? media!.title! : host), host)
        case .text(let str):
            let first = str.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? str
            return ("doc.text", String(first.prefix(28)), "\(str.count)字")
        }
    }
}

// MARK: - Reusable Live Voice Recorder HUD Bar (Used in BOTH Main Window & Desktop Widget!)

struct LiveVoiceRecorderBar: View {
    let voice: ProjectVoiceRecorder
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(voice.phase == .finishing ? Color.orange : ProjectAppearance.ink)
                        .frame(width: 7, height: 7)
                    Text(voice.phase == .finishing ? "整理文字中…" : VoiceTextFormatter.formatDuration(voice.elapsed))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize()
                }

                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(Array(voice.levels.enumerated()), id: \.offset) { _, level in
                        Capsule()
                            .fill(ProjectAppearance.ink.opacity(0.88))
                            .frame(width: 2.5, height: max(4, level * 22))
                    }
                }
                .frame(height: 24)
                .animation(.linear(duration: 0.06), value: voice.levels)

                Spacer(minLength: 4)

                Button {
                    voice.localeOption = (voice.localeOption == .zhCN) ? .enUS : .zhCN
                } label: {
                    Text(voice.localeOption.shortLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(ProjectAppearance.pill, in: Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(voice.phase != .recording)
                .help("当前识别语言：\(voice.localeOption.displayName)")

                Button {
                    voice.cancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(ProjectAppearance.pill, in: Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(voice.phase == .finishing)
                .help("取消录音")

                Button {
                    voice.stopAndSave()
                } label: {
                    HStack(spacing: 4) {
                        if voice.phase == .finishing {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        Text("保存")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(ProjectAppearance.selectionBlue, in: Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(voice.phase != .recording)
                .help("完成录音并保留原音频 + 整理文字")
            }

            Text(voice.liveTranscript.isEmpty
                 ? (voice.speechAvailable ? "正在聆听，请直接说话…" : "正在录制原声（未开启语音识别，仅保留音频）")
                 : voice.liveTranscript)
                .font(.system(size: 12))
                .foregroundStyle(voice.liveTranscript.isEmpty ? Color.secondary.opacity(0.72) : Color.primary.opacity(0.88))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: compact ? nil : 430)
        .modifier(DesktopWidgetGlassModifier(radius: 18))
    }
}
