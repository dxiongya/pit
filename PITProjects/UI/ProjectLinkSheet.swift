import AppKit
import AVKit
import PDFKit
import QuickLookUI
import SwiftUI

// MARK: - Silky In-Window Zoomable Immersion Lightbox (Images, Videos, Links & Notes)

struct ProjectImmersionLightbox: View {
    let item: Item
    let library: ProjectLibrary
    var voice: ProjectVoiceRecorder? = nil
    let onDismiss: () -> Void

    @State private var fullImage: NSImage?
    @State private var pixelSize: String?
    @State private var duration: String?
    @State private var player: AVPlayer?

    // Butter-smooth cursor-anchored zoom & pan state for images
    @State private var scale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var pinchStartScale: CGFloat? = nil
    @State private var pinchStartOffset: CGSize? = nil
    @State private var pinchAnchorVector: CGSize = .zero
    @State private var hoverLocation: CGPoint? = nil
    @State private var stageSize: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var copied = false
    @State private var showInspector = false
    @State private var newTagInput = ""
    @State private var copiedOCR = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [Item] { library.selectedItems }
    private var currentIndex: Int? { items.firstIndex { $0.id == item.id } }
    private var previousItem: Item? {
        guard let i = currentIndex, i > 0 else { return nil }
        return items[i - 1]
    }
    private var nextItem: Item? {
        guard let i = currentIndex, i + 1 < items.count else { return nil }
        return items[i + 1]
    }

    private var effectiveScale: CGFloat {
        min(5.0, max(0.5, scale * gestureScale))
    }

    private var displayTitle: String {
        if let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        switch item.type {
        case .image: return "图片"
        case .video: return (item.title?.hasPrefix("录屏") == true) ? "屏幕录制" : "视频"
        case .link: return item.contentText.flatMap { URL(string: $0)?.host } ?? "链接"
        case .text: return "笔记"
        }
    }

