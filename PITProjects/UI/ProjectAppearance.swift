import AppKit
import AVFoundation
import ImageIO
import Observation
import SwiftUI

// MARK: - Native macOS Vibrancy Bridge (Behind-Window & Within-Window Liquid Glass)

struct VisualEffectSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    var state: NSVisualEffectView.State = .active
    var cornerRadius: CGFloat = 0

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.wantsLayer = true
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        applyCornerMask(to: view)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.material != material { view.material = material }
        if view.blendingMode != blendingMode { view.blendingMode = blendingMode }
        if view.state != state { view.state = state }
        applyCornerMask(to: view)
    }

    private func applyCornerMask(to view: NSVisualEffectView) {
        if cornerRadius > 0 {
            if view.layer?.cornerRadius != cornerRadius {
                view.wantsLayer = true
                view.layer?.cornerRadius = cornerRadius
                view.layer?.cornerCurve = .continuous
                view.layer?.masksToBounds = true
                view.maskImage = Self.roundedMaskImage(cornerRadius: cornerRadius)
            }
        } else if view.maskImage != nil {
            view.maskImage = nil
            view.layer?.cornerRadius = 0
        }
    }

    /// Official AppKit stretchable rounded mask so WindowServer's `.behindWindow` blur never bleeds as a rectangle outside rounded corners.
    private static func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let r = max(1, cornerRadius)
        let edge = ceil(r * 2 + 2)
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - Studio Appearance Preference (Signature Dark Liquid Glass Default)

enum StudioThemeMode: String, CaseIterable {
    case dark
    case light

    var colorScheme: ColorScheme {
        self == .dark ? .dark : .light
    }

    var toggleIcon: String {
        self == .dark ? "sun.max" : "moon"
    }

    var toggleHelp: String {
        self == .dark ? "切换浅色通透模式" : "切换深色通透模式"
    }

    var toggled: StudioThemeMode {
        self == .dark ? .light : .dark
    }
}

// MARK: - iOS 26/27 & macOS Tahoe Liquid Glass Design System

enum ProjectAppearance {
    /// Clean flat-translucent selection tint (zero plastic bevel).
    static let sidebarSelectionFill = adaptiveAlpha(0x000000, 0.08, 0xFFFFFF, 0.12)
    /// Subtle studio cobalt accent for drop-target outlines and active indicators.
    static let selectionBlue = adaptive(0x007AFF, 0x0A84FF)
    /// Vibrant studio vermilion reserved strictly for live recording & errors.
    static let ink = adaptive(0xE04836, 0xFF5A47)
    /// Primary monochrome button fill for sheets.
    static let action = adaptive(0x161618, 0xF5F5F7)
    static let actionText = adaptive(0xFFFFFF, 0x111113)

    /// Deep obsidian backdrop behind the edge-to-edge full-bleed wall.
    static let canvasVeil = adaptiveAlpha(0xF5F5F7, 0.86, 0x08080A, 0.84)
    /// Translucent sidebar glass veil (lets desktop wallpaper breathe cleanly through `.hudWindow`!).
    static let sidebarVeil = adaptiveAlpha(0xF5F5F7, 0.36, 0x121216, 0.34)
    /// Solid fallback for sheets & dialogs.
    static let shell = adaptive(0xF6F6F7, 0x16161A)
    static let canvas = adaptive(0xF5F5F7, 0x0A0A0D)
    /// Elevated tile surfaces for typographic items (thumbnail-less bookmarks & text notes).
    static let paper = adaptive(0xFFFFFF, 0x16161B)
    static let notePaper = adaptive(0xFAF8F2, 0x1B1A17)
    static let mediaWell = adaptive(0xEAEAEE, 0x121216)

    /// Authentic Apple native macOS floating HUD / Liquid Glass tokens — crisp, high-contrast, zero milky haze.
    static let line = adaptiveAlpha(0x000000, 0.08, 0xFFFFFF, 0.10)
    static let lineHover = adaptiveAlpha(0x000000, 0.20, 0xFFFFFF, 0.24)
    static let pill = adaptiveAlpha(0x000000, 0.06, 0xFFFFFF, 0.09)
    static let pillHover = adaptiveAlpha(0x000000, 0.11, 0xFFFFFF, 0.15)
    static let glassFill = adaptiveAlpha(0xFFFFFF, 0.42, 0x121216, 0.22)
    static let glassInnerStroke = adaptiveAlpha(0xFFFFFF, 0.88, 0xFFFFFF, 0.26)
    static let glassMidStroke = adaptiveAlpha(0xFFFFFF, 0.36, 0xFFFFFF, 0.09)
    static let glassSideStroke = adaptiveAlpha(0xFFFFFF, 0.18, 0xFFFFFF, 0.05)
    static let glassBottomStroke = adaptiveAlpha(0xFFFFFF, 0.52, 0xFFFFFF, 0.14)
    static let glassOuterStroke = adaptiveAlpha(0x000000, 0.09, 0x000000, 0.44)
    static let glassShadow = adaptiveAlpha(0x000000, 0.12, 0x000000, 0.30)
    static let glassContactShadow = adaptiveAlpha(0x000000, 0.07, 0x000000, 0.22)

    static let sidebarWidth: CGFloat = 228
    static let controlRadius: CGFloat = 9
    static let tileRadius: CGFloat = 0

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        adaptiveAlpha(light, 1, dark, 1)
    }

    private static func adaptiveAlpha(_ light: Int, _ lightAlpha: CGFloat,
                                      _ dark: Int, _ darkAlpha: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255,
                           alpha: alpha)
        })
    }

    static func compactDate(_ timestamp: TimeInterval) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            let comps = calendar.dateComponents([.hour, .minute], from: date)
            if let h = comps.hour, let m = comps.minute {
                return String(format: "%02d:%02d", h, m)
            }
        }
        if calendar.isDateInYesterday(date) {
            return "昨天"
        }
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let currentYear = calendar.component(.year, from: .now)
        if let m = comps.month, let d = comps.day {
            if comps.year == currentYear { return "\(m)月\(d)日" }
            if let y = comps.year { return "\(y)/\(m)/\(d)" }
        }
        return ""
    }
}

// MARK: - Continuous Free-Range Wall Zoom (No Coarse Detents, 1..10 Columns!)

struct BoardZoom {
    static let minWidth: CGFloat = 104
    static let maxWidth: CGFloat = 1200
    static let defaultWidth: CGFloat = 212
    static let maxColumns = 10

    static func clamp(_ width: CGFloat) -> CGFloat {
        min(maxWidth, max(minWidth, width))
    }

    static func spacing(for targetWidth: CGFloat) -> CGFloat {
        let t = min(1, max(0, (targetWidth - 130) / 360))
        return (2.0 + t * 2.0).rounded(.toNearestOrAwayFromZero)
    }

    static func maxAllowedColumns(for containerWidth: CGFloat) -> Int {
        let safeW = max(1, containerWidth)
        let raw = floor((safeW + 2.0) / (minWidth + 2.0))
        return raw.isFinite ? max(1, min(maxColumns, Int(raw))) : 1
    }

    static func columnWidth(for columns: Int, containerWidth: CGFloat) -> CGFloat {
        let safeW = max(1, containerWidth)
        let maxCols = maxAllowedColumns(for: safeW)
        let c = max(1, min(maxCols, columns))
        let approxW = safeW / CGFloat(c)
        let sp = spacing(for: approxW)
        return max(1, (safeW - CGFloat(c - 1) * sp) / CGFloat(c))
    }

    /// Computes exact column count (1...maxAllowed) and column width for any continuous target width.
    static func resolvedLayout(containerWidth: CGFloat, targetWidth: CGFloat) -> (columns: Int, columnWidth: CGFloat, spacing: CGFloat) {
        let safeW = max(1, containerWidth)
        let clamped = clamp(targetWidth)
        let sp = spacing(for: clamped)
        let maxCols = maxAllowedColumns(for: safeW)
        let rawCols = (safeW + sp) / max(1, clamped + sp)
        let columns = rawCols.isFinite ? max(1, min(maxCols, Int(rawCols.rounded()))) : 1
        let colWidth = max(1, (safeW - CGFloat(columns - 1) * sp) / CGFloat(columns))
        return (columns, colWidth, sp)
    }

    /// Smooth Apple-style asymptotic rubber-band resistance ONLY past the true min/max bounds (zero mid-range detents).
    static func rubberBand(_ scale: CGFloat, min minScale: CGFloat, max maxScale: CGFloat) -> CGFloat {
        if scale < minScale {
            let over = minScale - scale
            let damped = over / (1 + over * 4.5)
            return Swift.max(minScale * 0.86, minScale - damped * 0.28)
        }
        if scale > maxScale {
            let over = scale - maxScale
            let damped = over / (1 + over * 3.0)
            return Swift.min(maxScale * 1.16, maxScale + damped * 0.28)
        }
        return scale
    }
}

