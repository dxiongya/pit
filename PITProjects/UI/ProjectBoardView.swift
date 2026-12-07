import AppKit
import Observation
import SwiftUI

// MARK: - Isolated High-Frequency Gesture States (Zero Parent Body Re-evaluation!)

@MainActor
@Observable
final class BoardPinchState {
    var previewScale: CGFloat = 1.0
    var anchor: UnitPoint = .center
}

/// Non-observable bridge allowing ProjectWindow to drive continuous optical pinch zoom & silk cross-dissolve handoff.
@MainActor
final class BoardZoomAnchorBridge {
    struct SavedAnchor {
        let itemID: String
        let relativeY: CGFloat
        let viewportOffsetY: CGFloat
    }

    var captureHandler: ((NSPoint?) -> Void)?
    var updatePinchAnchorHandler: ((NSPoint?) -> Void)?
    var boardWidthProvider: (() -> CGFloat)?
    var captureGhostHandler: ((CGFloat, UnitPoint) -> Void)?
    var animateGhostDissolveHandler: ((CGFloat, Double) -> Void)?
    var clearGhostHandler: (() -> Void)?
    var pendingAnchor: SavedAnchor?

    func captureBeforeZoom(at windowPoint: NSPoint? = nil) {
        captureHandler?(windowPoint)
    }

    func updatePinchAnchor(at windowPoint: NSPoint? = nil) {
        updatePinchAnchorHandler?(windowPoint)
    }

    func captureTransitionGhost(scale: CGFloat, anchor: UnitPoint) {
        captureGhostHandler?(scale, anchor)
    }

    func animateGhostDissolve(toScale endScale: CGFloat, duration: Double) {
        animateGhostDissolveHandler?(endScale, duration)
    }

    func clearTransitionGhost() {
        clearGhostHandler?()
    }

    var currentBoardWidth: CGFloat {
        boardWidthProvider?() ?? 1000
    }
}

private struct GhostTileSnapshot: Identifiable {
    let id: String
    let item: Item
    let frame: CGRect
    let image: NSImage?
    let isSelected: Bool
}

private struct ZoomTransitionGhost {
    let id: Int
    let viewportSize: CGSize
    let scrollY: CGFloat
    let anchor: UnitPoint
    let tiles: [GhostTileSnapshot]
}

@MainActor
@Observable
private final class BoardZoomGhostState {
    var activeGhost: ZoomTransitionGhost? = nil
    var opacity: Double = 0
    var scale: CGFloat = 1.0
    var blur: CGFloat = 0
    @ObservationIgnored var nextID: Int = 0
}

private struct ZoomDissolveGhostOverlay: View {
    let state: BoardZoomGhostState

    var body: some View {
        if let ghost = state.activeGhost {
            ZStack(alignment: .topLeading) {
                ProjectAppearance.canvas

                ZStack(alignment: .topLeading) {
                    Color.clear
                    ForEach(ghost.tiles) { tile in
                        GhostTileView(tile: tile)
                            .frame(width: tile.frame.width, height: tile.frame.height)
                            .position(x: tile.frame.midX, y: tile.frame.midY - ghost.scrollY)
                    }
                }
                .frame(width: ghost.viewportSize.width, height: ghost.viewportSize.height, alignment: .topLeading)
                .clipped()
                .scaleEffect(state.scale, anchor: ghost.anchor)
            }
            .frame(width: ghost.viewportSize.width, height: ghost.viewportSize.height, alignment: .topLeading)
            .clipped()
            .drawingGroup()
            .blur(radius: state.blur)
            .opacity(state.opacity)
            .allowsHitTesting(false)
        }
    }
}

private struct GhostTileView: View {
    let tile: GhostTileSnapshot

    var body: some View {
        Group {
            if let image = tile.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: tile.frame.width, height: tile.frame.height)
                    .clipped()
            } else if tile.item.type == .image || tile.item.type == .video {
                Rectangle()
                    .fill(ProjectAppearance.mediaWell)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let title = tile.item.title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                    }
                    if let body = tile.item.summary ?? tile.item.contentText, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(tile.item.type == .link ? ProjectAppearance.paper : ProjectAppearance.notePaper)
            }
        }
        .overlay {
            if tile.isSelected {
                Rectangle()
                    .strokeBorder(ProjectAppearance.selectionBlue, lineWidth: 2.5)
            }
        }
    }
}

@MainActor
@Observable
private final class MarqueeOverlayState {
    var rect: CGRect? = nil
    var count: Int = 0
}

private struct MarqueeOverlayView: View {
    let state: MarqueeOverlayState

    var body: some View {
        if let rect = state.rect, rect.width > 2 || rect.height > 2 {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(ProjectAppearance.selectionBlue.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(ProjectAppearance.selectionBlue.opacity(0.92), lineWidth: 1.25)
                    )

                if rect.width > 34 && rect.height > 28 && state.count > 0 {
                    Text("\(state.count)")
                        .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(ProjectAppearance.selectionBlue, in: Capsule())
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                        .padding(5)
                }
            }
            .frame(width: max(1, rect.width), height: max(1, rect.height))
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
        }
    }
}

private struct PinchScaleContainer<Content: View>: View {
    let pinchState: BoardPinchState
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .scaleEffect(pinchState.previewScale, anchor: pinchState.anchor)
    }
}

private struct ConditionalBatchDraggable: ViewModifier {
    let enabled: Bool
    let payload: String
    let badgeCount: Int
    let previewImage: NSImage?
    let previewTitle: String

    func body(content: Content) -> some View {
        if enabled {
            content.draggable(payload) {
                HStack(spacing: 8) {
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Image(systemName: "square.stack.fill")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(badgeCount > 1 ? "移动 \(badgeCount) 项素材" : previewTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("拖至左侧文件夹以归档")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(ProjectAppearance.selectionBlue.opacity(0.65), lineWidth: 1)
                )
            }
        } else {
            content
        }
    }
}

// MARK: - Native AppKit Coordinate Anchor & Zero-Overhead Scroll Viewport Observer

@MainActor
@Observable
private final class VirtualViewportState {
    /// Virtualize only above this threshold so typical libraries (<= 240 items) trigger ZERO SwiftUI diffs while scrolling.
    static let virtualizationThreshold = 240