    var body: some View {
        ZStack {
            // Frosted full-window darkroom backdrop
            ZStack {
                VisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                Color.black.opacity(0.68)
            }
            .ignoresSafeArea()
            .onTapGesture { onDismiss() }

            // Content Stage (+ Optional Slide-In OCR & Label Inspector Rail)
            HStack(spacing: 14) {
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showInspector {
                    inspectorRail
                        .frame(width: 300)
                        .frame(maxHeight: 620)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(.top, 54)
            .padding(.bottom, 54)
            .padding(.horizontal, 58)
            .animation(reduceMotion ? nil : Motion.easeOut200, value: showInspector)

            // Previous / Next Floating Arrows
            HStack {
                if let prev = previousItem {
                    navOrb("chevron.left", help: "上一项 (←)") { navigate(to: prev) }
                }
                Spacer()
                if let next = nextItem {
                    navOrb("chevron.right", help: "下一项 (→)") { navigate(to: next) }
                }
            }
            .padding(.horizontal, 16)

            // Floating Water-Glass Top Bar
            VStack {
                topBar
                    .padding(.top, 12)
                    .padding(.horizontal, 16)
                Spacer()
                if item.type == .image || item.type == .video {
                    bottomBar
                        .padding(.bottom, 14)
                        .padding(.horizontal, 16)
                }
            }
        }
        .task(id: item.id) {
            resetViewState()
            await prepareMedia()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    // MARK: - Floating Top Controls

    private var topBar: some View {
        HStack(spacing: 8) {
            // Title + Position Index Capsule
            HStack(spacing: 8) {
                let topIcon = item.isDocumentFile
                    ? VaultIcons.documentStyle(for: item.fileExtension).icon
                    : VaultIcons.typeIcon(for: item.type)
                Image(systemName: topIcon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let index = currentIndex, items.count > 1 {
                    Text("\(index + 1) / \(items.count)")
                        .font(.system(size: 11, weight: .regular).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .projectGlass(radius: 15)

            Spacer(minLength: 8)

            // Image Zoom Controls Capsule
            if item.type == .image {
                HStack(spacing: 2) {
                    FloatingBarIconButton(symbol: "minus", help: "缩小 (⌘-)", disabled: scale <= 1.0) {
                        zoom(by: 0.72)
                    }
                    Button {
                        withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
                            scale = 1.0
                            offset = .zero
                        }
                    } label: {
                        Text("\(Int((effectiveScale * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(minWidth: 42)
                            .frame(height: 22)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("重置为原始适配比例")

                    FloatingBarIconButton(symbol: "plus", help: "放大 (⌘+)", disabled: scale >= 4.5) {
                        zoom(by: 1.4)
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: 30)
                .projectGlass(radius: 15)
            }

            // Actions Capsule (Copy, Finder, QuickLook, Close)
            HStack(spacing: 2) {
                FloatingBarIconButton(
                    symbol: copied ? "checkmark" : "doc.on.doc",
                    help: "复制"
                ) {
                    library.copy(item)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                }

                Menu {
                    ForEach(ShareExpiry.allCases) { expiry in
                        Button(expiry.title) {
                            library.shareItems([item], expiry: expiry)
                        }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.84))
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.primary)
                .fixedSize()
                .focusEffectDisabled()
                .help("生成分享链接")

                if item.type == .link, let url = item.contentText.flatMap(PastePipeline.singleLineHTTPURL) {
                    FloatingBarIconButton(symbol: "arrow.up.right", help: "在浏览器打开") {
                        NSWorkspace.shared.open(url)
                    }
                } else if item.isDocumentFile, let fileURL = item.fileURL {
                    FloatingBarIconButton(symbol: "arrow.up.right", help: "使用默认应用打开") {
                        NSWorkspace.shared.open(fileURL)
                    }
                }

                if item.fileURL != nil {
                    FloatingBarIconButton(symbol: "folder", help: "在访达中显示") {
                        library.revealInFinder(item)
                    }
                    FloatingBarIconButton(symbol: "eye", help: "Quick Look") {
                        library.quickLook(item)
                    }
                }

                FloatingBarIconButton(
                    symbol: "sidebar.right",
                    help: showInspector ? "收起信息与 OCR 面板" : "展开信息、OCR 与标签面板",
                    active: showInspector,
                    tint: ProjectAppearance.selectionBlue
                ) {
                    withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                        showInspector.toggle()
                    }
                }

                Rectangle()
                    .fill(ProjectAppearance.line)
                    .frame(width: 0.75, height: 13)
                    .padding(.horizontal, 2)

                FloatingBarIconButton(symbol: "xmark", help: "关闭 (Esc / Space)") {
                    onDismiss()
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 30)
            .projectGlass(radius: 15)
        }
    }

    private var bottomBar: some View {
        let itemTags = library.tags(for: item)
        return HStack(spacing: 8) {
            if let meta = pixelSize ?? duration {
                Text(meta)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.85))
            }
            if !itemTags.isEmpty {
                Text("·")
                    .foregroundStyle(.tertiary)
                HStack(spacing: 4) {
                    ForEach(Array(itemTags.prefix(4)), id: \.self) { tag in
                        Button {
                            library.activeTag = tag
                            onDismiss()
                        } label: {
                            Text("#\(VaultIcons.displayTag(tag))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.86))
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(ProjectAppearance.pillHover, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("按标签「#\(tag)」筛选")
                    }
                }
            }
            if let group = library.group(for: item) {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(group.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if item.type == .image, let ocr = item.contentText, !ocr.isEmpty {
                Text("·")
                    .foregroundStyle(.tertiary)
                Button {
                    withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                        showInspector.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.viewfinder")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("OCR 文字")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(ProjectAppearance.selectionBlue)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("查看与复制图片中的 OCR 识别文字")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
        .projectGlass(radius: 15)
    }

    // MARK: - Slide-In Inspector Rail (Smart Summary, Editable Labels & Full OCR Text!)

    private var inspectorRail: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let tags = library.tags(for: item)
        let ocrText = (item.type == .image || item.type == .video)
            ? (item.contentText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : ""

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("智能信息与标签", systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                FloatingBarIconButton(symbol: "arrow.clockwise", help: "重新识别 OCR、总结与标签") {
                    library.reanalyze(item)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 1. Smart Title & Summary
                    VStack(alignment: .leading, spacing: 6) {
                        Text("摘要")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(displayTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if let summary = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !summary.isEmpty, summary != displayTitle {
                            Text(summary)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Rectangle().fill(ProjectAppearance.line).frame(height: 0.5)

                    // 2. Editable Labels Section
                    VStack(alignment: .leading, spacing: 8) {
                        Text("标签 Labels")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)

                        if !tags.isEmpty {
                            FlowTagLayout(spacing: 6) {
                                ForEach(tags, id: \.self) { tag in
                                    HStack(spacing: 4) {
                                        Button {
                                            library.activeTag = tag
                                            onDismiss()
                                        } label: {
                                            Text("#\(VaultIcons.displayTag(tag))")
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(.primary.opacity(0.90))
                                        }
                                        .buttonStyle(.plain)
                                        .focusEffectDisabled()

                                        Button {
                                            library.removeTag(tag, from: item)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 8.5, weight: .bold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .buttonStyle(.plain)
                                        .focusEffectDisabled()
                                        .help("移除标签「\(tag)」")
                                    }
                                    .padding(.horizontal, 8.5)
                                    .padding(.vertical, 4)
                                    .background(ProjectAppearance.pillHover, in: Capsule())
                                }
                            }
                        } else {
                            Text("暂无标签，可手动添加或点右上角重新识别")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                        }

                        // Quick Add Label Field
                        HStack(spacing: 6) {
                            TextField("输入新标签后回车…", text: $newTagInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .onSubmit { commitNewTag() }
                            if !newTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("添加") { commitNewTag() }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(ProjectAppearance.selectionBlue)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    // 3. OCR Extracted Text (Images & Videos)
                    if item.type == .image || item.type == .video {
                        Rectangle().fill(ProjectAppearance.line).frame(height: 0.5)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("识别文字 (OCR)", systemImage: "text.viewfinder")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                Spacer()
                                if !ocrText.isEmpty {
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(ocrText, forType: .string)
                                        copiedOCR = true
                                        Task {
                                            try? await Task.sleep(for: .seconds(1.4))
                                            copiedOCR = false
                                        }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: copiedOCR ? "checkmark" : "doc.on.doc")
                                                .font(.system(size: 10, weight: .semibold))
                                            Text(copiedOCR ? "已复制" : "复制")
                                                .font(.system(size: 11, weight: .medium))
                                        }
                                        .foregroundStyle(.primary.opacity(0.85))
                                        .padding(.horizontal, 8)
                                        .frame(height: 22)
                                        .background(ProjectAppearance.pillHover, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .focusEffectDisabled()
                                }
                            }

                            if ocrText.isEmpty {
                                Text("图片中未检测到明显文字，点右上角可重新识别。")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.tertiary)
                            } else {
                                Text(ocrText)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.86))
                                    .lineSpacing(4.5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(ProjectAppearance.pill.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                        }
                    }
                }
                .padding(16)
            }
            .scrollIndicators(.hidden)
        }
        .background {
            ZStack {
                VisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                ProjectAppearance.canvasVeil
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(ProjectAppearance.glassInnerStroke.opacity(0.55), lineWidth: 0.8).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.36), radius: 22, y: 8)
    }

    private func commitNewTag() {
        let trimmed = newTagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        library.addTag(trimmed, to: item)
        newTagInput = ""
    }

    // MARK: - Main Content Stage

    @ViewBuilder
    private var stage: some View {
        switch item.type {
        case .image:
            imageStage
        case .video:
            if let player {
                ProjectNativePlayerView(player: player)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.45), radius: 24, y: 8)
            } else {
                ProgressView()
                    .controlSize(.regular)
            }
        case .link:
            if let url = item.contentText.flatMap(PastePipeline.singleLineHTTPURL) {
                ProjectLinkSheet(item: item, url: url, store: library.store, onClose: onDismiss)
                    .shadow(color: .black.opacity(0.42), radius: 32, y: 12)
            } else {
                noteCardStage
            }
        case .text:
            if item.isVoiceMemo, let fileURL = item.fileURL {
                ProjectVoiceMemoStage(item: item, fileURL: fileURL, voice: voice)
                    .shadow(color: .black.opacity(0.42), radius: 32, y: 12)
            } else if item.isDocumentFile, let fileURL = item.fileURL {
                ProjectDocumentStage(item: item, fileURL: fileURL)
                    .shadow(color: .black.opacity(0.42), radius: 32, y: 12)
            } else {
                noteCardStage
            }
        }
    }

    private var imageStage: some View {
        let displayImage = fullImage ?? item.thumbPath.flatMap { ProjectMediaCache.shared.cachedImage(for: $0) }
        return GeometryReader { proxy in
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            ZStack {
                if let displayImage {
                    Image(nsImage: displayImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(maxWidth: proxy.size.width, maxHeight: proxy.size.height)
                        .scaleEffect(effectiveScale)
                        .offset(offset)
                        .clipShape(RoundedRectangle(cornerRadius: effectiveScale > 1.02 ? 0 : 6, style: .continuous))
                        .shadow(color: .black.opacity(0.40), radius: 24, y: 8)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    if pinchStartScale == nil {
                                        pinchStartScale = scale
                                        pinchStartOffset = offset
                                        let loc = hoverLocation ?? center
                                        pinchAnchorVector = CGSize(width: loc.x - center.x, height: loc.y - center.y)
                                    }
                                    let baseScale = pinchStartScale ?? scale
                                    let baseOffset = pinchStartOffset ?? offset
                                    let nextScale = min(5.0, max(0.85, baseScale * value.magnification))
                                    gestureScale = nextScale / max(0.01, baseScale)
                                    offset = anchoredOffset(
                                        fromScale: baseScale,
                                        toScale: nextScale,
                                        baseOffset: baseOffset,
                                        anchorVector: pinchAnchorVector
                                    )
                                }
                                .onEnded { value in
                                    let baseScale = pinchStartScale ?? scale
                                    let baseOffset = pinchStartOffset ?? offset
                                    let target = min(5.0, max(1.0, baseScale * value.magnification))
                                    let nextOffset = target <= 1.02
                                        ? .zero
                                        : anchoredOffset(
                                            fromScale: baseScale,
                                            toScale: target,
                                            baseOffset: baseOffset,
                                            anchorVector: pinchAnchorVector
                                        )
                                    pinchStartScale = nil
                                    pinchStartOffset = nil
                                    withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
                                        scale = target
                                        gestureScale = 1.0
                                        offset = nextOffset
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    guard scale > 1.02 else { return }
                                    if dragStartOffset == nil { dragStartOffset = offset }
                                    let base = dragStartOffset ?? .zero
                                    offset = CGSize(
                                        width: base.width + value.translation.width,
                                        height: base.height + value.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    dragStartOffset = nil
                                }
                        )
                        .simultaneousGesture(
                            SpatialTapGesture(count: 2)
                                .onEnded { value in
                                    withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
                                        if scale > 1.1 {
                                            scale = 1.0
                                            offset = .zero
                                        } else {
                                            let target: CGFloat = 2.4
                                            let loc = hoverLocation ?? value.location
                                            let p = CGSize(width: loc.x - center.x, height: loc.y - center.y)
                                            offset = anchoredOffset(
                                                fromScale: scale,
                                                toScale: target,
                                                baseOffset: offset,
                                                anchorVector: p
                                            )
                                            scale = target
                                        }
                                    }
                                }
                        )
                } else {
                    ProgressView()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverLocation = location
                case .ended:
                    hoverLocation = nil
                }
            }
            .onAppear { stageSize = proxy.size }
            .onChange(of: proxy.size) { _, newSize in stageSize = newSize }
            .clipped()
        }
    }

    /// Affine invariant keeping the image pixel under `anchorVector` (relative to stage center) locked in place across zoom.
    private func anchoredOffset(
        fromScale: CGFloat,
        toScale: CGFloat,
        baseOffset: CGSize,
        anchorVector: CGSize
    ) -> CGSize {
        guard fromScale > 0.01 else { return .zero }
        let ratio = toScale / fromScale
        return CGSize(
            width: baseOffset.width * ratio + anchorVector.width * (1 - ratio),
            height: baseOffset.height * ratio + anchorVector.height * (1 - ratio)
        )
    }

    private var noteCardStage: some View {
        let text = item.contentText ?? ""
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let title = item.title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                    Text(text)
                        .font(.system(size: 14.5))
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineSpacing(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(28)
            }
            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)
            HStack {
                Text(Date(timeIntervalSince1970: item.createdAt),
                     format: .dateTime.year().month().day().hour().minute())
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(text.count) 字")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 24)
            .frame(height: 38)
        }
        .frame(maxWidth: 620, maxHeight: 520)
        .background(ProjectAppearance.notePaper)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(ProjectAppearance.glassInnerStroke, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.45), radius: 28, y: 10)
    }

    private func navOrb(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .projectGlass(radius: 17)
        .help(help)
    }

    private func navigate(to target: Item) {
        withAnimation(reduceMotion ? nil : Motion.easeOut150) {
            library.detail = target
        }
    }

    private func zoom(by factor: CGFloat) {
        let target = min(5.0, max(1.0, scale * factor))
        let anchorVec: CGSize = {
            if let loc = hoverLocation, stageSize.width > 1, stageSize.height > 1 {
                return CGSize(width: loc.x - stageSize.width / 2, height: loc.y - stageSize.height / 2)
            }
            return .zero
        }()
        let nextOffset = target <= 1.02
            ? .zero
            : anchoredOffset(fromScale: scale, toScale: target, baseOffset: offset, anchorVector: anchorVec)
        withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
            scale = target
            offset = nextOffset
        }
    }

    private func resetViewState() {
        scale = 1.0
        gestureScale = 1.0
        offset = .zero
        pinchStartScale = nil
        pinchStartOffset = nil
        pinchAnchorVector = .zero
        dragStartOffset = nil
        fullImage = nil
        pixelSize = nil
        duration = nil
        player?.pause()
        player = nil
    }

    private func prepareMedia() async {
        switch item.type {
        case .image:
            let url = item.fileURL ?? item.thumbURL
            guard let url else { return }
            let loaded = await Task.detached(priority: .userInitiated) {
                MediaProcessing.downsampledImage(at: url, maxPixelSize: 3200)
            }.value
            guard !Task.isCancelled else { return }
            if let loaded {
                fullImage = loaded.image
                if let orig = loaded.originalPixels, orig.width > 0, orig.height > 0 {
                    pixelSize = "\(Int(orig.width)) × \(Int(orig.height))"
                } else if let rep = loaded.image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                    pixelSize = "\(rep.pixelsWide) × \(rep.pixelsHigh)"
                } else if loaded.image.size.width.isFinite, loaded.image.size.height.isFinite, loaded.image.size.width > 0 {
                    pixelSize = "\(Int(loaded.image.size.width)) × \(Int(loaded.image.size.height))"
                }
            }
        case .video:
            if let url = item.fileURL {
                duration = await ProjectMediaCache.shared.duration(for: url)
                guard !Task.isCancelled else { return }
                let avPlayer = AVPlayer(url: url)
                player = avPlayer
                avPlayer.play()
            }
        case .link, .text:
            break
        }
    }
}

// MARK: - Modern Split-Pane Water-Glass Link / X / Xiaohongshu Reader

struct ProjectLinkSheet: View {
    let item: Item
    let url: URL
    let store: ProjectStore
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var preview: ProjectLinkPreview?
    @State private var attempt = 0
    @State private var loading = true
    @State private var failed = false
    @State private var copied = false
    @State private var selectedMediaIndex = 0

    private var source: URL { preview?.source ?? XPostReader.publicPostURL(url) ?? url }
    private var isPost: Bool { XPostReader.postID(for: source) != nil }
    private var isXHS: Bool { XHSReader.isXHSHost(source) }

    private var cleanHost: String {
        guard let host = source.host else { return "网页链接" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var platformLabel: String {
        if isPost { return "X 帖子" }
        if isXHS { return "小红书笔记" }
        return cleanHost
    }

    private var attachments: [ProjectLinkPreview.Attachment] {
        preview?.attachments ?? []
    }

    private var hasMedia: Bool {
        !attachments.isEmpty || (preview == nil && item.thumbPath != nil)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        GeometryReader { geometry in
            let isSplit = geometry.size.width >= 680 && hasMedia
            Group {
                if isSplit {
                    HStack(spacing: 0) {
                        mediaStage
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Rectangle()
                            .fill(ProjectAppearance.line)
                            .frame(width: 0.75)

                        infoRail
                            .frame(width: min(330, max(276, geometry.size.width * 0.34)))
                            .frame(maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        compactRailHeader
                        Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                if hasMedia {
                                    mediaStage
                                        .frame(height: 380)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                infoBody
                            }
                            .padding(22)
                        }
                        Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)
                        railFooter
                    }
                }
            }
            .background {
                ZStack {
                    VisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                    ProjectAppearance.canvasVeil
                }
            }
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: ProjectAppearance.glassInnerStroke.opacity(0.65), location: 0.0),
                                .init(color: ProjectAppearance.glassSideStroke, location: 0.45),
                                .init(color: ProjectAppearance.glassBottomStroke.opacity(0.55), location: 1.0),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.9
                    )
                    .allowsHitTesting(false)
            )
        }
        .frame(maxWidth: hasMedia ? 1040 : 620, maxHeight: hasMedia ? 680 : 480)
        .animation(reduceMotion ? nil : Motion.easeOut200, value: hasMedia)
        .task(id: attempt) { await load(useCache: attempt == 0) }
    }

    // MARK: - Left Pane: Borderless Natural-Aspect Media Showcase + Carousel Strip

    private var mediaStage: some View {
        let count = attachments.count
        let safeIndex = count > 0 ? min(max(0, selectedMediaIndex), count - 1) : 0

        return ZStack {
            // Subtle darkroom stage contrast behind bright UI prototypes
            Color.black.opacity(0.24)

            if count > 0 {
                let active = attachments[safeIndex]
                VStack(spacing: 0) {
                    ZStack {
                        Group {
                            switch active.kind {
                            case .image:
                                ProjectRemoteImage(url: active.url)
                            case .video:
                                ProjectLinkVideo(attachment: active)
                            }
                        }
                        .id(active.url)
                        .transition(.opacity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.top, 22)
                    .padding(.bottom, count > 1 ? 12 : 22)

                    if count > 1 {
                        carouselStrip(count: count, activeIndex: safeIndex)
                            .padding(.bottom, 16)
                    }
                }
                .overlay {
                    if count > 1 {
                        HStack {
                            stageArrow("chevron.left", disabled: safeIndex == 0) {
                                switchMedia(to: safeIndex - 1)
                            }
                            Spacer()
                            stageArrow("chevron.right", disabled: safeIndex >= count - 1) {
                                switchMedia(to: safeIndex + 1)
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                }
            } else if let path = item.thumbPath, let image = ProjectMediaCache.shared.cachedImage(for: path) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.32), radius: 18, y: 6)
                    .padding(24)
            }
        }
    }

    private func carouselStrip(count: Int, activeIndex: Int) -> some View {
        HStack(spacing: 7) {
            ForEach(Array(attachments.enumerated()), id: \.offset) { idx, attachment in
                let active = idx == activeIndex
                Button {
                    switchMedia(to: idx)
                } label: {
                    ProjectCarouselThumb(attachment: attachment, isActive: active)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            Text("\(activeIndex + 1) / \(count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.78))
                .padding(.leading, 4)
                .padding(.trailing, 6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .projectGlass(radius: 14)
    }

    private func stageArrow(_ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(disabled ? Color.primary.opacity(0.24) : Color.primary)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
        .projectGlass(radius: 15)
        .opacity(disabled ? 0.45 : 1)
    }

    private func switchMedia(to index: Int) {
        let clamped = min(max(0, index), max(0, attachments.count - 1))
        guard clamped != selectedMediaIndex else { return }
        withAnimation(reduceMotion ? nil : Motion.easeOut150) {
            selectedMediaIndex = clamped
        }
    }

    // MARK: - Right Pane: Clean Editorial Inspector Rail

    private var infoRail: some View {
        VStack(spacing: 0) {
            compactRailHeader
            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            ScrollView {
                infoBody
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
            }
            .scrollIndicators(.hidden)

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)
            railFooter
        }
    }

    private var compactRailHeader: some View {
        HStack(spacing: 8) {
            platformBadge

            Text(platformLabel)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            FloatingBarIconButton(
                symbol: copied ? "checkmark" : "doc.on.doc",
                help: copied ? "已复制链接" : "复制原链接"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source.absoluteString, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            }

            FloatingBarIconButton(symbol: "arrow.clockwise", help: "重新解析", disabled: loading) {
                attempt += 1
            }

            if onClose == nil {
                Button("完成") { dismiss() }
                    .buttonStyle(ProjectActionStyle(prominent: true, compact: true))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    @ViewBuilder
    private var platformBadge: some View {
        PlatformLogoBadge(
            kind: isPost ? .x : (isXHS ? .xiaohongshu : .web),
            size: 22
        )
    }

    @ViewBuilder
    private var infoBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let preview {
                if let author = preview.author {
                    HStack(spacing: 10) {
                        let initial = String(author.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
                        Text(initial.isEmpty ? "?" : initial)
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(ProjectAppearance.pillHover, in: Circle())
                            .overlay(Circle().strokeBorder(ProjectAppearance.line, lineWidth: 0.75))

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(author)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let handle = preview.handle {
                                Text("@\(handle)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if let title = preview.title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let text = preview.text, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineSpacing(5.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let quoted = preview.quoted {
                    quotedPostCard(quoted)
                }

                if !preview.links.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("附带链接")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                        ForEach(preview.links) { entry in
                            Link(destination: entry.url) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(entry.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(ProjectAppearance.selectionBlue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .help(entry.url.absoluteString)
                        }
                    }
                }
            } else {
                if let title = item.title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let text = item.summary, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在解析链接内容…")
                        .font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            } else if failed {
                Text("暂时无法解析更多页面详情，可直接打开原网页查看。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }
    }

    private var railFooter: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1.5) {
                if let summary = mediaSummaryLabel {
                    Text(summary)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.75))
                }
                Text(Date(timeIntervalSince1970: item.createdAt),
                     format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 6)

            Link(destination: source) {
                HStack(spacing: 4) {
                    Text(isPost ? "查看原帖" : (isXHS ? "查看笔记" : "打开网页"))
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(ProjectAppearance.pillHover, in: Capsule())
                .overlay(Capsule().strokeBorder(ProjectAppearance.line, lineWidth: 0.6))
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var mediaSummaryLabel: String? {
        guard !attachments.isEmpty else { return nil }
        let videos = attachments.filter { $0.kind == .video }.count
        let images = attachments.filter { $0.kind == .image }.count
        if videos > 0 && images > 0 { return "\(videos) 段视频 · \(images) 张图片" }
        if videos > 0 { return "\(videos) 段视频" }
        return "\(images) 张图片"
    }

    private func quotedPostCard(_ quoted: ProjectLinkPreview.QuotedPost) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "quote.opening")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                if let author = quoted.author, !author.isEmpty {
                    Text(author)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if let handle = quoted.handle, !handle.isEmpty {
                    Text("@\(handle)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let qSource = quoted.source {
                    Link(destination: qSource) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .help("打开引用原帖")
                }
            }
            if let qText = quoted.text, !qText.isEmpty {
                Text(qText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.82))
                    .lineSpacing(4.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ProjectAppearance.line, lineWidth: 0.75)
        )
    }

    private func load(useCache: Bool) async {
        selectedMediaIndex = 0
        var shouldBackgroundRefresh = false
        if useCache, let cached = try? store.linkPreview(for: item.id) {
            preview = cached
            // Auto-heal older cached X posts that missed quoted tweets or media attachments
            if isPost && cached.attachments.isEmpty && cached.quoted == nil {
                shouldBackgroundRefresh = true
            } else {
                loading = false
                return
            }
        }

        loading = true
        failed = false
        do {
            let loaded = try await ProjectLinkReader.read(url)
            guard !Task.isCancelled else { return }
            preview = loaded
            try? store.saveLinkPreview(loaded, for: item.id)
            await syncCoverThumbnailIfNeeded(from: loaded)
        } catch {
            guard !Task.isCancelled else { return }
            if !shouldBackgroundRefresh {
                failed = true
            }
        }
        loading = false
    }

    private func syncCoverThumbnailIfNeeded(from loaded: ProjectLinkPreview) async {
        guard item.thumbPath == nil else { return }
        guard let coverURL = loaded.attachments.first?.poster
            ?? loaded.attachments.first(where: { $0.kind == .image })?.url else { return }
        var req = URLRequest(url: coverURL, timeoutInterval: 10)
        req.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        if coverURL.host?.lowercased().contains("xhscdn") == true {
            req.setValue("https://www.xiaohongshu.com/", forHTTPHeaderField: "Referer")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              NSImage(data: data) != nil else { return }
        let thumbURL = store.directories.thumbs.appending(path: "\(item.id).jpg")
        guard (try? data.write(to: thumbURL, options: .atomic)) != nil else { return }
        try? store.items.updateItem(id: item.id) {
            $0.thumbPath = thumbURL.path
            if let title = loaded.title, !title.isEmpty, ($0.title == nil || $0.title == url.host) {
                $0.title = title
            }
        }
    }
}

// MARK: - Cached & Downsampled Remote Image / Natural-Aspect Video Components

@MainActor
private final class RemoteMediaLoader {
    static let shared = RemoteMediaLoader()

    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    private init() {
        cache.countLimit = 180
        cache.totalCostLimit = 72 * 1024 * 1024 // ~72MB remote Lightbox media cache
    }

    func cachedImage(for url: URL, maxPixelSize: CGFloat) -> NSImage? {
        cache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize) as NSString)
    }

    func fetchImage(from url: URL, maxPixelSize: CGFloat = 2200) async -> NSImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if let running = inFlight[key] { return await running.value }

        let task = Task<NSImage?, Never> {
            let decoded: (image: NSImage, cost: Int)? = await Task.detached(priority: .userInitiated) {
                var request = URLRequest(url: url, timeoutInterval: 10)
                request.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
                if url.host?.lowercased().contains("xhscdn") == true {
                    request.setValue("https://www.xiaohongshu.com/", forHTTPHeaderField: "Referer")
                }
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let image = MediaProcessing.downsampledImage(from: data, maxPixelSize: maxPixelSize),
                      image.size.width > 0 else { return nil }
                let cost = max(1, Int(image.size.width * image.size.height * 4))
                return (image, cost)
            }.value

            guard let decoded else { return nil }
            cache.setObject(decoded.image, forKey: key as NSString, cost: decoded.cost)
            return decoded.image
        }

        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    private func cacheKey(url: URL, maxPixelSize: CGFloat) -> String {
        "\(Int(maxPixelSize))|\(url.absoluteString)"
    }
}

private struct ProjectCarouselThumb: View {
    let attachment: ProjectLinkPreview.Attachment
    let isActive: Bool
    @State private var thumb: NSImage?

    private var previewURL: URL? {
        attachment.kind == .video ? attachment.poster : attachment.url
    }

    var body: some View {
        ZStack {
            if let thumb {
                Image(nsImage: thumb)
                    .resizable()
                    .scaledToFill()
            } else {
                ProjectAppearance.mediaWell
                Image(systemName: attachment.kind == .video ? "video.fill" : "photo")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if attachment.kind == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.55), in: Circle())
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isActive ? ProjectAppearance.selectionBlue : ProjectAppearance.line,
                              lineWidth: isActive ? 2 : 0.75)
        )
        .opacity(isActive ? 1 : 0.65)
        .task(id: previewURL) {
            guard let previewURL else { return }
            if let hit = RemoteMediaLoader.shared.cachedImage(for: previewURL, maxPixelSize: 120) {
                thumb = hit
            } else {
                thumb = await RemoteMediaLoader.shared.fetchImage(from: previewURL, maxPixelSize: 120)
            }
        }
    }
}

private struct ProjectRemoteImage: View {
    let url: URL

    @State private var loadedImage: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let loadedImage {
                Image(nsImage: loadedImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.32), radius: 20, y: 8)
                    .accessibilityLabel("资源图片")
            } else if failed {
                Link(destination: url) {
                    Label("打开原图", systemImage: "photo")
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .projectGlass(radius: 12)
                }
            } else {
                ProgressView()
                    .controlSize(.regular)
            }
        }
        .task(id: url) {
            if let hit = RemoteMediaLoader.shared.cachedImage(for: url, maxPixelSize: 2200) {
                loadedImage = hit
                failed = false
                return
            }
            loadedImage = nil
            failed = false
            if let img = await RemoteMediaLoader.shared.fetchImage(from: url, maxPixelSize: 2200) {
                loadedImage = img
            } else {
                failed = true
            }
        }
    }
}

private struct ProjectLinkVideo: View {
    let attachment: ProjectLinkPreview.Attachment
    @State private var posterImage: NSImage?
    @State private var naturalRatio: CGFloat?
    @State private var player: AVPlayer?
    @State private var hovering = false

    /// Uses real poster/video ratio so portrait mobile UI prototypes NEVER get ugly 16:9 black pillarboxes!
    private var resolvedRatio: CGFloat {
        if let r = naturalRatio, r.isFinite, r > 0.25, r < 3.0 {
            return r
        }
        if let img = posterImage, img.size.height > 0 {
            return min(2.4, max(0.38, img.size.width / img.size.height))
        }
        return 16 / 9
    }

    var body: some View {
        Group {
            if let player {
                ProjectNativePlayerView(player: player)
                    .aspectRatio(resolvedRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.34), radius: 22, y: 8)
                    .accessibilityLabel("帖子视频")
            } else {
                Button {
                    let avPlayer = AVPlayer(url: attachment.url)
                    self.player = avPlayer
                    avPlayer.play()
                } label: {
                    ZStack {
                        if let posterImage {
                            Image(nsImage: posterImage)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                        } else {
                            Rectangle()
                                .fill(ProjectAppearance.mediaWell)
                                .aspectRatio(resolvedRatio, contentMode: .fit)
                        }

                        // Weightless iOS 26/27 Water-Glass circular play orb (never blocks UI text like a clunky pill!)
                        ZStack {
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .offset(x: 1.5)
                        }
                        .frame(width: 54, height: 54)
                        .projectGlass(radius: 27)
                        .scaleEffect(hovering ? 1.07 : 1.0)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.34), radius: 22, y: 8)
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 4) {
                            Image(systemName: "video.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("视频")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.48), in: Capsule())
                        .padding(10)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .onHover { hovering = $0 }
                .animation(Motion.easeOut150, value: hovering)
                .accessibilityLabel("播放视频")
            }
        }
        .task(id: attachment.url) {
            posterImage = nil
            naturalRatio = nil
            if let poster = attachment.poster,
               let img = await RemoteMediaLoader.shared.fetchImage(from: poster, maxPixelSize: 2200) {
                posterImage = img
                if img.size.height > 0 {
                    naturalRatio = img.size.width / img.size.height
                }
            }
            if naturalRatio == nil {
                let asset = AVURLAsset(url: attachment.url)
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let size = try? await track.load(.naturalSize),
                   let transform = try? await track.load(.preferredTransform) {
                    let transformed = size.applying(transform)
                    let w = abs(transformed.width)
                    let h = abs(transformed.height)
                    if h > 0, w > 0 { naturalRatio = w / h }
                }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

/// Use AppKit's player directly because SwiftUI's VideoPlayer can abort
/// during view initialization on macOS 15.
private struct ProjectNativePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player?.pause()
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

// MARK: - Dedicated Voice Memo Lightbox Stage (Original Audio Scrubber + Polished Transcript Reader)

private struct ProjectVoiceMemoStage: View {
    let item: Item
    let fileURL: URL
    let voice: ProjectVoiceRecorder?

    @State private var transcript: String = ""
    @State private var copiedText = false
    @State private var retranscribing = false

    private var player: VoiceAudioPlayer { VoiceAudioPlayer.shared }
    private var isActive: Bool { player.activeItemID == item.id }
    private var isPlaying: Bool { isActive && player.isPlaying }
    private var currentTime: TimeInterval { isActive ? player.currentTime : 0 }
    private var totalDuration: TimeInterval { isActive ? max(player.duration, 1) : 1 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? item.title!
            : "语音灵感"

        VStack(spacing: 0) {
            // Top Audio Player Deck (Play/Pause, Scrubber, Speed, Reveal Original .m4a)
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        player.toggle(itemID: item.id, url: fileURL)
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: isPlaying ? 0 : 1)
                            .frame(width: 42, height: 42)
                            .background(ProjectAppearance.ink, in: Circle())
                            .shadow(color: ProjectAppearance.ink.opacity(0.32), radius: 8, y: 2)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(isPlaying ? "暂停播放原声" : "播放原始语音")

                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(item.summary ?? "语音灵感")
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(Date(timeIntervalSince1970: item.createdAt),
                                 format: .dateTime.year().month().day().hour().minute())
                                .foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 11.5).monospacedDigit())
                    }

                    Spacer(minLength: 8)

                    Button {
                        player.cycleRate()
                    } label: {
                        Text(player.rate == 1.0 ? "1×" : (player.rate == 1.5 ? "1.5×" : "2×"))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.86))
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(ProjectAppearance.pillHover, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("切换倍速播放")

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("原音频")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.primary.opacity(0.86))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(ProjectAppearance.pill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("在访达中查看原始 .m4a 音频文件")
                }

                // Scrubbable Timeline Bar
                HStack(spacing: 10) {
                    Text(VoiceTextFormatter.formatDuration(max(0, currentTime)))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)

                    Slider(
                        value: Binding(
                            get: { currentTime },
                            set: { player.seek(itemID: item.id, url: fileURL, to: $0) }
                        ),
                        in: 0...totalDuration
                    )
                    .tint(ProjectAppearance.ink)

                    Text(isActive && player.duration > 0
                         ? VoiceTextFormatter.formatDuration(player.duration)
                         : (item.summary?.replacingOccurrences(of: "语音灵感 · ", with: "") ?? "--:--"))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .leading)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            // Transcript Action Subheader
            HStack(spacing: 8) {
                Label("整理文字", systemImage: "text.alignleft")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if !transcript.isEmpty {
                    Text("\(transcript.count) 字")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if let voice {
                    Menu {
                        Button("中文重新转写") { triggerRetranscribe(voice: voice, locale: .zhCN) }
                        Button("English 重新转写") { triggerRetranscribe(voice: voice, locale: .enUS) }
                    } label: {
                        HStack(spacing: 4) {
                            if retranscribing {
                                ProgressView().controlSize(.mini).scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            Text(retranscribing ? "转写中…" : "重新转写")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(ProjectAppearance.pill, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(retranscribing)
                }

                if !transcript.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript, forType: .string)
                        copiedText = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copiedText = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedText ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(copiedText ? "已复制" : "复制文字")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(ProjectAppearance.pillHover, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
            .padding(.horizontal, 22)
            .frame(height: 40)
            .background(ProjectAppearance.pill.opacity(0.45))

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            // Full Selectable Formatted Transcript Body
            ScrollView {
                if transcript.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform.and.mic")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("暂无转写文字，原始音频已完整保存")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text("点击上方播放按钮可收听原声，或点右上角「重新转写」生成文字。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else {
                    Text(transcript)
                        .font(.system(size: 15))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineSpacing(7)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(24)
                }
            }
        }
        .frame(maxWidth: 680, maxHeight: 560)
        .background {
            ZStack {
                VisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                ProjectAppearance.canvasVeil
            }
        }
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(ProjectAppearance.glassInnerStroke.opacity(0.55), lineWidth: 0.85)
                .allowsHitTesting(false)
        )
        .task(id: item.id) {
            transcript = item.contentText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    private func triggerRetranscribe(voice: ProjectVoiceRecorder, locale: ProjectVoiceRecorder.LocaleOption) {
        retranscribing = true
        Task {
            if let updated = await voice.retranscribe(item: item, locale: locale) {
                transcript = updated
            }
            retranscribing = false
        }
    }
}

// MARK: - In-Window Rich Document Viewer (CSV Table, Native PDF, Embedded QuickLook for PPT/DOCX/XLSX/KEY)

private struct ProjectDocumentStage: View {
    let item: Item
    let fileURL: URL

    private var ext: String { fileURL.pathExtension.lowercased() }
    private var style: (badge: String, icon: String, color: Color) { VaultIcons.documentStyle(for: ext) }
    private var title: String {
        if let t = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return fileURL.deletingPathExtension().lastPathComponent
    }
    private var subtitle: String {
        item.summary ?? MediaProcessing.documentTypeLabel(for: ext)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            // Compact unified document header
            HStack(spacing: 9) {
                Text(style.badge)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(style.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    NSWorkspace.shared.open(fileURL)
                } label: {
                    HStack(spacing: 4) {
                        Text("默认应用打开")
                            .font(.system(size: 12, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 11)
                    .frame(height: 27)
                    .background(ProjectAppearance.pillHover, in: Capsule())
                    .overlay(Capsule().strokeBorder(ProjectAppearance.line, lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            .padding(.horizontal, 18)
            .frame(height: 52)

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            // Format-specific interactive document surface
            Group {
                if ext == "csv" || ext == "tsv" {
                    ProjectCSVTableViewer(fileURL: fileURL, delimiter: ext == "tsv" ? "\t" : ",")
                } else if ext == "pdf" {
                    ProjectNativePDFView(url: fileURL)
                } else if ["md", "markdown", "txt", "json", "yaml", "yml", "xml"].contains(ext) {
                    ProjectTextFileViewer(fileURL: fileURL, isCode: ["json", "yaml", "yml", "xml"].contains(ext))
                } else {
                    // PPT / PPTX / Keynote / Word / Excel / Pages / Numbers / SVG / PSD / Audio via native QLPreviewView!
                    ProjectEmbeddedQuickLookView(url: fileURL)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: 1060, maxHeight: 680)
        .background {
            ZStack {
                VisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                ProjectAppearance.canvasVeil
            }
        }
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(ProjectAppearance.glassInnerStroke.opacity(0.55), lineWidth: 0.8)
                .allowsHitTesting(false)
        )
    }
}

private struct ProjectCSVTableViewer: View {
    let fileURL: URL
    let delimiter: Character

    @State private var headers: [String] = []
    @State private var rows: [[String]] = []
    @State private var filter = ""
    @State private var loading = true

    private var filteredRows: [[String]] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return rows }
        return rows.filter { row in row.contains { $0.lowercased().contains(q) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField("在表格中筛选行…", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("\(filteredRows.count) / \(rows.count) 行 · \(headers.count) 列")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(ProjectAppearance.pill.opacity(0.6))

            Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)

            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if headers.isEmpty && rows.isEmpty {
                Text("表格为空或无法解析编码")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let colWidth: CGFloat = max(110, min(220, 920 / CGFloat(max(1, headers.count))))
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(Array(filteredRows.enumerated()), id: \.offset) { rowIndex, row in
                                HStack(spacing: 0) {
                                    Text("\(rowIndex + 1)")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 44, alignment: .trailing)
                                        .padding(.trailing, 10)

                                    ForEach(0..<headers.count, id: \.self) { colIndex in
                                        let value = colIndex < row.count ? row[colIndex] : ""
                                        Text(value)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary.opacity(0.90))
                                            .lineLimit(2)
                                            .textSelection(.enabled)
                                            .frame(width: colWidth, alignment: .leading)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                    }
                                }
                                .background(rowIndex.isMultiple(of: 2) ? Color.clear : ProjectAppearance.pill.opacity(0.42))
                                Rectangle().fill(ProjectAppearance.line.opacity(0.6)).frame(height: 0.5)
                            }
                        } header: {
                            HStack(spacing: 0) {
                                Text("#")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 44, alignment: .trailing)
                                    .padding(.trailing, 10)

                                ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                                    Text(header.isEmpty ? "列" : header)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .frame(width: colWidth, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 9)
                                }
                            }
                            .background(ProjectAppearance.shell)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(ProjectAppearance.line).frame(height: 0.75)
                            }
                        }
                    }
                }
            }
        }
        .task(id: fileURL) {
            loading = true
            let parsed: ([String], [[String]]) = await Task.detached(priority: .userInitiated) {
                guard let raw = MediaProcessing.readTextPreview(from: fileURL, maxBytes: 1_048_576) else {
                    return ([], [])
                }
                let table = MediaProcessing.parseDelimitedTable(raw, delimiter: delimiter, maxRows: 1000)
                guard let first = table.first else { return ([], []) }
                let maxCols = table.map(\.count).max() ?? first.count
                let paddedHeaders = first + (first.count < maxCols ? (first.count..<maxCols).map { "列 \($0 + 1)" } : [])
                return (paddedHeaders, Array(table.dropFirst()))
            }.value
            headers = parsed.0
            rows = parsed.1
            loading = false
        }
    }
}

private struct ProjectTextFileViewer: View {
    let fileURL: URL
    let isCode: Bool
    @State private var text: String?

    var body: some View {
        ScrollView {
            if let text {
                Text(text)
                    .font(isCode ? .system(size: 12.5, design: .monospaced) : .system(size: 14))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineSpacing(isCode ? 4 : 6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .task(id: fileURL) {
            text = await Task.detached(priority: .userInitiated) {
                MediaProcessing.readTextPreview(from: fileURL, maxBytes: 262_144) ?? "无法读取文件内容"
            }.value
        }
    }
}

private struct ProjectNativePDFView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}

/// Simple wrapping flow layout for editable label pills in the Lightbox inspector.
private struct FlowTagLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 260
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Embedded macOS QuickLook preview view — natively renders interactive PPT, PPTX, Keynote, Word, Excel, Pages, Numbers, SVG, PSD, Audio right inside the window!
private struct ProjectEmbeddedQuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? URL) != url {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}