// MARK: - Unified SF Symbol Grammar

enum VaultIcons {
    static func folderIcon(for group: ProjectGroup, selected: Bool) -> String {
        switch group.collection.allowedType {
        case .any: selected ? "folder.fill" : "folder"
        case .image: "photo"
        case .video: "play.rectangle"
        case .link: "link"
        case .text: "doc.text"
        }
    }

    static func typeIcon(for type: ItemType?) -> String {
        switch type {
        case nil: "square.grid.2x2"
        case .image: "photo"
        case .video: "play.rectangle"
        case .link: "link"
        case .text: "doc.text"
        }
    }

    static func typeLabel(for type: ItemType?) -> String {
        switch type {
        case nil: "全部"
        case .image: "图片"
        case .video: "视频"
        case .link: "链接"
        case .text: "文档与笔记"
        }
    }

    static func displayTag(_ raw: String) -> String {
        switch raw.lowercased() {
        case "app界面": "App界面"
        case "x帖子": "X帖子"
        case "ai工具": "AI工具"
        case "ai": "AI"
        case "ui": "UI"
        case "pdf文档": "PDF文档"
        case "插画ip": "插画IP"
        default: raw
        }
    }

    static func documentStyle(for ext: String) -> (badge: String, icon: String, color: Color) {
        switch ext.lowercased() {
        case "csv", "tsv":
            return (ext.uppercased(), "tablecells", Color(hex: "#28A745") ?? .green)
        case "xls", "xlsx", "numbers":
            return (ext.uppercased(), "tablecells.fill", Color(hex: "#1E8E3E") ?? .green)
        case "ppt", "pptx":
            return (ext.uppercased(), "play.rectangle.on.rectangle", Color(hex: "#E85D3F") ?? .orange)
        case "key":
            return ("KEY", "play.rectangle.on.rectangle", Color(hex: "#0A84FF") ?? .blue)
        case "pdf":
            return ("PDF", "doc.richtext", Color(hex: "#E53935") ?? .red)
        case "doc", "docx", "pages":
            return (ext.uppercased(), "doc.text.fill", Color(hex: "#2563EB") ?? .blue)
        case "md", "markdown":
            return ("MD", "doc.plaintext", Color(hex: "#6366F1") ?? .indigo)
        case "json", "yaml", "yml", "xml":
            return (ext.uppercased(), "curlybraces", Color(hex: "#D97706") ?? .orange)
        case "svg", "psd", "ai", "sketch", "fig":
            return (ext.uppercased(), "paintbrush.pointed", Color(hex: "#9333EA") ?? .purple)
        case "mp3", "m4a", "wav":
            return (ext.uppercased(), "waveform", Color(hex: "#EC4899") ?? .pink)
        case "zip":
            return ("ZIP", "doc.zipper", Color(hex: "#6B7280") ?? .gray)
        default:
            return (ext.isEmpty ? "FILE" : ext.uppercased(), "doc.fill", Color.secondary)
        }
    }
}

extension Item {
    var isDocumentFile: Bool {
        type == .text && filePath != nil
    }

    var fileExtension: String {
        fileURL?.pathExtension.lowercased() ?? ""
    }

    var isAudioFile: Bool {
        type == .text && filePath != nil && ["m4a", "mp3", "wav"].contains(fileExtension)
    }

    var isVoiceMemo: Bool {
        isAudioFile && (summary?.hasPrefix("语音") == true || !(contentText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
    }
}

// MARK: - Bespoke Vector Brand Badges (Official X Logo & Xiaohongshu RedNote Badge)

/// Exact official X logo vector silhouette (24×24 normalized, rendered with even-odd fill).
struct XLogoShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        var path = Path()
        // Outer X silhouette
        path.move(to: pt(18.244, 2.25))
        path.addLine(to: pt(21.552, 2.25))
        path.addLine(to: pt(14.325, 10.51))
        path.addLine(to: pt(22.827, 21.75))
        path.addLine(to: pt(16.170, 21.75))
        path.addLine(to: pt(10.956, 14.933))
        path.addLine(to: pt(4.990, 21.75))
        path.addLine(to: pt(1.680, 21.75))
        path.addLine(to: pt(9.410, 12.915))
        path.addLine(to: pt(1.254, 2.25))
        path.addLine(to: pt(8.080, 2.25))
        path.addLine(to: pt(12.793, 8.481))
        path.closeSubpath()

        // Inner hollow diagonal cutout
        path.move(to: pt(17.083, 19.77))
        path.addLine(to: pt(18.916, 19.77))
        path.addLine(to: pt(7.084, 4.126))
        path.addLine(to: pt(5.117, 4.126))
        path.closeSubpath()
        return path
    }
}

enum PlatformBrandKind {
    case x
    case xiaohongshu
    case web
}

struct PlatformLogoBadge: View {
    let kind: PlatformBrandKind
    var size: CGFloat = 22

    var body: some View {
        let corner = max(5, size * 0.27)
        switch kind {
        case .x:
            ZStack {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color(red: 0.06, green: 0.06, blue: 0.08).opacity(0.86))
                XLogoShape()
                    .fill(Color.white, style: FillStyle(eoFill: true))
                    .frame(width: size * 0.54, height: size * 0.54)
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(.white.opacity(0.20), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.24), radius: 3, y: 1)

        case .xiaohongshu:
            Text("小红书")
                .font(.system(size: max(7.5, size * 0.35), weight: .heavy, design: .rounded))
                .tracking(-0.3)
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6)
                .frame(height: size)
                .background(
                    Color(hex: "#FF2442") ?? .red,
                    in: RoundedRectangle(cornerRadius: corner, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.22), radius: 3, y: 1)

        case .web:
            ZStack {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color.black.opacity(0.56))
                Image(systemName: "link")
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Translucent Window Backdrop & Liquid Glass Surface

struct ProjectBackdrop: View {
    var body: some View {
        // Keep behind-window vibrancy strictly on the sidebar so WindowServer never blurs hidden desktop pixels under opaque wall tiles.
        ProjectAppearance.canvas
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

private struct LiquidGlassModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if solid {
            content
                .background(ProjectAppearance.paper, in: shape)
                .overlay(shape.strokeBorder(ProjectAppearance.line, lineWidth: 0.5).allowsHitTesting(false))
        } else if #available(macOS 26, *) {
            content
                .glassEffect(.regular, in: shape)
        } else {
            // Authentic Apple macOS native floating HUD vibrancy:
            // Genuine AppKit NSVisualEffectView (.hudWindow dark / .popover light) + razor-sharp 0.5pt hairline edge.
            // Zero fuzzy text shadows, zero milky white haze, zero blurry neon inner rings.
            let specularHairline = LinearGradient(
                stops: [
                    .init(color: ProjectAppearance.glassInnerStroke, location: 0.0),
                    .init(color: ProjectAppearance.glassMidStroke, location: 0.25),
                    .init(color: ProjectAppearance.glassSideStroke, location: 0.58),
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
                            blendingMode: .withinWindow
                        )
                        ProjectAppearance.glassFill
                    }
                    .clipShape(shape)
                }
                .overlay(
                    shape
                        .strokeBorder(specularHairline, lineWidth: 0.6)
                        .allowsHitTesting(false)
                )
                .overlay(
                    shape
                        .stroke(ProjectAppearance.glassOuterStroke, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
                .shadow(color: ProjectAppearance.glassShadow, radius: 12, y: 4)
        }
    }
}

extension View {
    func projectGlass(radius: CGFloat = 15) -> some View {
        modifier(LiquidGlassModifier(radius: radius))
    }
}

// MARK: - Button Styles

struct ProjectActionStyle: ButtonStyle {
    var prominent = false
    var accent = false
    var compact = false
    var ghost = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12.5 : 13, weight: prominent || accent ? .semibold : .medium))
            .padding(.horizontal, prominent || accent ? (compact ? 12 : 14) : (compact ? 9 : 12))
            .frame(height: compact ? 30 : 34)
            .foregroundStyle(foreground)
            .background {
                RoundedRectangle(cornerRadius: ProjectAppearance.controlRadius, style: .continuous)
                    .fill(background)
                    .overlay {
                        if !prominent && !accent && !ghost {
                            RoundedRectangle(cornerRadius: ProjectAppearance.controlRadius, style: .continuous)
                                .strokeBorder(hovering ? ProjectAppearance.lineHover : ProjectAppearance.line)
                        }
                    }
            }
            .contentShape(.rect(cornerRadius: ProjectAppearance.controlRadius))
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.40)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        if accent { return .white }
        if prominent { return ProjectAppearance.actionText }
        if ghost { return hovering ? .primary : .secondary }
        return .primary
    }

    private var background: Color {
        if accent { return ProjectAppearance.ink }
        if prominent { return ProjectAppearance.action }
        if ghost { return hovering ? ProjectAppearance.pill : .clear }
        return hovering ? ProjectAppearance.pillHover : ProjectAppearance.pill
    }
}