    var bandTop: CGFloat = 0
    var viewportHeight: CGFloat = 900
    var measuredRevision: Int = 0

    @ObservationIgnored var measuredHeights: [String: (width: CGFloat, height: CGFloat)] = [:]
    @ObservationIgnored private var pendingMeasureTask: Task<Void, Never>?

    func updateVisibleRect(_ rect: CGRect) {
        // Coarse 640pt bands cut virtualization diff frequency by ~2.7x on large (>240 item) walls
        let nextBand = floor(max(0, rect.minY) / 640.0) * 640.0
        let nextHeight = ceil(max(400, rect.height) / 160.0) * 160.0
        if abs(bandTop - nextBand) > 0.5 {
            bandTop = nextBand
        }
        if abs(viewportHeight - nextHeight) > 0.5 {
            viewportHeight = nextHeight
        }
    }

    func resetScroll() {
        if bandTop != 0 {
            bandTop = 0
        }
    }

    func recordMeasuredHeight(id: String, width: CGFloat, height: CGFloat) {
        guard height.isFinite, height > 20, width.isFinite, width > 10 else { return }
        let roundedH = ceil(height)
        if let existing = measuredHeights[id],
           abs(existing.width - width) < 2.0,
           abs(existing.height - roundedH) <= 1.5 {
            return
        }
        measuredHeights[id] = (width: width, height: roundedH)
        guard pendingMeasureTask == nil else { return }
        pendingMeasureTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.pendingMeasureTask = nil
            self.measuredRevision &+= 1
        }
    }
}

@MainActor
private final class VirtualMasonryLayoutCache {
    struct Key: Equatable {
        let itemsRevision: Int
        let widthBucket: Int
        let zoomWidthBucket: Int
        let ratioRevision: Int
        let measuredRevision: Int
    }

    private var lastKey: Key?
    private var lastSnapshot = VirtualMasonrySnapshot(
        containerWidth: 0, columnWidth: 0, spacing: 2, columns: 1, totalHeight: 0,
        frames: [], frameByID: [:], columnItemIDs: [], columnByID: [:]
    )

    func snapshot(
        key: Key,
        items: [Item],
        containerWidth: CGFloat,
        minColumnWidth: CGFloat,
        spacing: CGFloat,
        measuredHeights: [String: (width: CGFloat, height: CGFloat)]
    ) -> VirtualMasonrySnapshot {
        if lastKey == key {
            return lastSnapshot
        }
        let computed = VirtualMasonryEngine.compute(
            items: items,
            containerWidth: containerWidth,
            minColumnWidth: minColumnWidth,
            spacing: spacing,
            measuredHeights: measuredHeights
        )
        lastKey = key
        lastSnapshot = computed
        return computed
    }
}

private struct VisibleTileEntry: Identifiable {
    let id: String
    let item: Item
    let frame: CGRect
}

private struct TypographicHeightMeasurer: View {
    let onMeasure: (CGFloat) -> Void

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { onMeasure(proxy.size.height) }
                .onChange(of: proxy.size.height) { _, newHeight in
                    onMeasure(newHeight)
                }
        }
        .allowsHitTesting(false)
    }
}

private final class BoardAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var onVisibleRectChange: ((CGRect) -> Void)?
    var trackScrollViewport = false
    private weak var observedClipView: NSClipView?
    private weak var observedScrollView: NSScrollView?
    private nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var liveScrollStartObserver: NSObjectProtocol?
    private nonisolated(unsafe) var liveScrollEndObserver: NSObjectProtocol?
    private var lastReportedSize: CGSize = .zero

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachScrollObserverIfNeeded()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachScrollObserverIfNeeded()
    }

    override func layout() {
        super.layout()
        attachScrollObserverIfNeeded()
        // Never mutate SwiftUI @Observable state synchronously inside NSView.layout()
        guard trackScrollViewport, let scrollView = enclosingScrollView else { return }
        let size = scrollView.documentVisibleRect.size
        if abs(size.width - lastReportedSize.width) > 1 || abs(size.height - lastReportedSize.height) > 1 {
            lastReportedSize = size
            DispatchQueue.main.async { [weak self] in
                self?.reportCurrentVisibleRect()
            }
        }
    }

    func currentScrollY() -> CGFloat {
        guard let scrollView = enclosingScrollView else { return 0 }
        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        let clipTopLeft = CGPoint(x: clipBounds.minX, y: clipView.isFlipped ? clipBounds.minY : clipBounds.maxY)
        return max(0, convert(clipTopLeft, from: clipView).y)
    }

    func scrollToTop() {
        scrollToY(0)
    }

    func scrollToY(_ targetY: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let clipHeight = scrollView.contentView.bounds.height
        let maxY = max(0, docHeight - clipHeight)
        let clampedY = max(0, min(maxY, targetY))
        scrollView.documentView?.scroll(NSPoint(x: 0, y: clampedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if trackScrollViewport {
            reportCurrentVisibleRect()
        }
    }

    private func attachScrollObserverIfNeeded() {
        guard onVisibleRectChange != nil else { return }
        guard let scrollView = enclosingScrollView else {
            detachScrollObserver()
            return
        }
        let clipView = scrollView.contentView
        if observedClipView === clipView && observedScrollView === scrollView { return }
        detachScrollObserver()
        observedClipView = clipView
        observedScrollView = scrollView
        clipView.postsBoundsChangedNotifications = true

        // Zero-allocation synchronous MainActor handler (no per-frame Task spawning!)
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                BoardScrollGate.shared.noteScrollActivity()
                if self?.trackScrollViewport == true {
                    self?.reportCurrentVisibleRect()
                }
            }
        }
        liveScrollStartObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                BoardScrollGate.shared.beginLiveScroll()
            }
        }
        liveScrollEndObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                BoardScrollGate.shared.endLiveScroll()
            }
        }
        if trackScrollViewport {
            DispatchQueue.main.async { [weak self] in
                self?.reportCurrentVisibleRect()
            }
        }
    }

    private func detachScrollObserver() {
        if let observer = boundsObserver {
            NotificationCenter.default.removeObserver(observer)
            boundsObserver = nil
        }
        if let observer = liveScrollStartObserver {
            NotificationCenter.default.removeObserver(observer)
            liveScrollStartObserver = nil
        }
        if let observer = liveScrollEndObserver {
            NotificationCenter.default.removeObserver(observer)
            liveScrollEndObserver = nil
        }
        observedClipView = nil
        observedScrollView = nil
    }

    private func reportCurrentVisibleRect() {
        guard let onVisibleRectChange, let scrollView = enclosingScrollView else { return }
        onVisibleRectChange(scrollView.documentVisibleRect)
    }

    deinit {
        if let observer = boundsObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = liveScrollStartObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = liveScrollEndObserver { NotificationCenter.default.removeObserver(observer) }
    }
}