struct FloatingBarIconButton: View {
    let symbol: String
    let help: String
    var active = false
    var tint: Color? = nil
    var disabled = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                .foregroundStyle(foreground)
                .frame(width: 24, height: 24)
                .background(
                    active
                        ? ProjectAppearance.pillHover
                        : (hovering && !disabled ? ProjectAppearance.pill : .clear),
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
        .help(help)
        .onHover { hovering = $0 }
    }

    private var foreground: Color {
        if disabled { return Color.primary.opacity(0.28) }
        if active { return tint ?? Color.primary }
        return hovering ? Color.primary : Color.primary.opacity(0.84)
    }
}

// MARK: - Zero-Invalidation Scroll Gate (Prevents Hover Animation Storms During 120Hz Scroll!)

@MainActor
final class BoardScrollGate {
    static let shared = BoardScrollGate()

    private(set) var isScrolling = false
    private var liveScrolling = false
    private var settleWorkItem: DispatchWorkItem?

    private init() {}

    func beginLiveScroll() {
        liveScrolling = true
        isScrolling = true
        settleWorkItem?.cancel()
        settleWorkItem = nil
        HoverVideoCoordinator.shared.stopAll()
    }

    func noteScrollActivity() {
        isScrolling = true
        scheduleSettle()
    }

    func endLiveScroll() {
        liveScrolling = false
        scheduleSettle()
    }

    private func scheduleSettle() {
        settleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.liveScrolling else { return }
                self.isScrolling = false
            }
        }
        settleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13, execute: item)
    }
}

// MARK: - Local Disk Video Preview Cache (Instant < 16ms Hover Playback for X / Remote Videos!)

@MainActor
final class VideoPreviewCache {
    static let shared = VideoPreviewCache()

    private let cacheDir: URL
    private var readyKeys: Set<String> = []
    private var inFlight: Set<String> = []
    private var prewarmTask: Task<Void, Never>?
    private nonisolated static let maxFileBytes: Int64 = 14 * 1024 * 1024
    private nonisolated static let maxTotalCacheBytes: Int64 = 180 * 1024 * 1024

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appending(path: "local.pit.projects/video-cache", directoryHint: .isDirectory)
        self.cacheDir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension.lowercased() == "mp4" {
                readyKeys.insert(f.deletingPathExtension().lastPathComponent)
            }
        }
    }

    /// Returns an instant local file URL if already cached; otherwise starts background caching and returns the remote URL immediately.
    func fastURL(for url: URL) -> URL {
        if url.isFileURL { return url }
        let key = Self.cacheKey(for: url)
        let local = cacheDir.appending(path: "\(key).mp4")
        if readyKeys.contains(key) {
            // Touch access date asynchronously for LRU retention
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: local.path)
            return local
        }
        cacheInBackground(url: url, key: key, dest: local)
        return url
    }

    func isLocallyReady(for url: URL) -> Bool {
        if url.isFileURL { return true }
        return readyKeys.contains(Self.cacheKey(for: url))
    }

    /// Quietly pre-downloads recent short X/link MP4 previews one-by-one at .utility priority so hover starts with ZERO pause.
    func prewarm(urls: [URL], maxCount: Int = 18) {
        let remoteURLs = Array(urls.filter { !$0.isFileURL }.prefix(maxCount))
        let missing: [(URL, String, URL)] = remoteURLs.compactMap { url in
            let key = Self.cacheKey(for: url)
            guard !readyKeys.contains(key), !inFlight.contains(key) else { return nil }
            return (url, key, cacheDir.appending(path: "\(key).mp4"))
        }
        guard !missing.isEmpty else { return }

        prewarmTask?.cancel()
        let dir = cacheDir
        prewarmTask = Task.detached(priority: .utility) {
            for (url, key, dest) in missing {
                if Task.isCancelled { break }
                let skip = await MainActor.run {
                    let c = VideoPreviewCache.shared
                    if c.readyKeys.contains(key) || c.inFlight.contains(key) { return true }
                    c.inFlight.insert(key)
                    return false
                }
                if skip { continue }

                let ok = await Self.downloadMP4(from: url, to: dest)
                await MainActor.run {
                    let c = VideoPreviewCache.shared
                    c.inFlight.remove(key)
                    if ok { c.readyKeys.insert(key) }
                }
            }
            Self.pruneIfNeeded(in: dir)
        }
    }

    private func cacheInBackground(url: URL, key: String, dest: URL) {
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)
        let dir = cacheDir
        Task.detached(priority: .utility) {
            let ok = await Self.downloadMP4(from: url, to: dest)
            await MainActor.run {
                let c = VideoPreviewCache.shared
                c.inFlight.remove(key)
                if ok { c.readyKeys.insert(key) }
            }
            if ok { Self.pruneIfNeeded(in: dir) }
        }
    }

    private nonisolated static func downloadMP4(from url: URL, to dest: URL) async -> Bool {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (tmpURL, response) = try await URLSession.shared.download(for: req)
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return false
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: tmpURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 4096, size <= maxFileBytes else { return false }
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: tmpURL, to: dest)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func pruneIfNeeded(in dir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for u in urls {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            let dt = vals?.contentModificationDate ?? .distantPast
            entries.append((u, sz, dt))
            total += sz
        }
        guard total > maxTotalCacheBytes else { return }
        entries.sort { $0.date < $1.date }
        for e in entries {
            try? fm.removeItem(at: e.url)
            total -= e.size
            if total <= maxTotalCacheBytes * 3 / 4 { break }
        }
    }

    private nonisolated static func cacheKey(for url: URL) -> String {
        // Stable 64-bit FNV-1a hash
        var hash: UInt64 = 14695981039346656037
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

// MARK: - Lightweight Hover-to-Auto-Play Inline Video Coordinator, Telemetry & Cinema Surface

@MainActor
@Observable
final class HoverVideoTelemetry {
    static let shared = HoverVideoTelemetry()

    var progress: Double = 0
    var remainingLabel: String? = nil
    var hasStartedPlayback: Bool = false

    private init() {}

    func reset() {
        progress = 0
        remainingLabel = nil
        hasStartedPlayback = false
    }
}

@MainActor
@Observable
final class HoverVideoCoordinator {
    static let shared = HoverVideoCoordinator()

    private(set) var activeItemID: String?
    var isMuted: Bool = true

    private init() {}

    func activate(itemID: String) {
        if activeItemID != itemID {
            HoverVideoTelemetry.shared.reset()
        }
        activeItemID = itemID
    }

    func deactivate(itemID: String) {
        if activeItemID == itemID {
            activeItemID = nil
            HoverVideoTelemetry.shared.reset()
        }
    }

    func stopAll() {
        if activeItemID != nil {
            activeItemID = nil
            HoverVideoTelemetry.shared.reset()
        }
    }
}

private final class HoverInlineVideoNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var player: AVPlayer?
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    private nonisolated(unsafe) var timeObserver: Any?
    private var currentURL: URL?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Use AVPlayerLayer directly as the view's backing layer (transparent until frame 1 -> zero black flash, never culled!)
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = NSColor.clear.cgColor
        playerLayer.opacity = 1
        layer = playerLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(url: URL, isMuted: Bool) {
        if currentURL == url, let player {
            player.isMuted = isMuted
            if player.rate == 0 {
                player.play()
            }
            return
        }

        tearDown()
        currentURL = url

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1.5

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = isMuted
        avPlayer.actionAtItemEnd = .none
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        avPlayer.preventsDisplaySleepDuringVideoPlayback = false

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak avPlayer] _ in
            MainActor.assumeIsolated {
                avPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                avPlayer?.play()
            }
        }

        // Smooth 20Hz progress & live remaining countdown (isolated to HoverVideoTelemetry -> zero impact on other cards!)
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak avPlayer] time in
            MainActor.assumeIsolated {
                guard let avPlayer, let currentItem = avPlayer.currentItem else { return }
                let dur = CMTimeGetSeconds(currentItem.duration)
                let cur = CMTimeGetSeconds(time)
                guard cur.isFinite else { return }
                let telemetry = HoverVideoTelemetry.shared
                if cur > 0.02 || avPlayer.timeControlStatus == .playing {
                    if !telemetry.hasStartedPlayback {
                        telemetry.hasStartedPlayback = true
                    }
                }
                if dur.isFinite && dur > 0.1 {
                    telemetry.progress = min(1, max(0, cur / dur))
                    let rem = max(0, Int(ceil(dur - cur)))
                    let m = rem / 60
                    let s = rem % 60
                    telemetry.remainingLabel = String(format: "%d:%02d", m, s)
                }
            }
        }

        playerLayer.player = avPlayer
        player = avPlayer
        avPlayer.play()
    }

    func tearDown() {
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playerLayer.player = nil
        currentURL = nil
    }

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        player?.pause()
    }
}

/// Unobstructed cinema playback bar + corner micro-pills (zero black curtain covering the video!).
private struct HoverVideoCinemaOverlay<Actions: View>: View {
    let title: String?
    let subtitle: String
    @ViewBuilder let actions: () -> Actions

    @State private var shimmerPhase: CGFloat = -0.35

    var body: some View {
        let telemetry = HoverVideoTelemetry.shared

        GeometryReader { container in
            let showTitlePill = container.size.width >= 165
            VStack(spacing: 0) {
                Spacer(minLength: 0)

                // Corner-tucked micro pills: center of the video (e.g. phone UI bottom bar) stays 100% unobstructed!
                HStack(alignment: .center, spacing: 6) {
                    if showTitlePill, let caption = title ?? (subtitle.isEmpty ? nil : subtitle) {
                        Text(caption)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 9)
                            .frame(height: 25)
                            .frame(minWidth: 36, maxWidth: 168, alignment: .leading)
                            .background(.black.opacity(0.54), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                            .layoutPriority(-1)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 2) {
                        actions()
                    }
                    .fixedSize()
                    .padding(.horizontal, 3)
                    .frame(height: 25)
                    .background(.black.opacity(0.54), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 7)

                // Razor-slim 2.5pt edge-to-edge live playback progress bar (shimmers subtly while buffering frame 1)
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.black.opacity(0.28))

                    if telemetry.hasStartedPlayback {
                        Rectangle()
                            .fill(Color.white.opacity(0.92))
                            .frame(width: max(3, container.size.width * telemetry.progress))
                    } else {
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.75), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(36, container.size.width * 0.34))
                        .offset(x: shimmerPhase * container.size.width)
                        .onAppear {
                            shimmerPhase = -0.35
                            withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                                shimmerPhase = 1.05
                            }
                        }
                    }
                }
                .frame(height: 2.5)
                .allowsHitTesting(false)
            }
        }
    }
}

/// Top-right live playing pill (pulsing dot + countdown timer) that replaces static 🎥 icon while hovered video plays.
private struct HoverVideoLiveBadge: View {
    let fallbackDuration: String?
    let isRecording: Bool
    let trailingBadge: AnyView?

    var body: some View {
        let telemetry = HoverVideoTelemetry.shared
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                Circle()
                    .fill(telemetry.hasStartedPlayback ? Color.green : Color.white.opacity(0.75))
                    .frame(width: 5.5, height: 5.5)
                if let label = telemetry.remainingLabel ?? fallbackDuration {
                    Text(label)
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                } else {
                    Text(telemetry.hasStartedPlayback ? "播放中" : "缓冲")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .foregroundStyle(.white.opacity(0.96))
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            )
            .fixedSize()

            if let trailingBadge {
                trailingBadge
            }
        }
        .fixedSize()
    }
}

private struct HoverInlineVideoView: NSViewRepresentable {
    let url: URL
    let isMuted: Bool

    func makeNSView(context: Context) -> HoverInlineVideoNSView {
        let view = HoverInlineVideoNSView()
        view.configure(url: url, isMuted: isMuted)
        return view
    }

    func updateNSView(_ nsView: HoverInlineVideoNSView, context: Context) {
        nsView.configure(url: url, isMuted: isMuted)
    }

    static func dismantleNSView(_ nsView: HoverInlineVideoNSView, coordinator: ()) {
        nsView.tearDown()
    }
}

// MARK: - High-Performance Async Downsampled Media & Header-Only Metadata Cache

@MainActor
@Observable
final class MediaRatioNotifier {
    var revision: Int = 0
}

@MainActor
final class ProjectMediaCache {
    static let shared = ProjectMediaCache()

    let ratioNotifier = MediaRatioNotifier()

    private let images = NSCache<NSString, NSImage>()
    private var ratios: [String: CGFloat] = [:]
    private var durations: [String: String] = [:]
    private var csvPreviews: [String: [[String]]] = [:]
    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private var ratioInFlight: Set<String> = []
    private var prewarmTask: Task<Void, Never>?

    private init() {
        images.countLimit = 450
        images.totalCostLimit = 180 * 1024 * 1024 // ~180MB GPU-ready thumbnail budget
    }

    /// O(1) main-thread memory-only hit check (ZERO synchronous disk I/O).
    func cachedImage(for path: String) -> NSImage? {
        images.object(forKey: path as NSString)
    }

    /// O(1) main-thread memory-only aspect ratio check (ZERO synchronous disk I/O).
    func cachedAspectRatio(for path: String) -> CGFloat? {
        ratios[path]
    }

    /// Evicts deleted item caches so long-running sessions never retain stale paths.
    func evict(paths: [String], itemIDs: [String] = []) {
        for path in paths {
            images.removeObject(forKey: path as NSString)
            ratios.removeValue(forKey: path)
            durations.removeValue(forKey: path)
            inFlight[path]?.cancel()
            inFlight.removeValue(forKey: path)
        }
        if !itemIDs.isEmpty {
            for id in itemIDs {
                csvPreviews = csvPreviews.filter { !$0.key.hasPrefix(id) }
            }
        }
    }

    /// Cached 6-row CSV mini-table preview so hovering/selecting never re-parses delimited text.
    func csvPreviewRows(itemID: String, updatedAt: TimeInterval, raw: String, delimiter: Character) -> [[String]] {
        let key = "\(itemID)|\(Int64(updatedAt))"
        if let cached = csvPreviews[key] { return cached }
        let rows = MediaProcessing.parseDelimitedTable(raw, delimiter: delimiter, maxRows: 6)
        if csvPreviews.count > 400 { csvPreviews.removeAll(keepingCapacity: true) }
        csvPreviews[key] = rows
        return rows
    }

    /// Batch-prefetches image header aspect ratios off the main thread and triggers at most ONE layout revision bump.
    func prefetchAspectRatios(for paths: [String]) {
        let missing = paths.filter { ratios[$0] == nil && !ratioInFlight.contains($0) }
        guard !missing.isEmpty else { return }
        for path in missing { ratioInFlight.insert(path) }

        Task.detached(priority: .userInitiated) {
            var resolved: [(String, CGFloat)] = []
            resolved.reserveCapacity(missing.count)
            for path in missing {
                if let ratio = Self.readAspectRatioFromDisk(at: path) {
                    resolved.append((path, ratio))
                }
            }
            await MainActor.run {
                let cache = ProjectMediaCache.shared
                for path in missing { cache.ratioInFlight.remove(path) }
                guard !resolved.isEmpty else { return }
                var changed = false
                for (path, ratio) in resolved {
                    if cache.ratios[path] != ratio {
                        cache.ratios[path] = ratio
                        changed = true
                    }
                }
                if changed {
                    cache.ratioNotifier.revision &+= 1
                }
            }
        }
    }

    /// Quietly decodes missing thumbnails off-main-thread so upward/downward scrolling never hits cold PNG/JPEG disk decode.
    func prewarmThumbnails(for paths: [String], limit: Int = 120, maxPixelSize: CGFloat = 680) {
        let missing = Array(paths.prefix(limit)).filter { images.object(forKey: $0 as NSString) == nil }
        guard !missing.isEmpty else { return }
        prewarmTask?.cancel()
        prewarmTask = Task.detached(priority: .utility) {
            for path in missing {
                if Task.isCancelled { break }
                let alreadyCached = await MainActor.run {
                    ProjectMediaCache.shared.cachedImage(for: path) != nil
                }
                if alreadyCached { continue }
                guard let cg = Self.decodeDownsampledCGImage(at: path, maxPixelSize: maxPixelSize),
                      cg.height > 0 else { continue }
                let cost = cg.bytesPerRow * cg.height
                let ratio = CGFloat(cg.width) / CGFloat(cg.height)
                await MainActor.run {
                    let cache = ProjectMediaCache.shared
                    if cache.images.object(forKey: path as NSString) == nil {
                        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        cache.images.setObject(img, forKey: path as NSString, cost: cost)
                    }
                    if cache.ratios[path] == nil {
                        cache.ratios[path] = ratio
                    }
                }
            }
        }
    }