@MainActor
private final class BoardAnchorReference {
    weak var view: BoardAnchorNSView?
}

private struct BoardAnchorView: NSViewRepresentable {
    let reference: BoardAnchorReference
    var trackScrollViewport: Bool = false
    var onVisibleRectChange: ((CGRect) -> Void)? = nil

    func makeNSView(context: Context) -> BoardAnchorNSView {
        let view = BoardAnchorNSView()
        view.trackScrollViewport = trackScrollViewport
        view.onVisibleRectChange = onVisibleRectChange
        reference.view = view
        return view
    }

    func updateNSView(_ nsView: BoardAnchorNSView, context: Context) {
        nsView.trackScrollViewport = trackScrollViewport
        nsView.onVisibleRectChange = onVisibleRectChange
        reference.view = nsView
    }
}

/// Non-observable mutable tracking state for AppKit marquee & long-press mouse monitor (zero SwiftUI invalidations!).
@MainActor
private final class MarqueeTracker {
    var mouseMonitor: Any?
    var start: CGPoint?
    var active = false
    var baseSelection: Set<String> = []
    var modifiers: NSEvent.ModifierFlags = []
    var longPressWorkItem: DispatchWorkItem?
    var didTriggerLongPress = false
}

// MARK: - Viewport-Virtualized Full-Bleed Masonry Wall (120fps Scroll + 10,000-Item Ready + Marquee Multi-Select!)

struct ProjectBoardView: View {
    let library: ProjectLibrary
    let zoomCardWidth: CGFloat
    let pinchState: BoardPinchState
    let zoomAnchor: BoardZoomAnchorBridge
    let removeItems: ([Item]) -> Void
    let triggerImport: () -> Void
    let triggerNewFolder: () -> Void

    @State private var viewportRef = BoardAnchorReference()
    @State private var contentRef = BoardAnchorReference()
    @State private var frameRegistry = MasonryFrameRegistry()
    @State private var viewportState = VirtualViewportState()
    @State private var layoutCache = VirtualMasonryLayoutCache()
    @State private var marqueeState = MarqueeOverlayState()
    @State private var ghostState = BoardZoomGhostState()
    @State private var tracker = MarqueeTracker()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var spacing: CGFloat {
        BoardZoom.spacing(for: zoomCardWidth)
    }