    /// Backwards-compatible accessor; prefers cached downsampled image without redundant decoding.
    func image(for path: String) -> NSImage? {
        if let cached = images.object(forKey: path as NSString) { return cached }
        guard let cg = Self.decodeDownsampledCGImage(at: path, maxPixelSize: 680) else { return nil }
        let loaded = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let cost = cg.bytesPerRow * cg.height
        images.setObject(loaded, forKey: path as NSString, cost: cost)
        if cg.height > 0 {
            ratios[path] = CGFloat(cg.width) / CGFloat(cg.height)
        }
        return loaded
    }

    /// Async background downsampled thumbnail decoding (deduplicated per path).
    func loadThumbnail(for path: String, maxPixelSize: CGFloat = 680) async -> NSImage? {
        if let cached = images.object(forKey: path as NSString) { return cached }
        if let existing = inFlight[path] { return await existing.value }

        let task = Task<NSImage?, Never> {
            let decoded: (cg: CGImage, ratio: CGFloat, cost: Int)? = await Task.detached(priority: .userInitiated) {
                guard let cg = Self.decodeDownsampledCGImage(at: path, maxPixelSize: maxPixelSize),
                      cg.height > 0 else { return nil }
                return (cg, CGFloat(cg.width) / CGFloat(cg.height), cg.bytesPerRow * cg.height)
            }.value

            guard let decoded else { return nil }
            let image = NSImage(cgImage: decoded.cg, size: NSSize(width: decoded.cg.width, height: decoded.cg.height))
            images.setObject(image, forKey: path as NSString, cost: decoded.cost)
            if ratios[path] == nil {
                ratios[path] = decoded.ratio
                ratioNotifier.revision &+= 1
            } else {
                ratios[path] = decoded.ratio
            }
            return image
        }

        inFlight[path] = task
        let result = await task.value
        inFlight[path] = nil
        return result
    }

    /// Non-blocking aspect ratio lookup: returns cached value immediately, or schedules async header read without blocking main thread.
    func aspectRatio(for path: String) -> CGFloat? {
        if let cached = ratios[path] { return cached }
        prefetchAspectRatios(for: [path])
        return nil
    }

    nonisolated private static func readAspectRatioFromDisk(at path: String) -> CGFloat? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let isRotated = orientation >= 5 && orientation <= 8
        return isRotated ? (h / w) : (w / h)
    }

    nonisolated private static func decodeDownsampledCGImage(at path: String, maxPixelSize: CGFloat) -> CGImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url, sourceOpts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    }

    func cachedDuration(for path: String) -> String? {
        durations[path]
    }

    func duration(for url: URL) async -> String? {
        let key = url.path
        if let cached = durations[key] { return cached }
        let asset = AVURLAsset(url: url)
        guard let cmDuration = try? await asset.load(.duration) else { return nil }
        let seconds = cmDuration.seconds
        guard seconds.isFinite && seconds > 0 else { return nil }
        let total = Int(seconds.rounded())
        let formatted: String
        if total >= 3600 {
            formatted = String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        } else {
            formatted = String(format: "%d:%02d", total / 60, total % 60)
        }
        durations[key] = formatted
        return formatted
    }
}

// MARK: - Viewport-Virtualized Masonry Geometry Engine (O(N) Math, O(Visible) Mounted Views!)

struct MasonryFrameKey: LayoutValueKey {
    static let defaultValue: CGRect = .zero
}

struct MasonryFixedHeightKey: LayoutValueKey {
    static let defaultValue: Bool = true
}

struct MasonryItemIDKey: LayoutValueKey {
    static let defaultValue: String? = nil
}

/// Plain non-observable geometry table updated for ALL items — enables 120fps marquee selection & corridor lens even over offscreen items!
final class MasonryFrameRegistry: @unchecked Sendable {
    var frames: [String: CGRect] = [:]
    var snapshot: VirtualMasonrySnapshot?
}

/// Pre-computed frame geometry for the entire library; only the visible viewport slice is instantiated by SwiftUI.
struct VirtualMasonrySnapshot {
    let containerWidth: CGFloat
    let columnWidth: CGFloat
    let spacing: CGFloat
    let columns: Int
    let totalHeight: CGFloat
    let frames: [CGRect]
    let frameByID: [String: CGRect]
    let columnItemIDs: [[String]]
    let columnByID: [String: Int]
}

@MainActor
enum VirtualMasonryEngine {
    static func isDeterministicMediaTile(_ item: Item) -> Bool {
        switch item.type {
        case .image, .video:
            return true
        case .link, .text:
            return item.thumbPath != nil
        }
    }

    static func deterministicRatio(for item: Item) -> CGFloat {
        let natural = item.thumbPath.flatMap { ProjectMediaCache.shared.cachedAspectRatio(for: $0) }
        switch item.type {
        case .image:
            guard let natural else { return 1.25 }
            return min(2.2, max(0.48, natural))
        case .video:
            guard let natural else { return 16 / 9 }
            return min(2.1, max(0.56, natural))
        case .link:
            guard let natural else { return 1.55 }
            return min(2.05, max(0.62, natural))
        case .text:
            guard let natural else { return 4 / 3 }
            return min(1.9, max(0.62, natural))
        }
    }

    static func estimatedTypographicHeight(for item: Item) -> CGFloat {
        if item.type == .text && item.isDocumentFile {
            let ext = item.fileExtension
            if ext == "csv" || ext == "tsv" { return 210 }
            return 152
        }
        if item.type == .link {
            let textLen = (item.title?.count ?? 0) + (item.summary?.count ?? 0)
            return textLen > 80 ? 176 : 138
        }
        let rawLen = (item.contentText ?? item.title ?? "").count
        if rawLen > 120 { return 195 }
        if rawLen > 45 { return 152 }
        return 118
    }

    static func compute(
        items: [Item],
        containerWidth: CGFloat,
        minColumnWidth: CGFloat,
        spacing: CGFloat,
        maxColumns: Int = BoardZoom.maxColumns,
        measuredHeights: [String: (width: CGFloat, height: CGFloat)]
    ) -> VirtualMasonrySnapshot {
        guard !items.isEmpty, containerWidth.isFinite, containerWidth > 1 else {
            return VirtualMasonrySnapshot(containerWidth: max(0, containerWidth), columnWidth: 0,
                                          spacing: 2, columns: 1, totalHeight: 0, frames: [],
                                          frameByID: [:], columnItemIDs: [], columnByID: [:])
        }

        let resolved = BoardZoom.resolvedLayout(containerWidth: containerWidth, targetWidth: minColumnWidth)
        let columns = min(maxColumns, resolved.columns)
        let effectiveSpacing = resolved.spacing
        let columnWidth = max(1, (containerWidth - CGFloat(columns - 1) * effectiveSpacing) / CGFloat(columns))

        var columnHeights = Array(repeating: CGFloat(0), count: columns)
        var columnItemIDs = Array(repeating: [String](), count: columns)
        var frames: [CGRect] = []
        frames.reserveCapacity(items.count)
        var frameByID: [String: CGRect] = Dictionary(minimumCapacity: items.count)
        var columnByID: [String: Int] = Dictionary(minimumCapacity: items.count)

        for item in items {
            var targetColumn = 0
            var minH = columnHeights[0]
            if columns > 1 {
                for col in 1..<columns where columnHeights[col] < minH {
                    minH = columnHeights[col]
                    targetColumn = col
                }
            }

            let height: CGFloat
            if isDeterministicMediaTile(item) {
                height = (columnWidth / deterministicRatio(for: item)).rounded(.toNearestOrAwayFromZero)
            } else if let measured = measuredHeights[item.id], abs(measured.width - columnWidth) < 2.0 {
                height = measured.height
            } else {
                height = estimatedTypographicHeight(for: item)
            }

            let x = CGFloat(targetColumn) * (columnWidth + effectiveSpacing)
            let y = columnHeights[targetColumn]
            let frame = CGRect(x: x, y: y, width: columnWidth, height: max(40, height))
            frames.append(frame)
            frameByID[item.id] = frame
            columnByID[item.id] = targetColumn
            columnItemIDs[targetColumn].append(item.id)
            columnHeights[targetColumn] = y + frame.height + effectiveSpacing
        }

        let totalHeight = max(0, (columnHeights.max() ?? 0) - effectiveSpacing)
        return VirtualMasonrySnapshot(
            containerWidth: containerWidth,
            columnWidth: columnWidth,
            spacing: effectiveSpacing,
            columns: columns,
            totalHeight: totalHeight,
            frames: frames,
            frameByID: frameByID,
            columnItemIDs: columnItemIDs,
            columnByID: columnByID
        )
    }
}

/// Ultra-fast O(Visible) placement layout: places ONLY the viewport-mounted tiles at their exact precomputed frames!
struct PositionedMasonryLayout: Layout {
    let totalWidth: CGFloat
    let totalHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: max(0, totalWidth), height: max(0, totalHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let frame = subview[MasonryFrameKey.self]
            let fixedHeight = subview[MasonryFixedHeightKey.self]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: fixedHeight ? frame.height : nil)
            )
        }
    }
}

// MARK: - Pure Full-Bleed Immersive Wall Tiles (Pezi Visual Purity + Equatable Diffing!)

struct ProjectResourceCard: View, Equatable {
    let item: Item
    var folderLabel: String? = nil
    var linkMedia: LinkMediaSummary? = nil
    var tags: [String] = []
    var isSelected: Bool = false
    var selectionModeActive: Bool = false
    var onToggleSelect: (() -> Void)? = nil
    var onPreview: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onQuickLook: (() -> Void)? = nil
    var onOpenExternal: (() -> Void)? = nil
    var resolveHoverVideoURL: (() -> URL?)? = nil

    nonisolated static func == (lhs: ProjectResourceCard, rhs: ProjectResourceCard) -> Bool {
        lhs.item == rhs.item
            && lhs.folderLabel == rhs.folderLabel
            && lhs.linkMedia == rhs.linkMedia
            && lhs.tags == rhs.tags
            && lhs.isSelected == rhs.isSelected
            && lhs.selectionModeActive == rhs.selectionModeActive
    }

    @State private var hovering = false
    @State private var loadedThumb: NSImage?
    @State private var videoDuration: String?
    @State private var hoverVideoURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isHoverActive: Bool { hovering }

    private var isPlayingHoverVideo: Bool {
        hoverVideoURL != nil && HoverVideoCoordinator.shared.activeItemID == item.id && isHoverActive && !selectionModeActive
    }

    private var cachedThumb: NSImage? {
        loadedThumb ?? item.thumbPath.flatMap { ProjectMediaCache.shared.cachedImage(for: $0) }
    }

    private var resolvedVideoDuration: String? {
        videoDuration ?? item.fileURL.flatMap { ProjectMediaCache.shared.cachedDuration(for: $0.path) }
    }

    private var linkURL: URL? {
        guard item.type == .link else { return nil }
        return item.contentText.flatMap { URL(string: $0) }
    }