    var body: some View {
        let items = library.selectedItems
        let ratioRevision = ProjectMediaCache.shared.ratioNotifier.revision
        let measuredRevision = viewportState.measuredRevision

        if items.isEmpty {
            emptyState
                .padding(.top, 56)
                .contextMenu { canvasContextMenu(hasItems: false) }
        } else {
            let selectedIDs = library.selectedItemIDs
            let selectionModeActive = !selectedIDs.isEmpty
            // O(selectedCount) payload instead of scanning all N items!
            let batchCount = selectedIDs.count
            let batchPayload: String = batchCount > 1 ? ("items:" + selectedIDs.joined(separator: ",")) : ""

            GeometryReader { scrollProxy in
                let boardWidth = max(1, scrollProxy.size.width)
                let layoutKey = VirtualMasonryLayoutCache.Key(
                    itemsRevision: library.itemsRevision,
                    widthBucket: Int(boardWidth.rounded()),
                    zoomWidthBucket: Int((zoomCardWidth * 2).rounded()),
                    ratioRevision: ratioRevision,
                    measuredRevision: measuredRevision
                )
                let snapshot = layoutCache.snapshot(
                    key: layoutKey,
                    items: items,
                    containerWidth: boardWidth,
                    minColumnWidth: zoomCardWidth,
                    spacing: spacing,
                    measuredHeights: viewportState.measuredHeights
                )
                let _ = {
                    frameRegistry.frames = snapshot.frameByID
                    frameRegistry.snapshot = snapshot
                }()

                // Keep all tiles mounted for libraries <= 240 items so scrolling triggers ZERO SwiftUI view-tree diffs or remount hitches!
                // For massive libraries (> 240 items), virtualize with coarse 640pt bands and generous 1400pt overscan.
                let useVirtualization = items.count > VirtualViewportState.virtualizationThreshold
                let visibleEntries: [VisibleTileEntry] = {
                    if !useVirtualization {
                        var all: [VisibleTileEntry] = []
                        all.reserveCapacity(items.count)
                        for i in snapshot.frames.indices {
                            let item = items[i]
                            all.append(VisibleTileEntry(id: item.id, item: item, frame: snapshot.frames[i]))
                        }
                        return all
                    }
                    let overscan = max(1400, max(scrollProxy.size.height, viewportState.viewportHeight) * 1.8)
                    let visMinY = viewportState.bandTop - overscan
                    let visMaxY = viewportState.bandTop + max(scrollProxy.size.height, viewportState.viewportHeight) + 640 + overscan
                    var result: [VisibleTileEntry] = []
                    result.reserveCapacity(min(items.count, 120))
                    for i in snapshot.frames.indices {
                        let f = snapshot.frames[i]
                        if f.maxY >= visMinY && f.minY <= visMaxY {
                            let item = items[i]
                            result.append(VisibleTileEntry(id: item.id, item: item, frame: f))
                        }
                    }
                    return result
                }()

                // Apply GPU optical pinch lens directly on the clipped ScrollView viewport so the pixel under the mouse
                // stays 100% locked while all surrounding cards zoom radially together at 120fps!
                PinchScaleContainer(pinchState: pinchState) {
                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            // Invisible blank-space click & right-click catch layer beneath the wall
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    library.clearSelection()
                                }
                                .contextMenu { canvasContextMenu(hasItems: true) }

                            PositionedMasonryLayout(
                                totalWidth: snapshot.containerWidth,
                                totalHeight: snapshot.totalHeight
                            ) {
                                ForEach(visibleEntries) { entry in
                                    let isSelected = selectedIDs.contains(entry.id)
                                    tile(
                                        for: entry.item,
                                        frame: entry.frame,
                                        isSelected: isSelected,
                                        selectionModeActive: selectionModeActive,
                                        batchCount: batchCount,
                                        batchPayload: batchPayload
                                    )
                                }
                            }
                            .padding(.bottom, 84)

                            // Isolated 120fps Marquee Rectangle (redraws ONLY itself during drag!)
                            MarqueeOverlayView(state: marqueeState)
                        }
                        .frame(minHeight: scrollProxy.size.height, alignment: .top)
                        .background(
                            BoardAnchorView(reference: contentRef, trackScrollViewport: useVirtualization) { visibleRect in
                                viewportState.updateVisibleRect(visibleRect)
                            }
                            .allowsHitTesting(false)
                        )
                    }
                    // Start cleanly edge-to-edge right at y = 0 so colorful content refracts behind floating glass pills!
                    .scrollIndicators(.automatic)
                }
                .clipped()
                .overlay {
                    ZoomDissolveGhostOverlay(state: ghostState)
                }
                .background(BoardAnchorView(reference: viewportRef).allowsHitTesting(false))
                .onChange(of: library.scope) { _, _ in
                    zoomAnchor.pendingAnchor = nil
                    ghostState.activeGhost = nil
                    viewportState.resetScroll()
                    contentRef.view?.scrollToTop()
                }
                .onChange(of: zoomCardWidth) { _, newWidth in
                    restoreScrollToAnchoredCard(for: newWidth, boardWidth: boardWidth, items: items)
                }
                .onAppear {
                    wireZoomAnchorHandlers()
                    startMarqueeMonitor()
                }
                .onDisappear {
                    zoomAnchor.captureHandler = nil
                    zoomAnchor.updatePinchAnchorHandler = nil
                    zoomAnchor.boardWidthProvider = nil
                    zoomAnchor.captureGhostHandler = nil
                    zoomAnchor.animateGhostDissolveHandler = nil
                    zoomAnchor.clearGhostHandler = nil
                    ghostState.activeGhost = nil
                    stopMarqueeMonitor()
                }
            }
        }
    }

    // MARK: - Cursor-Anchored Board Zoom (Locks Card Under Mouse During Pinch / ⌘+ / ⌘-)

    private func wireZoomAnchorHandlers() {
        zoomAnchor.captureHandler = { [viewportRef, contentRef, frameRegistry, zoomAnchor] windowPoint in
            guard let viewport = viewportRef.view,
                  let content = contentRef.view,
                  let window = viewport.window else { return }

            let winPt = windowPoint ?? window.mouseLocationOutsideOfEventStream
            let vpBounds = viewport.bounds
            let rawVpPt = viewport.convert(winPt, from: nil)

            // If cursor is inside the board wall (and not on the top/bottom floating chrome), anchor to the cursor;
            // otherwise anchor to the center of the visible viewport.
            let useCursor = vpBounds.contains(rawVpPt) && (rawVpPt.y - vpBounds.minY) > 46
            let vpPt = useCursor ? rawVpPt : CGPoint(x: vpBounds.midX, y: vpBounds.midY)
            let gridPt = content.convert(vpPt, from: viewport)

            guard let anchorHit = nearestCard(to: gridPt, in: frameRegistry.frames) else { return }
            let relY = max(0, min(1, (gridPt.y - anchorHit.frame.minY) / max(1, anchorHit.frame.height)))
            let viewportOffsetY = vpPt.y - vpBounds.minY

            zoomAnchor.pendingAnchor = BoardZoomAnchorBridge.SavedAnchor(
                itemID: anchorHit.id,
                relativeY: relY,
                viewportOffsetY: viewportOffsetY
            )
        }

        zoomAnchor.boardWidthProvider = { [viewportRef] in
            max(1, viewportRef.view?.bounds.width ?? 1000)
        }

        zoomAnchor.updatePinchAnchorHandler = { [viewportRef, pinchState] windowPoint in
            guard let viewport = viewportRef.view,
                  let window = viewport.window else { return }

            let winPt = windowPoint ?? window.mouseLocationOutsideOfEventStream
            let vpBounds = viewport.bounds
            let rawVpPt = viewport.convert(winPt, from: nil)
            let vpPt = vpBounds.contains(rawVpPt) ? rawVpPt : CGPoint(x: vpBounds.midX, y: vpBounds.midY)

            // Exact normalized cursor coordinate inside the visible viewport!
            let nx = max(0, min(1, (vpPt.x - vpBounds.minX) / max(1, vpBounds.width)))
            let ny = max(0, min(1, (vpPt.y - vpBounds.minY) / max(1, vpBounds.height)))
            pinchState.anchor = UnitPoint(x: nx, y: ny)
        }

        zoomAnchor.captureGhostHandler = { [viewportRef, contentRef, frameRegistry, ghostState, library] scale, anchor in
            guard let viewport = viewportRef.view,
                  let content = contentRef.view else { return }
            let vpSize = viewport.bounds.size
            guard vpSize.width > 1, vpSize.height > 1 else { return }

            let scrollY = content.currentScrollY()
            let minY = scrollY - 60
            let maxY = scrollY + vpSize.height + 60
            let selectedIDs = library.selectedItemIDs
            let items = library.selectedItems

            var tiles: [GhostTileSnapshot] = []
            tiles.reserveCapacity(32)
            for item in items {
                guard let frame = frameRegistry.frames[item.id],
                      frame.maxY >= minY && frame.minY <= maxY else { continue }
                let img = item.thumbPath.flatMap { ProjectMediaCache.shared.cachedImage(for: $0) }
                tiles.append(GhostTileSnapshot(
                    id: item.id,
                    item: item,
                    frame: frame,
                    image: img,
                    isSelected: selectedIDs.contains(item.id)
                ))
            }

            ghostState.nextID &+= 1
            let ghost = ZoomTransitionGhost(
                id: ghostState.nextID,
                viewportSize: vpSize,
                scrollY: scrollY,
                anchor: anchor,
                tiles: tiles
            )
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                ghostState.activeGhost = ghost
                ghostState.opacity = 1.0
                ghostState.scale = scale
                ghostState.blur = 0
            }
        }

        zoomAnchor.animateGhostDissolveHandler = { [ghostState] endScale, duration in
            guard ghostState.activeGhost != nil else { return }
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)) {
                ghostState.opacity = 0
                ghostState.scale = endScale
                ghostState.blur = 2.0
            }
        }

        zoomAnchor.clearGhostHandler = { [ghostState] in
            guard ghostState.activeGhost != nil else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                ghostState.activeGhost = nil
                ghostState.opacity = 0
                ghostState.scale = 1.0
                ghostState.blur = 0
            }
        }
    }

    private func restoreScrollToAnchoredCard(for newCardWidth: CGFloat, boardWidth: CGFloat, items: [Item]) {
        guard let saved = zoomAnchor.pendingAnchor else { return }
        zoomAnchor.pendingAnchor = nil

        let projected = VirtualMasonryEngine.compute(
            items: items,
            containerWidth: boardWidth,
            minColumnWidth: newCardWidth,
            spacing: BoardZoom.spacing(for: newCardWidth),
            measuredHeights: viewportState.measuredHeights
        )
        guard let newFrame = projected.frameByID[saved.itemID] else { return }

        let viewportH = max(1, viewportRef.view?.bounds.height ?? viewportState.viewportHeight)
        let maxScrollY = max(0, projected.totalHeight + 84 - viewportH)
        let newPointY = newFrame.minY + saved.relativeY * newFrame.height
        let targetY = max(0, min(maxScrollY, newPointY - saved.viewportOffsetY))

        // Align residual handoff anchor to the card's exact settled position in the viewport so there is zero lateral drift!
        let actualViewportY = newPointY - targetY
        let nx = max(0, min(1, newFrame.midX / max(1, boardWidth)))
        let ny = max(0, min(1, actualViewportY / viewportH))
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            pinchState.anchor = UnitPoint(x: nx, y: ny)
        }

        // Update scroll both immediately and right after documentView frame updates (zero bounce!)
        contentRef.view?.scrollToY(targetY)
        DispatchQueue.main.async { [contentRef] in
            contentRef.view?.scrollToY(targetY)
        }
    }

    private func nearestCard(to point: CGPoint, in frames: [String: CGRect]) -> (id: String, frame: CGRect)? {
        if let direct = frames.first(where: { $0.value.contains(point) }) {
            return (direct.key, direct.value)
        }
        var bestID: String?
        var bestFrame: CGRect = .zero
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for (id, frame) in frames {
            let clampedX = max(frame.minX, min(point.x, frame.maxX))
            let clampedY = max(frame.minY, min(point.y, frame.maxY))
            let dx = point.x - clampedX
            let dy = point.y - clampedY
            let d2 = dx * dx + dy * dy
            if d2 < bestDistSq {
                bestDistSq = d2
                bestID = id
                bestFrame = frame
            }
        }
        guard let bestID else { return nil }
        return (bestID, bestFrame)
    }

    // MARK: - Native AppKit Marquee Monitor (Zero Conflict with Click, Double-Click, Drag & Right-Click!)

    private func startMarqueeMonitor() {
        guard tracker.mouseMonitor == nil else { return }
        tracker.mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            handleMarqueeMouseEvent(event)
        }
    }

    private func stopMarqueeMonitor() {
        if let monitor = tracker.mouseMonitor { NSEvent.removeMonitor(monitor) }
        tracker.mouseMonitor = nil
        resetMarquee()
    }

    private func resetMarquee() {
        tracker.longPressWorkItem?.cancel()
        tracker.longPressWorkItem = nil
        tracker.didTriggerLongPress = false
        marqueeState.rect = nil
        marqueeState.count = 0
        tracker.start = nil
        tracker.active = false
        tracker.baseSelection = []
    }

    private func handleMarqueeMouseEvent(_ event: NSEvent) -> NSEvent? {
        guard let viewport = viewportRef.view,
              let content = contentRef.view,
              let window = viewport.window,
              event.window === window,
              window.attachedSheet == nil,
              library.detail == nil
        else {
            if tracker.active { resetMarquee() }
            return event
        }

        switch event.type {
        case .leftMouseDown:
            resetMarquee()
            guard event.clickCount == 1 else { return event }

            // Ensure pointer is inside the visible board viewport (flipped top-down coordinates!)
            let vpPt = viewport.convert(event.locationInWindow, from: nil)
            let vpBounds = viewport.bounds
            guard vpBounds.contains(vpPt) else { return event }

            let vpLeftX = vpPt.x - vpBounds.minX
            let vpTopY = vpPt.y - vpBounds.minY
            let vpWidth = vpBounds.width
            let vpHeight = vpBounds.height

            // Never intercept drags on floating top glass pills or bottom selection/clipboard docks
            if vpTopY < 48 && (vpLeftX < 280 || vpLeftX > vpWidth - 340) { return event }
            if vpTopY > vpHeight - 66 && vpLeftX < 360 && !library.selectedItemIDs.isEmpty { return event }
            let bottomRightReserve: CGFloat = library.clipboardPreview != nil ? 490 : 76
            if vpTopY > vpHeight - 86 && vpLeftX > vpWidth - bottomRightReserve { return event }

            // Exact point inside MasonryLayout coordinates (content.isFlipped == true -> 1:1!)
            let gridPt = content.convert(event.locationInWindow, from: nil)
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // If pressing an ALREADY-SELECTED tile without ⌘/⇧, let AppKit `.draggable` drag all selected items!
            let startedOnSelectedTile = frameRegistry.frames.contains { id, frame in
                library.selectedItemIDs.contains(id) && frame.contains(gridPt)
            }
            if startedOnSelectedTile && !mods.contains(.command) && !mods.contains(.shift) {
                return event
            }

            // Long-press (0.42s) on any card in normal browse mode smoothly enters Multi-Select Mode!
            if library.selectedItemIDs.isEmpty && !mods.contains(.command) && !mods.contains(.shift),
               let hitID = frameRegistry.frames.first(where: { $0.value.contains(gridPt) })?.key {
                let work = DispatchWorkItem { [weak tracker, library] in
                    MainActor.assumeIsolated {
                        guard let tracker, !tracker.active, tracker.start != nil else { return }
                        guard let item = library.selectedItems.first(where: { $0.id == hitID }) else { return }
                        tracker.didTriggerLongPress = true
                        tracker.start = nil
                        HoverVideoCoordinator.shared.stopAll()
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        library.selectOnly(item)
                    }
                }
                tracker.longPressWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
            }

            tracker.start = gridPt
            tracker.modifiers = mods
            tracker.baseSelection = (mods.contains(.command) || mods.contains(.shift))
                ? library.selectedItemIDs
                : []
            return event

        case .leftMouseDragged:
            guard let start = tracker.start else { return event }
            let current = content.convert(event.locationInWindow, from: nil)

            if !tracker.active {
                let dist = hypot(current.x - start.x, current.y - start.y)
                guard dist >= 6 else { return event }
                tracker.longPressWorkItem?.cancel()
                tracker.longPressWorkItem = nil
                tracker.active = true
            }

            // Optional smooth edge auto-scroll if backed by NSScrollView
            if let scrollView = content.enclosingScrollView {
                let vpPt = viewport.convert(event.locationInWindow, from: nil)
                let vpTopY = vpPt.y - viewport.bounds.minY
                let clipBounds = scrollView.contentView.bounds
                if vpTopY < 32 {
                    scrollView.documentView?.scroll(NSPoint(x: clipBounds.minX, y: max(0, clipBounds.minY - 14)))
                } else if vpTopY > viewport.bounds.height - 32 {
                    let maxY = max(0, (scrollView.documentView?.bounds.height ?? 0) - clipBounds.height)
                    scrollView.documentView?.scroll(NSPoint(x: clipBounds.minX, y: min(maxY, clipBounds.minY + 14)))
                }
            }

            let rect = CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y)
            )
            marqueeState.rect = rect

            var hitIDs = Set<String>()
            for (id, frame) in frameRegistry.frames where frame.intersects(rect) {
                hitIDs.insert(id)
            }

            let updated: Set<String>
            if tracker.modifiers.contains(.command) {
                updated = tracker.baseSelection.symmetricDifference(hitIDs)
            } else if tracker.modifiers.contains(.shift) {
                updated = tracker.baseSelection.union(hitIDs)
            } else {
                updated = hitIDs
            }
            marqueeState.count = updated.count
            if updated != library.selectedItemIDs {
                library.setSelection(updated)
            }
            return nil

        case .leftMouseUp:
            if tracker.active || tracker.didTriggerLongPress {
                resetMarquee()
                return nil // Swallow mouseUp so releasing marquee or long-press never opens Lightbox or collapses selection!
            }
            resetMarquee()
            return event

        default:
            return event
        }
    }

    // MARK: - Masonry Tile (Equatable Diffing + O(1) Lookups + Batch Drag + Rich Context Menu)

    private func tile(
        for item: Item,
        frame: CGRect,
        isSelected: Bool,
        selectionModeActive: Bool,
        batchCount: Int,
        batchPayload: String
    ) -> some View {
        let externalURL: URL? = if item.type == .link {
            item.contentText.flatMap(PastePipeline.singleLineHTTPURL)
        } else if item.isDocumentFile {
            item.fileURL
        } else {
            nil
        }
        let folderLabel = library.folderLabel(for: item)
        let linkMedia = library.linkMedia(for: item)
        let supportsHoverVideo = (item.type == .video && item.fileURL != nil) || (linkMedia?.hasVideo == true)
        let dragCount = isSelected ? max(1, batchCount) : 1
        let dragPayload = (isSelected && batchCount > 1) ? batchPayload : "item:\(item.id)"
        let thumbImage = isSelected ? item.thumbPath.flatMap { ProjectMediaCache.shared.cachedImage(for: $0) } : nil
        let isFixedMedia = VirtualMasonryEngine.isDeterministicMediaTile(item)

        return ProjectResourceCard(
            item: item,
            folderLabel: folderLabel,
            linkMedia: linkMedia,
            tags: library.tags(for: item),
            isSelected: isSelected,
            selectionModeActive: selectionModeActive,
            onToggleSelect: { library.toggleSelection(item) },
            onPreview: { library.open(item) },
            onCopy: { library.copy(item) },
            onQuickLook: item.fileURL != nil ? { library.quickLook(item) } : nil,
            onOpenExternal: externalURL.map { url in { NSWorkspace.shared.open(url) } },
            resolveHoverVideoURL: supportsHoverVideo ? { library.hoverVideoURL(for: item) } : nil
        )
        .equatable()
        .background {
            if !isFixedMedia {
                TypographicHeightMeasurer { measuredHeight in
                    viewportState.recordMeasuredHeight(id: item.id, width: frame.width, height: measuredHeight)
                }
            }
        }
        .layoutValue(key: MasonryFrameKey.self, value: frame)
        .layoutValue(key: MasonryFixedHeightKey.self, value: isFixedMedia)
        .layoutValue(key: MasonryItemIDKey.self, value: item.id)
        .contentShape(Rectangle())
        .onTapGesture {
            handleTileClick(item)
        }
        .accessibilityAction(named: "打开") { library.open(item) }
        .modifier(
            ConditionalBatchDraggable(
                enabled: isSelected,
                payload: dragPayload,
                badgeCount: dragCount,
                previewImage: thumbImage,
                previewTitle: shortTitle(for: item)
            )
        )
        .contextMenu {
            itemContextMenu(for: item, externalURL: externalURL)
        }
    }

    private func handleTileClick(_ item: Item) {
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []

        if flags.contains(.command) {
            library.toggleSelection(item)
        } else if flags.contains(.shift) {
            library.selectRange(to: item)
        } else if !library.selectedItemIDs.isEmpty {
            // Already in multi-select mode (entered via long-press / marquee / ⌘-click): tap toggles items cleanly!
            library.toggleSelection(item)
        } else {
            // Browse-first default: single click opens directly without sticky blue selection boxes!
            library.open(item)
        }
    }

    // MARK: - Pro Single & Multi-Select Context Menus

    @ViewBuilder
    private func itemContextMenu(for item: Item, externalURL: URL?) -> some View {
        let targets = library.contextTargets(for: item)
        let isBatch = targets.count > 1

        if isBatch {
            let fileTargets = targets.filter { $0.fileURL != nil }
            let linkTargets = targets.filter {
                $0.type == .link && $0.contentText.flatMap(PastePipeline.singleLineHTTPURL) != nil
            }
            let deletable = targets.filter { $0.status != .pending }

            Text("已选中 \(targets.count) 项素材")

            Divider()

            Button {
                library.open(item)
            } label: {
                Label("预览「\(shortTitle(for: item))」", systemImage: "eye")
            }
            .disabled((item.status == .pending && item.type != .link) || item.status == .failed)

            Button {
                library.copyItems(targets)
            } label: {
                Label("复制 \(targets.count) 项素材", systemImage: "doc.on.doc")
            }

            Menu {
                ForEach(ShareExpiry.allCases) { expiry in
                    Button(expiry.title) {
                        library.shareItems(targets, expiry: expiry)
                    }
                }
            } label: {
                Label("生成分享链接（\(targets.count) 项）", systemImage: "square.and.arrow.up")
            }

            if !fileTargets.isEmpty {
                Button {
                    library.revealItemsInFinder(fileTargets)
                } label: {
                    Label("在访达中显示 \(fileTargets.count) 个文件", systemImage: "folder")
                }
            }

            if !linkTargets.isEmpty {
                Button {
                    library.openLinksInBrowser(linkTargets)
                } label: {
                    Label("在浏览器中打开 \(linkTargets.count) 个链接", systemImage: "arrow.up.right")
                }
            }

            if !library.projects.isEmpty {
                Divider()
                Menu {
                    moveMenuContent(for: targets)
                } label: {
                    Label("将 \(targets.count) 项移动到文件夹", systemImage: "folder.badge.plus")
                }
            }

            Divider()

            Button {
                library.selectAll()
            } label: {
                Label("全选当前列表", systemImage: "checkmark.circle")
            }

            Button {
                library.clearSelection()
            } label: {
                Label("取消选择", systemImage: "xmark.circle")
            }

            Divider()

            Button(role: .destructive) {
                removeItems(deletable)
            } label: {
                Label("删除 \(deletable.count) 项素材…", systemImage: "trash")
            }
            .disabled(deletable.isEmpty)
        } else {
            Button {
                library.open(item)
            } label: {
                Label("打开预览", systemImage: "eye")
            }
            .disabled((item.status == .pending && item.type != .link) || item.status == .failed)

            if item.fileURL != nil {
                Button {
                    library.quickLook(item)
                } label: {
                    Label("Quick Look 快速查看", systemImage: "macwindow")
                }
            }

            if let externalURL {
                Button {
                    NSWorkspace.shared.open(externalURL)
                } label: {
                    Label(item.type == .link ? "在浏览器中打开" : "使用默认应用打开", systemImage: "arrow.up.right")
                }
            }

            Button {
                library.copy(item)
            } label: {
                Label(copyTitle(for: item), systemImage: "doc.on.doc")
            }

            Menu {
                ForEach(ShareExpiry.allCases) { expiry in
                    Button(expiry.title) {
                        library.shareItems([item], expiry: expiry)
                    }
                }
            } label: {
                Label("生成分享链接", systemImage: "square.and.arrow.up")
            }
            .disabled(item.status == .pending)

            if item.fileURL != nil {
                Button {
                    library.revealInFinder(item)
                } label: {
                    Label("在访达中显示", systemImage: "folder")
                }
            }

            Button {
                library.reanalyze(item)
            } label: {
                Label("重新识别文字与标签 (OCR)", systemImage: "sparkles")
            }

            Divider()

            let selected = library.selectedItemIDs.contains(item.id)
            Button {
                library.toggleSelection(item)
            } label: {
                Label(selected ? "取消选中" : "进入多选（也可长按卡片）", systemImage: selected ? "checkmark.circle.fill" : "checkmark.circle")
            }

            if !library.projects.isEmpty {
                Menu {
                    moveMenuContent(for: [item])
                } label: {
                    Label("移动到文件夹", systemImage: "folder.badge.plus")
                }
            }

            Divider()

            Button(role: .destructive) {
                removeItems([item])
            } label: {
                Label("删除素材…", systemImage: "trash")
            }
            .disabled(item.status == .pending)
        }
    }

    @ViewBuilder
    private func canvasContextMenu(hasItems: Bool) -> some View {
        Button {
            library.paste()
        } label: {
            Label("粘贴剪贴板 (⌘V)", systemImage: "doc.on.clipboard")
        }

        Button(action: triggerImport) {
            Label("导入本地文件…", systemImage: "square.and.arrow.down")
        }

        if hasItems {
            Divider()
            Button {
                library.selectAll()
            } label: {
                Label("全选素材 (⌘A)", systemImage: "checkmark.circle")
            }
            if !library.selectedItemIDs.isEmpty {
                Button {
                    library.clearSelection()
                } label: {
                    Label("取消选择 (Esc)", systemImage: "xmark.circle")
                }
            }
        }

        Divider()
        Button(action: triggerNewFolder) {
            Label(library.scope.projectID != nil ? "新建子文件夹…" : "新建集合…", systemImage: "folder.badge.plus")
        }
    }

    @ViewBuilder
    private func moveMenuContent(for targets: [Item]) -> some View {
        ForEach(library.projects) { summary in
            let rootFolders = library.childFolders(of: nil, in: summary.project.id)
            if rootFolders.isEmpty {
                Button(summary.project.name) {
                    _ = library.moveItems(targets, toProjectID: summary.project.id)
                }
            } else {
                Menu(summary.project.name) {
                    Button("根目录（自动分类）") {
                        _ = library.moveItems(targets, toProjectID: summary.project.id)
                    }
                    Divider()
                    ForEach(rootFolders) { folder in
                        folderMoveSubmenu(folder, targets: targets)
                    }
                }
            }
        }
    }

    private func folderMoveSubmenu(_ folder: ProjectGroup, targets: [Item]) -> AnyView {
        let children = library.childFolders(of: folder.id, in: folder.projectID)
        let allAlreadyHere = targets.allSatisfy { $0.collectionID == folder.id }

        if children.isEmpty {
            return AnyView(
                Button(folder.name) {
                    _ = library.moveItems(targets, toGroupID: folder.id)
                }
                .disabled(allAlreadyHere)
            )
        }
        return AnyView(
            Menu(folder.name) {
                Button("放入「\(folder.name)」") {
                    _ = library.moveItems(targets, toGroupID: folder.id)
                }
                .disabled(allAlreadyHere)
                Divider()
                ForEach(children) { child in
                    folderMoveSubmenu(child, targets: targets)
                }
            }
        )
    }

    private func shortTitle(for item: Item) -> String {
        if let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title.count > 16 ? String(title.prefix(16)) + "…" : title
        }
        switch item.type {
        case .image: return "图片"
        case .video: return "视频"
        case .link: return "链接"
        case .text: return "笔记"
        }
    }

    private func copyTitle(for item: Item) -> String {
        if item.isDocumentFile { return "复制文件" }
        switch item.type {
        case .link: return "复制链接"
        case .text: return "复制文本"
        case .image: return "复制图片"
        case .video: return "复制视频文件"
        }
    }

    private var emptyState: some View {
        Group {
            if !library.search.isEmpty || library.type != nil || library.activeTag != nil {
                ProjectEmptyState(
                    icon: "magnifyingglass",
                    title: "没有找到匹配的素材",
                    message: "换个关键词，或重置上方的类型与标签筛选试试。"
                ) {
                    Button("重置筛选") {
                        library.search = ""
                        library.type = nil
                        library.activeTag = nil
                    }
                    .buttonStyle(ProjectActionStyle())
                }
            } else {
                ProjectEmptyState(
                    icon: "sparkles.rectangle.stack",
                    title: "「\(library.currentTitle)」还是空的",
                    message: "直接按 ⌘V 粘贴图片、视频、链接或笔记，或将文件拖入窗口即可收入这里。"
                ) {
                    HStack(spacing: 10) {
                        Button { library.paste() } label: {
                            Label("粘贴剪贴板 (⌘V)", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(ProjectActionStyle(prominent: true))

                        Button(action: triggerImport) {
                            Label("导入本地文件", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(ProjectActionStyle())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Unified Monochrome Liquid Glass Sidebar Folder Row

struct FolderTreeRow: View {
    let title: String
    let icon: String
    let count: Int
    let depth: Int
    let showDisclosureSlot: Bool
    let hasChildren: Bool
    let isExpanded: Bool
    let isSelected: Bool
    var dropHighlighted = false
    let onToggleExpand: () -> Void
    let onSelect: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if depth > 0 {
                Spacer().frame(width: CGFloat(depth) * 15)
            }

            if showDisclosureSlot {
                if hasChildren {
                    Button(action: onToggleExpand) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary.opacity(0.65))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 13, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                } else {
                    Spacer().frame(width: 13)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(width: 18, height: 18)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 6)

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(isSelected ? Color.primary.opacity(0.78) : Color.secondary.opacity(0.65))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 30)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                onSelect()
                if hasChildren { onToggleExpand() }
            }
            .onTapGesture(count: 1) {
                onSelect()
            }
        }
        .padding(.leading, showDisclosureSlot ? 5 : 10)
        .padding(.trailing, 10)
        .background {
            if dropHighlighted {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ProjectAppearance.selectionBlue.opacity(0.20))
            } else if isSelected {
                // Clean, modern flat-translucent glass selection (zero glossy bevel)
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(ProjectAppearance.sidebarSelectionFill)
            } else if hovering {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(ProjectAppearance.pill)
            }
        }
        .overlay {
            if dropHighlighted {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ProjectAppearance.selectionBlue, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Empty State

struct ProjectEmptyState<ActionContent: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder let actions: () -> ActionContent

    init(icon: String, title: String, message: String,
         @ViewBuilder actions: @escaping () -> ActionContent = { EmptyView() }) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 52, height: 52)
                .projectGlass(radius: 16)
                .accessibilityHidden(true)

            VStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }

            actions()
                .padding(.top, 4)
        }
        .padding(32)
    }
}