    private var linkHost: String? {
        guard let host = linkURL?.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var isXPost: Bool {
        linkURL.flatMap(XPostReader.postID(for:)) != nil
    }

    private var isXHSPost: Bool {
        linkURL.map(XHSReader.isXHSHost(_:)) ?? false
    }

    private var isRecording: Bool {
        item.type == .video && (item.title?.hasPrefix("录屏") == true)
    }

    var body: some View {
        Group {
            switch item.type {
            case .image:
                imageTile
            case .video:
                videoTile
            case .link:
                linkTile
            case .text:
                if item.isVoiceMemo {
                    voiceMemoTile
                } else if item.isDocumentFile {
                    documentTile
                } else {
                    textTile
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .overlay {
            if isSelected {
                ProjectAppearance.selectionBlue
                    .opacity(0.11)
                    .allowsHitTesting(false)
            } else {
                Color.white
                    .opacity(isHoverActive ? 0.04 : 0)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if isSelected {
                Rectangle()
                    .strokeBorder(ProjectAppearance.selectionBlue, lineWidth: 2.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) { selectionOrb }
        .overlay(alignment: .topTrailing) { statusBadge }
        .onHover { over in
            if over {
                guard !BoardScrollGate.shared.isScrolling else { return }
                hovering = true
            } else {
                if hovering { hovering = false }
                hoverVideoURL = nil
                HoverVideoCoordinator.shared.deactivate(itemID: item.id)
            }
        }
        .onDisappear {
            hoverVideoURL = nil
            HoverVideoCoordinator.shared.deactivate(itemID: item.id)
        }
        .task(id: isHoverActive) {
            guard isHoverActive, !selectionModeActive, let resolve = resolveHoverVideoURL else {
                hoverVideoURL = nil
                HoverVideoCoordinator.shared.deactivate(itemID: item.id)
                return
            }
            // Ultra-snappy 35ms debounce (scroll sweeps are already gated by BoardScrollGate)
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, isHoverActive, !selectionModeActive, !BoardScrollGate.shared.isScrolling else { return }
            if let rawURL = resolve() {
                let fast = VideoPreviewCache.shared.fastURL(for: rawURL)
                hoverVideoURL = fast
                HoverVideoCoordinator.shared.activate(itemID: item.id)
            }
        }
        .animation(reduceMotion ? nil : Motion.easeOut150, value: isHoverActive)
        .animation(reduceMotion ? nil : Motion.easeOut150, value: isSelected)
        .task(id: item.thumbPath) {
            guard let path = item.thumbPath else {
                if loadedThumb != nil { loadedThumb = nil }
                return
            }
            // Already hot in NSCache -> cachedThumb renders synchronously on pass 1 (avoid redundant @State write!)
            if ProjectMediaCache.shared.cachedImage(for: path) != nil { return }
            loadedThumb = await ProjectMediaCache.shared.loadThumbnail(for: path)
        }
        .task(id: item.filePath) {
            guard item.type == .video, let url = item.fileURL else { return }
            if ProjectMediaCache.shared.cachedDuration(for: url.path) != nil { return }
            videoDuration = await ProjectMediaCache.shared.duration(for: url)
        }
    }

    // MARK: 1. Pure Unobstructed Image Tile

    private var imageTile: some View {
        let ratio = clampedRatio(min: 0.48, max: 2.2, fallback: 1.25)
        return Rectangle()
            .fill(ProjectAppearance.mediaWell)
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                if let cachedThumb {
                    Image(nsImage: cachedThumb)
                        .resizable()
                        .scaledToFill()
                } else if item.thumbPath == nil && item.status != .pending {
                    Image(systemName: "photo")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.tertiary)
                }
            }
            .overlay(alignment: .bottom) {
                if isHoverActive {
                    hoverGradientFooter(
                        title: cleanTitle(item.title, ignore: ["图片", "Image"]) ?? folderLabel,
                        subtitle: cleanSubtitle(item.summary) ?? ProjectAppearance.compactDate(item.createdAt),
                        tags: tags
                    ) {
                        if let onCopy {
                            overlayIconButton("doc.on.doc", help: "复制图片", action: onCopy)
                        }
                        if let onQuickLook, item.fileURL != nil {
                            overlayIconButton("eye", help: "快速预览", action: onQuickLook)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .clipped()
    }

    // MARK: 2. Pure Full-Bleed Video & Recording Tile (Pezi Minimal Corner Badge!)

    private var videoTile: some View {
        let ratio = clampedRatio(min: 0.56, max: 2.1, fallback: 16 / 9)
        let title = cleanTitle(item.title, ignore: ["视频"]) ?? (isRecording ? "屏幕录制" : "视频素材")
        return Rectangle()
            .fill(ProjectAppearance.mediaWell)
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                if let cachedThumb {
                    Image(nsImage: cachedThumb)
                        .resizable()
                        .scaledToFill()
                } else if item.thumbPath == nil && item.status != .pending {
                    Image(systemName: "film")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.tertiary)
                }
                if isPlayingHoverVideo, let url = hoverVideoURL {
                    HoverInlineVideoView(url: url, isMuted: HoverVideoCoordinator.shared.isMuted)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if isHoverActive {
                    if isPlayingHoverVideo {
                        HoverVideoCinemaOverlay(
                            title: title,
                            subtitle: resolvedVideoDuration ?? ""
                        ) {
                            cinemaIconButton(
                                HoverVideoCoordinator.shared.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                help: HoverVideoCoordinator.shared.isMuted ? "开启声音" : "静音"
                            ) {
                                HoverVideoCoordinator.shared.isMuted.toggle()
                            }
                            if let onQuickLook, item.fileURL != nil {
                                cinemaIconButton("eye", help: "快速预览", action: onQuickLook)
                            }
                        }
                        .transition(.opacity)
                    } else {
                        hoverGradientFooter(
                            title: title,
                            subtitle: cleanSubtitle(item.summary) ?? resolvedVideoDuration ?? ProjectAppearance.compactDate(item.createdAt),
                            tags: tags
                        ) {
                            if let onQuickLook, item.fileURL != nil {
                                overlayIconButton("eye", help: "快速预览", action: onQuickLook)
                            }
                        }
                        .transition(.opacity)
                    }
                }
            }
            .clipped()
            // Top-right badge morphs smoothly into a live playing countdown pill while hovered!
            .overlay(alignment: .topTrailing) {
                if item.status == .done {
                    Group {
                        if isPlayingHoverVideo {
                            HoverVideoLiveBadge(
                                fallbackDuration: resolvedVideoDuration,
                                isRecording: isRecording,
                                trailingBadge: nil
                            )
                        } else {
                            HStack(spacing: 4) {
                                if isRecording {
                                    Circle()
                                        .fill(ProjectAppearance.ink)
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Image(systemName: "video.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                if let durationLabel = resolvedVideoDuration {
                                    Text(durationLabel)
                                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                }
                            }
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3.5)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                    .padding(6)
                    .allowsHitTesting(false)
                }
            }
    }

    // MARK: 3. Full-Bleed Webmark / X Post Tile (Clean Photo First, Hover Reveals Info!)

    @ViewBuilder
    private var linkTile: some View {
        let excerpt = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let paragraphs = excerpt.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let displayTitle: String = {
            if isXPost, let first = paragraphs.first { return first }
            if let title = item.title, !title.isEmpty { return title }
            return linkHost ?? "网页链接"
        }()
        let displaySummary: String = {
            if isXPost { return paragraphs.dropFirst().joined(separator: " ") }
            return excerpt
        }()

        if item.thumbPath != nil {
            // Visual-first webmark tile: deterministic aspect-ratio frame immediately (zero flash from text card while thumb decodes!)
            let ratio = clampedRatio(min: 0.62, max: 2.05, fallback: 1.55)
            Rectangle()
                .fill(ProjectAppearance.mediaWell)
                .aspectRatio(ratio, contentMode: .fit)
                .overlay {
                    if let cachedThumb {
                        Image(nsImage: cachedThumb)
                            .resizable()
                            .scaledToFill()
                    }
                    if isPlayingHoverVideo, let url = hoverVideoURL {
                        HoverInlineVideoView(url: url, isMuted: HoverVideoCoordinator.shared.isMuted)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) {
                    if isHoverActive {
                        if isPlayingHoverVideo {
                            HoverVideoCinemaOverlay(
                                title: displayTitle,
                                subtitle: isXPost ? "x.com" : (isXHSPost ? "小红书" : (linkHost ?? "链接"))
                            ) {
                                cinemaIconButton(
                                    HoverVideoCoordinator.shared.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                    help: HoverVideoCoordinator.shared.isMuted ? "开启声音" : "静音"
                                ) {
                                    HoverVideoCoordinator.shared.isMuted.toggle()
                                }
                                if let onCopy {
                                    cinemaIconButton("doc.on.doc", help: "复制链接", action: onCopy)
                                }
                                if let onOpenExternal {
                                    cinemaIconButton("arrow.up.right", help: "浏览器打开", action: onOpenExternal)
                                }
                            }
                            .transition(.opacity)
                        } else {
                            hoverGradientFooter(
                                title: displayTitle,
                                subtitle: isXPost ? "x.com" : (isXHSPost ? "小红书" : (linkHost ?? "链接")),
                                tags: tags
                            ) {
                                if let onCopy {
                                    overlayIconButton("doc.on.doc", help: "复制链接", action: onCopy)
                                }
                                if let onOpenExternal {
                                    overlayIconButton("arrow.up.right", help: "浏览器打开", action: onOpenExternal)
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                }
                .clipped()
                .overlay(alignment: .topTrailing) {
                if item.status == .done {
                    let platformBadge = PlatformLogoBadge(
                        kind: isXPost ? .x : (isXHSPost ? .xiaohongshu : .web),
                        size: 22
                    )
                    Group {
                        if isPlayingHoverVideo {
                            HoverVideoLiveBadge(
                                fallbackDuration: nil,
                                isRecording: false,
                                trailingBadge: AnyView(platformBadge)
                            )
                        } else {
                            HStack(spacing: 4) {
                                if let media = linkMedia, media.hasVideo {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: "video.fill")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        if media.videoCount > 1 {
                                            Text("\(media.videoCount)")
                                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                        }
                                    }
                                    .foregroundStyle(.white.opacity(0.96))
                                    .padding(.horizontal, 6.5)
                                    .frame(height: 22)
                                    .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                                    )
                                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                                }

                                platformBadge
                            }
                        }
                    }
                    .padding(7)
                    .allowsHitTesting(false)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    HStack(spacing: 7) {
                        domainMonogram
                        Text(isXPost ? "x.com" : (isXHSPost ? "小红书" : (linkHost ?? "链接")))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let media = linkMedia, media.hasVideo {
                            HStack(spacing: 2.5) {
                                Image(systemName: "video.fill")
                                    .font(.system(size: 8.5, weight: .semibold))
                                if media.videoCount > 1 {
                                    Text("\(media.videoCount)")
                                        .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                                }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(ProjectAppearance.pill, in: Capsule())
                        }
                    }
                    .opacity((isSelected || selectionModeActive) && onToggleSelect != nil ? 0 : 1)
                    Spacer(minLength: 4)
                    ZStack(alignment: .trailing) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .opacity(isHoverActive ? 0 : 1)
                        HStack(spacing: 3) {
                            if let onPreview { inlineIconButton("eye", help: "应用内预览", action: onPreview) }
                            if let onCopy { inlineIconButton("doc.on.doc", help: "复制链接", action: onCopy) }
                            if let onOpenExternal { inlineIconButton("arrow.up.right", help: "打开网页", action: onOpenExternal) }
                        }
                        .opacity(isHoverActive ? 1 : 0)
                        .allowsHitTesting(isHoverActive)
                    }
                }
                .frame(height: 23)

                Text(displayTitle)
                    .font(.system(size: 13, weight: isXPost ? .regular : .semibold))
                    .foregroundStyle(.primary)
                    .lineSpacing(2.5)
                    .lineLimit(isXPost ? 5 : 3)
                    .fixedSize(horizontal: false, vertical: true)

                if !displaySummary.isEmpty {
                    Text(displaySummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(ProjectAppearance.compactDate(item.createdAt))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProjectAppearance.paper)
        }
    }

    // MARK: 4. Rich Document File Tile (PPT / PDF / CSV Mini-Table / Office / Design Files!)

    @ViewBuilder
    private var documentTile: some View {
        let ext = item.fileExtension
        let style = VaultIcons.documentStyle(for: ext)
        let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? item.title!
            : (item.fileURL?.deletingPathExtension().lastPathComponent ?? "文件")
        let subtitle = item.summary ?? MediaProcessing.documentTypeLabel(for: ext)

        if item.thumbPath != nil {
            // PPT / PPTX / Keynote / PDF / DOCX / XLSX / SVG / PSD real cover preview (deterministic aspect frame!)
            let ratio = clampedRatio(min: 0.62, max: 1.9, fallback: 4 / 3)
            Rectangle()
                .fill(ProjectAppearance.mediaWell)
                .aspectRatio(ratio, contentMode: .fit)
                .overlay {
                    if let cachedThumb {
                        Image(nsImage: cachedThumb)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .overlay(alignment: .bottom) {
                    if isHoverActive {
                        hoverGradientFooter(title: title, subtitle: subtitle, tags: tags) {
                            if let onPreview {
                                overlayIconButton("eye", help: "应用内预览", action: onPreview)
                            }
                            if let onCopy {
                                overlayIconButton("doc.on.doc", help: "复制文件", action: onCopy)
                            }
                            if let onOpenExternal {
                                overlayIconButton("arrow.up.right", help: "默认应用打开", action: onOpenExternal)
                            }
                        }
                        .transition(.opacity)
                    }
                }
                .clipped()
                .overlay(alignment: .topTrailing) {
                if item.status == .done {
                    Text(style.badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(style.color.opacity(0.90), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
        } else if (ext == "csv" || ext == "tsv"), let raw = item.contentText, !raw.isEmpty {
            // Structured mini data-table card for CSV / TSV (cached rows — ZERO re-parse on hover/select!)
            let delimiter: Character = ext == "tsv" ? "\t" : ","
            let rows = ProjectMediaCache.shared.csvPreviewRows(
                itemID: item.id,
                updatedAt: item.updatedAt,
                raw: raw,
                delimiter: delimiter
            )
            let headerRow = rows.first ?? []
            let bodyRows = Array(rows.dropFirst().prefix(4))
            let colCount = min(3, max(1, headerRow.count))

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Text(style.badge)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(style.color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text(subtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .opacity((isSelected || selectionModeActive) && onToggleSelect != nil ? 0 : 1)
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        if let onPreview { inlineIconButton("eye", help: "打开表格预览", action: onPreview) }
                        if let onCopy { inlineIconButton("doc.on.doc", help: "复制文件", action: onCopy) }
                        if let onOpenExternal { inlineIconButton("arrow.up.right", help: "默认应用打开", action: onOpenExternal) }
                    }
                    .opacity(isHoverActive ? 1 : 0)
                    .allowsHitTesting(isHoverActive)
                }
                .frame(height: 23)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !headerRow.isEmpty {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            ForEach(0..<colCount, id: \.self) { c in
                                Text(c < headerRow.count ? headerRow[c] : "")
                                    .font(.system(size: 9.5, weight: .semibold).monospaced())
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(ProjectAppearance.pill)

                        ForEach(Array(bodyRows.enumerated()), id: \.offset) { idx, row in
                            Rectangle().fill(ProjectAppearance.line).frame(height: 0.5)
                            HStack(spacing: 6) {
                                ForEach(0..<colCount, id: \.self) { c in
                                    Text(c < row.count ? row[c] : "")
                                        .font(.system(size: 9.5).monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(idx.isMultiple(of: 2) ? Color.clear : ProjectAppearance.pill.opacity(0.45))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(ProjectAppearance.line, lineWidth: 0.6)
                    )
                }

                Text(ProjectAppearance.compactDate(item.createdAt))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProjectAppearance.paper)
        } else {
            // Architectural document card (Markdown, JSON, ZIP, Audio, or pending thumbnail)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: style.icon)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(style.color)
                            .frame(width: 22, height: 22)
                            .background(style.color.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Text(style.badge)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .opacity((isSelected || selectionModeActive) && onToggleSelect != nil ? 0 : 1)
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        if let onPreview { inlineIconButton("eye", help: "应用内预览", action: onPreview) }
                        if let onCopy { inlineIconButton("doc.on.doc", help: "复制文件", action: onCopy) }
                        if let onOpenExternal { inlineIconButton("arrow.up.right", help: "默认应用打开", action: onOpenExternal) }
                    }
                    .opacity(isHoverActive ? 1 : 0)
                    .allowsHitTesting(isHoverActive)
                }
                .frame(height: 23)

                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let raw = item.contentText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                    Text(String(raw.prefix(240)))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2.5)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer()
                    Text(ProjectAppearance.compactDate(item.createdAt))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProjectAppearance.paper)
        }
    }

    // MARK: 4.5 Voice Memo Tile (Original Audio Inline Play + Polished Transcript!)

    private var voiceMemoTile: some View {
        let player = VoiceAudioPlayer.shared
        let isThisActive = player.activeItemID == item.id
        let isThisPlaying = isThisActive && player.isPlaying
        let progress = (isThisActive && player.duration > 0) ? min(1, max(0, player.currentTime / player.duration)) : 0
        let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? item.title!
            : "语音灵感"
        let transcript = item.contentText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let badgeLabel = item.summary?.replacingOccurrences(of: "语音灵感 · ", with: "") ?? "语音"

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(ProjectAppearance.ink)
                        .frame(width: 21, height: 21)
                        .background(ProjectAppearance.ink.opacity(0.15), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text(badgeLabel)
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .opacity((isSelected || selectionModeActive) && onToggleSelect != nil ? 0 : 1)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    if let fileURL = item.fileURL {
                        Button {
                            player.toggle(itemID: item.id, url: fileURL)
                        } label: {
                            Image(systemName: isThisPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(isThisPlaying ? .white : Color.primary.opacity(0.86))
                                .frame(width: 24, height: 24)
                                .background(
                                    isThisPlaying ? ProjectAppearance.ink : ProjectAppearance.pillHover,
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help(isThisPlaying ? "暂停原声" : "播放原声")
                    }

                    if isHoverActive, let onCopy {
                        inlineIconButton("doc.on.doc", help: "复制文字", action: onCopy)
                    }
                }
            }
            .frame(height: 24)

            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if !transcript.isEmpty {
                Text(transcript)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("已保留原始语音音频，点击播放或进入详情转写文字")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }

            if isThisActive {
                GeometryReader { bar in
                    ZStack(alignment: .leading) {
                        Capsule().fill(ProjectAppearance.pill)
                        Capsule()
                            .fill(ProjectAppearance.ink)
                            .frame(width: max(4, bar.size.width * progress))
                    }
                }
                .frame(height: 3)
            }

            HStack {
                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 9))
                    Text("原声 · M4A")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.tertiary)
                Spacer()
                Text(ProjectAppearance.compactDate(item.createdAt))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectAppearance.notePaper)
    }

    // MARK: 5. Editorial Matte Note Tile

    private var textTile: some View {
        let raw = (item.contentText ?? item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let hasDistinctHeading = lines.count >= 2 && (lines.first?.count ?? 0) <= 44
        let heading = hasDistinctHeading ? lines.first : nil
        let bodyText = hasDistinctHeading ? lines.dropFirst().joined(separator: "\n") : raw
        let isShortQuote = !hasDistinctHeading && raw.count <= 68

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text("笔记")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                .opacity((isSelected || selectionModeActive) && onToggleSelect != nil ? 0 : 1)
                Spacer()
                if let onCopy {
                    inlineIconButton("doc.on.doc", help: "复制文本", action: onCopy)
                        .opacity(isHoverActive ? 1 : 0)
                        .allowsHitTesting(isHoverActive)
                }
            }
            .frame(height: 23)

            if let heading {
                Text(heading)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(bodyText.isEmpty ? "空白笔记" : bodyText)
                .font(.system(size: isShortQuote ? 14 : 12.5, weight: isShortQuote ? .medium : .regular))
                .foregroundStyle(.primary.opacity(heading == nil ? 0.90 : 0.78))
                .lineSpacing(3.5)
                .lineLimit(heading == nil ? 7 : 5)
                .fixedSize(horizontal: false, vertical: true)

            if !tags.isEmpty {
                cardTagPills(tags: tags, onDark: false)
            }

            Text(ProjectAppearance.compactDate(item.createdAt))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectAppearance.notePaper)
    }

    // MARK: Helpers

    @ViewBuilder
    private var domainMonogram: some View {
        if isXPost {
            PlatformLogoBadge(kind: .x, size: 21)
        } else if isXHSPost {
            PlatformLogoBadge(kind: .xiaohongshu, size: 20)
        } else {
            let host = linkHost ?? "?"
            let color = Palette.color(for: host)
            let letter = String(host.prefix(1)).uppercased()
            Text(letter)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .frame(width: 21, height: 21)
                .background(
                    color.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
    }

    private func cardTagPills(tags: [String], onDark: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(tags.prefix(3)), id: \.self) { tag in
                Text(VaultIcons.displayTag(tag))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(onDark ? Color.white.opacity(0.92) : Color.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        onDark ? Color.white.opacity(0.18) : ProjectAppearance.pill,
                        in: Capsule()
                    )
            }
        }
    }

    private func hoverGradientFooter<Actions: View>(
        title: String?,
        subtitle: String,
        tags: [String] = [],
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black.opacity(0.46), location: 0.48),
                    .init(color: .black.opacity(0.78), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: tags.isEmpty ? 72 : 90)
            .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 5) {
                if !tags.isEmpty {
                    cardTagPills(tags: tags, onDark: true)
                }

                HStack(alignment: .bottom, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let title {
                            Text(title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        Text(subtitle)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.76))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 4) { actions() }
                }
            }
            .padding(.horizontal, 9)
            .padding(.bottom, 8)
        }
    }

    private func cleanSubtitle(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    @ViewBuilder
    private var selectionOrb: some View {
        // Browse-first purity: selection orbs appear ONLY when multi-select mode is active (long-press / ⌘-click / marquee)!
        if let onToggleSelect, (isSelected || selectionModeActive) {
            Button(action: onToggleSelect) {
                ZStack {
                    if isSelected {
                        Circle()
                            .fill(ProjectAppearance.selectionBlue)
                            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.1))
                            .shadow(color: .black.opacity(0.32), radius: 3, y: 1)
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Circle()
                            .fill(.black.opacity(0.32))
                            .overlay(Circle().strokeBorder(.white.opacity(0.78), lineWidth: 1.2))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    }
                }
                .frame(width: 20, height: 20)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .padding(3)
            .help(isSelected ? "取消选中 (⌘点击)" : "选中素材 (⌘点击多选)")
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if item.status == .pending || item.status == .enriching {
            ProgressView()
                .controlSize(.mini)
                .padding(6)
                .background(.black.opacity(0.55), in: .circle)
                .padding(6)
        } else if item.status == .failed {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .padding(6)
                .background(ProjectAppearance.ink, in: .circle)
                .padding(6)
                .help("写入失败，请重新导入")
        }
    }

    private func cinemaIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 21, height: 21)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private func overlayIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 25, height: 25)
                .background(.black.opacity(0.58), in: .circle)
                .overlay(Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.6))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private func inlineIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 23, height: 23)
                .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private func clampedRatio(min minVal: CGFloat, max maxVal: CGFloat, fallback: CGFloat) -> CGFloat {
        guard let path = item.thumbPath, let natural = ProjectMediaCache.shared.cachedAspectRatio(for: path) else {
            return fallback
        }
        return Swift.min(maxVal, Swift.max(minVal, natural))
    }

    private func cleanTitle(_ raw: String?, ignore: [String]) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !ignore.contains(trimmed) else { return nil }
        return trimmed
    }
}
