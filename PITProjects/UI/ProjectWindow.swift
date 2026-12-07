import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class WindowEventMonitors {
    var keyMonitor: Any?
    var magnifyMonitor: Any?
    var pinchAccumulator: CGFloat = 0
    var pinchStartColumnWidth: CGFloat = 0
    var pinchStartColumns: Int = 0
    var pinchBoardWidth: CGFloat = 0
    var pinchAnchorPoint: NSPoint?
    var pinchActive: Bool = false
    var settleGeneration: Int = 0
    var fileDropExitTask: Task<Void, Never>?
}

struct ProjectWindow: View {
    let library: ProjectLibrary
    let recorder: ProjectRecorder
    let voice: ProjectVoiceRecorder
    let shelf: DesktopShelfController
    let bridge: BrowserExtensionBridge

    @AppStorage("pit.studio.theme") private var themeRaw = StudioThemeMode.dark.rawValue
    @Environment(\.openWindow) private var openWindow
    @State private var windowReference = WindowReference()
    @State private var monitors = WindowEventMonitors()
    @State private var pinchState = BoardPinchState()
    @State private var zoomAnchor = BoardZoomAnchorBridge()
    @State private var editor: ProjectEditor?
    @State private var removingProject: PitProject?
    @State private var removingGroup: ProjectGroup?
    @State private var removingItems: [Item] = []
    @State private var importing = false
    @State private var fileDropTargeted = false
    @State private var stringDropTargetID: String?
    @State private var urlDropTargetID: String?
    @State private var showSidebar = true
    @State private var showAddPopover = false
    @State private var showShareManager = false
    @State private var showChromeExtension = false
    @State private var zoomCardWidth: CGFloat = BoardZoom.defaultWidth
    @State private var expandedIDs: Set<String> = []
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var themeMode: StudioThemeMode {
        StudioThemeMode(rawValue: themeRaw) ?? .dark
    }

    var body: some View {
        @Bindable var library = library

        HStack(spacing: 0) {
            // 1. True macOS Behind-Window Translucent Liquid Glass Sidebar
            if showSidebar {
                sidebar
                    .frame(width: ProjectAppearance.sidebarWidth)
                    .background {
                        ZStack {
                            VisualEffectSurface(material: .hudWindow, blendingMode: .behindWindow)
                            ProjectAppearance.sidebarVeil
                        }
                        .ignoresSafeArea()
                    }
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(ProjectAppearance.line)
                            .frame(width: 0.75)
                            .ignoresSafeArea()
                    }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            // 2. Full-Bleed Zero-Margin Immersive Wall + Floating Liquid Glass Capsules (Pezi / iOS 26–27!)
            ZStack(alignment: .top) {
                ProjectBoardView(
                    library: library,
                    zoomCardWidth: zoomCardWidth,
                    pinchState: pinchState,
                    zoomAnchor: zoomAnchor,
                    removeItems: { targets in
                        if !targets.isEmpty { removingItems = targets }
                    },
                    triggerImport: {
                        searchFocused = false
                        importing = true
                    },
                    triggerNewFolder: {
                        if let pid = library.scope.projectID {
                            expandedIDs.insert(pid)
                            if let gid = library.scope.groupID { expandedIDs.insert(gid) }
                            editor = .newFolder(projectID: pid, parentID: library.scope.groupID)
                        } else {
                            editor = .project(nil)
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                floatingLiquidBar
                    .padding(.top, 10)
                    .padding(.leading, showSidebar ? 12 : 78)
                    .padding(.trailing, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottomLeading) {
                selectionActionDock
                    .padding(.leading, 16)
                    .padding(.bottom, 18)
                    .animation(reduceMotion ? nil : Motion.easeOut150, value: library.selectedItemIDs.isEmpty)
            }
            .overlay(alignment: .bottomTrailing) {
                bottomRightCaptureDock
                    .padding(18)
            }
            .overlay { dropOverlay }
            .dropDestination(for: URL.self) { urls, _ in
                monitors.fileDropExitTask?.cancel()
                fileDropTargeted = false
                return library.importFiles(urls.filter(\.isFileURL))
            } isTargeted: { targeted in
                updateFileDropTargeted(targeted)
            }
        }
        .background { ProjectBackdrop() }
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(themeMode.colorScheme)
        .background(WindowReader(reference: windowReference))
        .overlay {
            if let activeDetail = library.detail {
                ProjectImmersionLightbox(item: activeDetail, library: library, voice: voice) {
                    withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                        library.detail = nil
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.975)))
                .zIndex(50)
            }
        }
        .animation(reduceMotion ? nil : Motion.easeOut200, value: library.detail?.id)
        .overlay(alignment: .bottom) {
            if voice.isActive && !shelf.isVisible {
                LiveVoiceRecorderBar(voice: voice)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : Motion.easeOut200, value: voice.isActive)
        .overlay(alignment: .bottom) { notice }
        .onAppear {
            for summary in library.projects where !summary.folders.isEmpty {
                expandedIDs.insert(summary.id)
            }
            library.startClipboardPolling()
            shelf.configureHotKeys { openWindow(id: "projects") }
            startMonitors()
        }
        .onDisappear {
            if !shelf.isVisible {
                library.stopClipboardPolling()
            }
            stopMonitors()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)) { _ in
            library.pollClipboard()
        }
        .onReceive(NotificationCenter.default.publisher(for: ItemStore.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            library.scheduleRefresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: PastePipeline.unsupportedNotification)
            .receive(on: DispatchQueue.main)) { notification in
            if let message = notification.object as? String { library.showNotice(message) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitOpenChromeExtensionSheet)
            .receive(on: DispatchQueue.main)) { _ in
            showChromeExtension = true
        }
        .task(id: library.notice) {
            guard let activeNotice = library.notice else { return }
            let duration: Double = activeNotice.actionURL != nil ? 4.8 : 2.8
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { library.dismissNotice() }
        }
        .sheet(item: $editor) {
            ProjectEditorSheet(editor: $0, library: library)
                .preferredColorScheme(themeMode.colorScheme)
        }
        .sheet(isPresented: $showShareManager) {
            ShareManagerSheet(library: library)
                .preferredColorScheme(themeMode.colorScheme)
        }
        .sheet(isPresented: $showChromeExtension) {
            ChromeExtensionSheet(bridge: bridge)
                .preferredColorScheme(themeMode.colorScheme)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.mediaTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): library.importFiles(urls)
            case .failure(let error): library.showNotice(error.localizedDescription)
            }
        }
        .alert("删除集合？", isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }),
               presenting: removingProject) { target in
            Button("取消", role: .cancel) {}
            Button("删除集合", role: .destructive) { library.deleteProject(target) }
        } message: { target in
            Text("「\(target.name)」及其中的所有文件夹与素材将被永久删除，且无法恢复。")
        }
        .alert("删除文件夹？", isPresented: Binding(get: { removingGroup != nil }, set: { if !$0 { removingGroup = nil } }),
               presenting: removingGroup) { group in
            Button("取消", role: .cancel) {}
            Button("删除文件夹", role: .destructive) { library.removeFolder(group) }
        } message: { group in
            Text("「\(group.name)」中的素材将移入该集合的「未分类」，子文件夹会保留并上移一级。")
        }
        .alert(
            removingItems.count > 1 ? "删除选中的 \(removingItems.count) 项素材？" : "删除这项素材？",
            isPresented: Binding(get: { !removingItems.isEmpty }, set: { if !$0 { removingItems = [] } })
        ) {
            Button("取消", role: .cancel) { removingItems = [] }
            Button(removingItems.count > 1 ? "删除 \(removingItems.count) 项" : "删除", role: .destructive) {
                let targets = removingItems
                removingItems = []
                library.removeItems(targets)
            }
        } message: {
            if removingItems.count > 1 {
                Text("这 \(removingItems.count) 项素材将被永久删除，且无法恢复。")
            }
        }
    }

    private static let mediaTypes: [UTType] = [
        .image, .movie, .video, .pdf, .commaSeparatedText, .tabSeparatedText,
        .spreadsheet, .presentation, .plainText, .json, .rtf, .zip, .audio
    ] + MediaProcessing.imageExtensions
        .union(MediaProcessing.videoExtensions)
        .union(MediaProcessing.documentExtensions)
        .sorted()
        .compactMap { UTType(filenameExtension: $0) }

    // MARK: - Disciplined Monochrome Translucent Sidebar (Full Drag & Drop!)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Minimal header aligned cleanly with macOS traffic lights
            HStack(spacing: 4) {
                Spacer()
                FloatingBarIconButton(symbol: "sidebar.left", help: "收起侧边栏") {
                    withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
                        showSidebar = false
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .padding(.top, 2)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    FolderTreeRow(
                        title: "全部",
                        icon: "square.grid.2x2",
                        count: library.allItemCount,
                        depth: 0,
                        showDisclosureSlot: false,
                        hasChildren: false,
                        isExpanded: false,
                        isSelected: library.scope == .all,
                        onToggleExpand: {},
                        onSelect: {
                            searchFocused = false
                            library.select(.all)
                        }
                    )

                    FolderTreeRow(
                        title: "未分类",
                        icon: "tray",
                        count: library.uncategorizedCount,
                        depth: 0,
                        showDisclosureSlot: false,
                        hasChildren: false,
                        isExpanded: false,
                        isSelected: library.scope == .uncategorized,
                        onToggleExpand: {},
                        onSelect: {
                            searchFocused = false
                            library.select(.uncategorized)
                        }
                    )

                    HStack {
                        Text("文件夹")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Button { editor = .project(nil) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("新建集合文件夹 (⌘N)")
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .padding(.top, 16)
                    .padding(.bottom, 4)

                    if library.projects.isEmpty {
                        Button { editor = .project(nil) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 13))
                                Text("新建第一个集合")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ProjectAppearance.pill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    } else {
                        ForEach(library.projects) { summary in
                            projectTreeNode(summary)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)

            sidebarFooter
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func projectTreeNode(_ summary: ProjectSummary) -> some View {
        let project = summary.project
        let rootChildren = library.childFolders(of: nil, in: project.id)
        let isExpanded = expandedIDs.contains(project.id)
        let isSelected = library.scope == .project(project.id)

        FolderTreeRow(
            title: project.name,
            icon: isSelected ? "folder.fill" : "folder",
            count: summary.itemCount,
            depth: 0,
            showDisclosureSlot: true,
            hasChildren: !rootChildren.isEmpty,
            isExpanded: isExpanded,
            isSelected: isSelected,
            dropHighlighted: stringDropTargetID == "project-\(project.id)" || urlDropTargetID == "project-\(project.id)",
            onToggleExpand: {
                withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                    toggleExpand(project.id)
                }
            },
            onSelect: {
                searchFocused = false
                library.select(.project(project.id))
                if !rootChildren.isEmpty {
                    expandedIDs.insert(project.id)
                }
            }
        )
        .dropDestination(for: String.self) { payloads, _ in
            stringDropTargetID = nil
            return handleStringDrop(payloads, toProjectID: project.id, parentID: nil)
        } isTargeted: { targeted in
            let key = "project-\(project.id)"
            stringDropTargetID = targeted ? key : (stringDropTargetID == key ? nil : stringDropTargetID)
        }
        .dropDestination(for: URL.self) { urls, _ in
            urlDropTargetID = nil
            return library.importFiles(urls.filter(\.isFileURL), intoProjectID: project.id, preferredGroupID: nil)
        } isTargeted: { targeted in
            let key = "project-\(project.id)"
            urlDropTargetID = targeted ? key : (urlDropTargetID == key ? nil : urlDropTargetID)
        }
        .contextMenu {
            Menu {
                ForEach(ShareExpiry.allCases) { expiry in
                    Button(expiry.title) {
                        library.shareProject(project, expiry: expiry)
                    }
                }
            } label: {
                Label("生成分享链接", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button("新建子文件夹…") {
                expandedIDs.insert(project.id)
                editor = .newFolder(projectID: project.id, parentID: nil)
            }
            Button("重命名集合…") { editor = .project(project) }
            Divider()
            Button("删除集合…", role: .destructive) { removingProject = project }
        }

        if isExpanded {
            ForEach(rootChildren) { child in
                subfolderTreeNode(child, depth: 1)
            }
        }
    }

    private func subfolderTreeNode(_ folder: ProjectGroup, depth: Int) -> AnyView {
        let children = library.childFolders(of: folder.id, in: folder.projectID)
        let isExpanded = expandedIDs.contains(folder.id)
        let isSelected = library.scope == .folder(projectID: folder.projectID, groupID: folder.id)
        let count = library.recursiveItemCount(for: folder)

        return AnyView(
            Group {
                FolderTreeRow(
                    title: folder.name,
                    icon: VaultIcons.folderIcon(for: folder, selected: isSelected),
                    count: count,
                    depth: depth,
                    showDisclosureSlot: true,
                    hasChildren: !children.isEmpty,
                    isExpanded: isExpanded,
                    isSelected: isSelected,
                    dropHighlighted: stringDropTargetID == "folder-\(folder.id)" || urlDropTargetID == "folder-\(folder.id)",
                    onToggleExpand: {
                        withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                            toggleExpand(folder.id)
                        }
                    },
                    onSelect: {
                        searchFocused = false
                        library.select(.folder(projectID: folder.projectID, groupID: folder.id))
                    }
                )
                .draggable("folder:\(folder.id)")
                .dropDestination(for: String.self) { payloads, _ in
                    stringDropTargetID = nil
                    return handleStringDrop(payloads, toProjectID: folder.projectID, parentID: folder.id)
                } isTargeted: { targeted in
                    let key = "folder-\(folder.id)"
                    stringDropTargetID = targeted ? key : (stringDropTargetID == key ? nil : stringDropTargetID)
                }
                .dropDestination(for: URL.self) { urls, _ in
                    urlDropTargetID = nil
                    return library.importFiles(urls.filter(\.isFileURL), intoProjectID: folder.projectID, preferredGroupID: folder.id)
                } isTargeted: { targeted in
                    let key = "folder-\(folder.id)"
                    urlDropTargetID = targeted ? key : (urlDropTargetID == key ? nil : urlDropTargetID)
                }
                .contextMenu {
                    Menu {
                        ForEach(ShareExpiry.allCases) { expiry in
                            Button(expiry.title) {
                                library.shareFolder(folder, expiry: expiry)
                            }
                        }
                    } label: {
                        Label("生成分享链接", systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button("新建子文件夹…") {
                        expandedIDs.insert(folder.id)
                        editor = .newFolder(projectID: folder.projectID, parentID: folder.id)
                    }
                    Button("编辑文件夹与规则…") { editor = .editFolder(folder) }
                    Divider()
                    Button("删除文件夹…", role: .destructive) { removingGroup = folder }
                }

                if isExpanded {
                    ForEach(children) { child in
                        subfolderTreeNode(child, depth: min(depth + 1, 5))
                    }
                }
            }
        )
    }

    @ViewBuilder
    private var sidebarFooter: some View {
        VStack(spacing: 6) {
            Button {
                showChromeExtension = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 11.5))
                        .foregroundStyle(bridge.isExtensionConnected ? Color.green : .secondary)
                    Text("Chrome 插件")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.86))
                    Spacer()
                    if bridge.isExtensionConnected {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 5.5, height: 5.5)
                            Text("已连接")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.green)
                        }
                    } else {
                        Text("安装")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(ProjectAppearance.selectionBlue)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(ProjectAppearance.pill, in: Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("安装 Chrome 快捷插件，在 X 点击书签自动存入 pit")

            HStack(spacing: 6) {
                if recorder.phase == .recording {
                    Button { recorder.stop() } label: {
                        HStack(spacing: 6) {
                            Circle().fill(.white).frame(width: 6, height: 6)
                            Text("停止录屏")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(ProjectAppearance.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                } else {
                    Button {
                        searchFocused = false
                        library.paste()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text("粘贴灵感")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.86))
                            Spacer()
                            Text("⌘V")
                                .font(.system(size: 10.5, weight: .medium).monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(ProjectAppearance.pill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("粘贴剪贴板中的图片、视频、链接或文本（⌘V）")
                }

                Button {
                    withAnimation(reduceMotion ? nil : Motion.easeOut200) {
                        themeRaw = themeMode.toggled.rawValue
                    }
                } label: {
                    Image(systemName: themeMode.toggleIcon)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(ProjectAppearance.pill, in: Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(themeMode.toggleHelp)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    // MARK: - Slim, Weightless Water-Glass Floating Capsules (Clean & Airy!)

    private var floatingLiquidBar: some View {
        @Bindable var library = library
        return HStack(spacing: 6) {
            // Capsule 1: Current Folder + Clean Monochrome Filter Trigger
            HStack(spacing: 2) {
                if !showSidebar {
                    FloatingBarIconButton(symbol: "sidebar.left", help: "展开侧边栏") {
                        withAnimation(reduceMotion ? nil : Motion.uiSpringFast) {
                            showSidebar = true
                        }
                    }
                    capsuleDivider
                }

                Text(library.currentTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.leading, 9)
                    .padding(.trailing, 5)

                capsuleDivider

                Menu {
                    Section("按类型筛选") {
                        ForEach([ItemType?.none, .some(.image), .some(.video), .some(.link), .some(.text)], id: \.self) { option in
                            Button {
                                withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                                    library.type = option
                                }
                            } label: {
                                HStack {
                                    Label("\(VaultIcons.typeLabel(for: option))（\(library.typeCount(option))）",
                                          systemImage: VaultIcons.typeIcon(for: option))
                                    if library.type == option {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }

                    if !library.scopedTagCounts.isEmpty {
                        Divider()
                        Section("按标签筛选") {
                            if library.activeTag != nil {
                                Button("全部标签") {
                                    withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                                        library.activeTag = nil
                                    }
                                }
                            }
                            ForEach(library.scopedTagCounts, id: \.name) { entry in
                                Button {
                                    withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                                        library.activeTag = (library.activeTag == entry.name) ? nil : entry.name
                                    }
                                } label: {
                                    HStack {
                                        Label("#\(VaultIcons.displayTag(entry.name))（\(entry.count)）", systemImage: "tag")
                                        if library.activeTag == entry.name {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    Button {
                        library.startIntelligenceBackfill(force: true)
                    } label: {
                        Label("重新识别全部 OCR 与标签", systemImage: "sparkles")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: (library.type == nil && library.activeTag == nil) ? "line.3.horizontal.decrease" : (library.activeTag != nil ? "tag.fill" : VaultIcons.typeIcon(for: library.type)))
                            .font(.system(size: 11.5, weight: .regular))
                        if let activeTag = library.activeTag {
                            Text("#\(VaultIcons.displayTag(activeTag))")
                                .font(.system(size: 11.5, weight: .medium))
                        } else if let activeType = library.type {
                            Text(VaultIcons.typeLabel(for: activeType))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .foregroundStyle((library.type == nil && library.activeTag == nil) ? Color.primary.opacity(0.75) : Color.primary)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background((library.type == nil && library.activeTag == nil) ? .clear : ProjectAppearance.pillHover, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.primary)
                .fixedSize()
                .focusEffectDisabled()
                .help("按素材类型或智能标签筛选")

                if library.activeTag != nil {
                    Button {
                        withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                            library.activeTag = nil
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 4)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("清除标签筛选")
                }
            }
            .padding(.horizontal, 3)
            .frame(height: 30)
            .projectGlass(radius: 15)

            if let prog = library.indexingProgress {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                    Text("识别 \(prog.done)/\(prog.total)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .projectGlass(radius: 15)
                .transition(.opacity)
            }

            if let shareProg = library.sharingProgress {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                    Text("上传分享 \(shareProg.done)/\(shareProg.total)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .projectGlass(radius: 15)
                .transition(.opacity)
            }

            // Capsule 2: Slim Zoom (- / +) Pill
            let boardW = zoomAnchor.currentBoardWidth
            let currentColumns = BoardZoom.resolvedLayout(containerWidth: boardW, targetWidth: zoomCardWidth).columns
            let maxColumns = BoardZoom.maxAllowedColumns(for: boardW)
            HStack(spacing: 1) {
                FloatingBarIconButton(
                    symbol: "minus",
                    help: "缩小卡片（更多列 ⌘- 或双指捏合）",
                    disabled: currentColumns >= maxColumns
                ) {
                    stepZoom(by: -1)
                }
                FloatingBarIconButton(
                    symbol: "plus",
                    help: "放大卡片（更大预览 ⌘+ 或双指展开）",
                    disabled: currentColumns <= 1
                ) {
                    stepZoom(by: 1)
                }
            }
            .padding(.horizontal, 3)
            .frame(height: 30)
            .projectGlass(radius: 15)

            Spacer(minLength: 8)

            // Capsule 2.8: Desktop Quick-Stash Shelf Toggle Orb (⌥⇧P)
            Button {
                shelf.toggle()
            } label: {
                Image(systemName: shelf.isVisible ? "pip.exit" : "pip.enter")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(shelf.isVisible ? ProjectAppearance.selectionBlue : Color.primary.opacity(0.84))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .projectGlass(radius: 15)
            .help(shelf.isVisible ? "隐藏桌面快捷悬浮窗 (⌥⇧P)" : "打开桌面快捷悬浮窗（随时拖入/粘贴 ⌥⇧P）")

            // Capsule 2.9: Voice Memo Input Orb (Original Audio + Smart Transcript, ⌥⇧R)
            let voiceActive = voice.isActive
            Button {
                searchFocused = false
                voice.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: voiceActive ? "stop.fill" : "mic")
                        .font(.system(size: voiceActive ? 10 : 12.5, weight: .regular))
                        .foregroundStyle(voiceActive ? .white : Color.primary.opacity(0.84))
                    if voiceActive {
                        Text(VoiceTextFormatter.formatDuration(voice.elapsed))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, voiceActive ? 10 : 0)
                .frame(minWidth: 30)
                .frame(height: 30)
                .background {
                    if voiceActive {
                        Capsule().fill(ProjectAppearance.ink)
                    }
                }
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(voice.phase == .preparing || voice.phase == .finishing)
            .projectGlass(radius: 15)
            .help(voiceActive ? "停止录音并保存原声 + 整理文字" : "语音输入（保留原音频 + 整理文字 ⌥⇧R）")

            // Capsule 3: Slim Record Orb
            let recording = recorder.phase == .recording
            Button {
                searchFocused = false
                if recording {
                    recorder.stop()
                } else if let target = library.ensureCaptureTarget() {
                    recorder.chooseSource(in: target.project)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: recording ? "stop.circle.fill" : "record.circle")
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(recording ? .white : Color.primary.opacity(0.84))
                    if recording {
                        Text("停止")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, recording ? 10 : 0)
                .frame(minWidth: 30)
                .frame(height: 30)
                .background {
                    if recording {
                        Capsule().fill(ProjectAppearance.ink)
                    }
                }
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(recorder.phase != .idle && recorder.phase != .recording)
            .projectGlass(radius: 15)
            .help(recording ? "停止并保存录屏" : "录制窗口或屏幕")

            // Capsule 4: Slim Water-Glass Search Pill
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.primary.opacity(0.65))
                TextField("Search", text: $library.search)
                    .focused($searchFocused)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .accessibilityLabel("搜索灵感")
                    .onExitCommand {
                        library.search = ""
                        searchFocused = false
                    }
                if !library.search.isEmpty {
                    Button { library.search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
            .padding(.horizontal, 10)
            .frame(width: searchFocused || !library.search.isEmpty ? 200 : 148, height: 30)
            .projectGlass(radius: 15)
            .animation(reduceMotion ? nil : Motion.easeOut150, value: searchFocused)
        }
    }

    private var capsuleDivider: some View {
        Rectangle()
            .fill(ProjectAppearance.line)
            .frame(width: 0.75, height: 12)
            .padding(.horizontal, 2)
    }

    // MARK: - Bottom-Left Liquid Glass Multi-Selection Action Dock

    @ViewBuilder
    private var selectionActionDock: some View {
        let targets = library.selectedItemList
        if !targets.isEmpty {
            let count = targets.count
            let allSelected = count >= library.selectedItems.count && !library.selectedItems.isEmpty
            let deletable = targets.filter { $0.status != .pending }

            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .frame(height: 19)
                        .background(ProjectAppearance.selectionBlue, in: Capsule())
                    Text("已选")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .padding(.leading, 6)
                .padding(.trailing, 2)

                if !allSelected {
                    Button {
                        library.selectAll()
                    } label: {
                        Text("全选")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.84))
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(ProjectAppearance.pill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("全选当前视图 (⌘A)")
                }

                capsuleDivider

                if !library.projects.isEmpty {
                    Menu {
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
                                        dockMoveSubmenu(folder, targets: targets)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 11.5, weight: .regular))
                            Text("移动")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.primary.opacity(0.88))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .tint(.primary)
                    .fixedSize()
                    .focusEffectDisabled()
                    .help("将选中素材移动到文件夹")
                }

                FloatingBarIconButton(symbol: "doc.on.doc", help: "复制选中素材 (⌘C)") {
                    library.copyItems(targets)
                }

                Menu {
                    ForEach(ShareExpiry.allCases) { expiry in
                        Button(expiry.title) {
                            library.shareItems(targets, expiry: expiry)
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

                if let primary = library.primarySelectedItem {
                    FloatingBarIconButton(symbol: "eye", help: "打开预览 (Space)") {
                        library.open(primary)
                    }
                }

                if !deletable.isEmpty {
                    FloatingBarIconButton(symbol: "trash", help: "删除选中素材 (⌫)", tint: ProjectAppearance.ink) {
                        removingItems = deletable
                    }
                }

                capsuleDivider

                FloatingBarIconButton(symbol: "xmark", help: "取消选择 (Esc)") {
                    library.clearSelection()
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 32)
            .projectGlass(radius: 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func dockMoveSubmenu(_ folder: ProjectGroup, targets: [Item]) -> AnyView {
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
                    dockMoveSubmenu(child, targets: targets)
                }
            }
        )
    }

    // MARK: - Bottom-Right Live Clipboard Dock + Clean Floating `+` Popover

    private var bottomRightCaptureDock: some View {
        HStack(alignment: .center, spacing: 8) {
            if let clip = library.clipboardPreview {
                clipboardDockCard(clip)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            floatingAddOrb
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.88), value: library.clipboardPreview != nil)
    }

    private func clipboardDockCard(_ content: PastePipeline.ClipboardContent) -> some View {
        let media = library.clipboardMedia
        let info = clipboardMeta(for: content, media: media)
        let targetName: String = {
            if library.scope.projectID != nil { return library.currentTitle }
            return library.projects.first?.project.name ?? "灵感收集"
        }()

        return HStack(spacing: 10) {
            // Rich visual preview: real photo / video frame / webpage OG cover / site logo / crisp branded badge
            clipboardVisualPreview(content: content, media: media, fallbackIcon: info.icon)

            // Clickable summary — single tap stashes immediately into current folder
            Button {
                searchFocused = false
                library.paste()
            } label: {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(info.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if let badge = info.badge {
                            Text(badge)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
                        }
                        Text("存入「\(targetName)」")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                }
                .frame(maxWidth: 204, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()

            // Quick 1-click stash button (crisp native Apple System Blue capsule, zero shadow)
            Button {
                searchFocused = false
                library.paste()
            } label: {
                Text("存入")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(ProjectAppearance.selectionBlue, in: Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("立即存入「\(targetName)」(⌘V)")

            // Quick destination folder picker
            if !library.projects.isEmpty {
                Menu {
                    ForEach(library.projects) { summary in
                        let subFolders = summary.folders
                        if subFolders.isEmpty {
                            Button {
                                _ = library.paste(intoProjectID: summary.project.id, preferredGroupID: nil)
                            } label: {
                                Label(summary.project.name, systemImage: "folder")
                            }
                        } else {
                            Menu(summary.project.name) {
                                Button("根目录（自动分类）") {
                                    _ = library.paste(intoProjectID: summary.project.id, preferredGroupID: nil)
                                }
                                Divider()
                                ForEach(subFolders) { folder in
                                    Button(folder.name) {
                                        _ = library.paste(intoProjectID: summary.project.id, preferredGroupID: folder.id)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(width: 26, height: 26)
                        .background(ProjectAppearance.pill, in: Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                .focusEffectDisabled()
                .help("选择放入指定文件夹")
            }

            // Dismiss button
            Button {
                library.dismissClipboardPreview()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("忽略当前剪贴板内容")
        }
        .padding(.leading, 7)
        .padding(.trailing, 9)
        .frame(height: 48)
        .projectGlass(radius: 24)
        .draggable("clipboard:current")
    }

    @ViewBuilder
    private func clipboardVisualPreview(
        content: PastePipeline.ClipboardContent,
        media: ProjectLibrary.ClipboardRichMedia?,
        fallbackIcon: String
    ) -> some View {
        // Exact Apple HIG concentric radius: outer capsule R=24 minus 7pt inset -> inner R=17 (34x34 circle/squircle)
        let corner: CGFloat = 17
        ZStack {
            if let thumb = media?.thumbnail {
                Image(nsImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipped()
                    .overlay(alignment: .bottomTrailing) {
                        if media?.isVideo == true {
                            Image(systemName: "play.fill")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.black.opacity(0.65), in: Circle())
                                .padding(2.5)
                        } else if media?.host != nil {
                            Image(systemName: "link")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.black.opacity(0.65), in: Circle())
                                .padding(2.5)
                        }
                    }
                    .transition(.opacity)
            } else if let favicon = media?.favicon {
                // Crisp page logo on clean soft backing
                ProjectAppearance.paper
                Image(nsImage: favicon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .transition(.opacity)
            } else if let host = media?.host {
                // Branded site monogram while fetching or when site has no logo/OG image
                let brand = siteBrand(for: host)
                brand.color.opacity(0.22)
                Text(brand.glyph)
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(brand.color)
                if media?.loading == true {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(3)
                }
            } else {
                ProjectAppearance.pill
                Image(systemName: fallbackIcon)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.84))
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(ProjectAppearance.line, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .animation(reduceMotion ? nil : Motion.easeOut200, value: media?.thumbnail != nil)
        .animation(reduceMotion ? nil : Motion.easeOut200, value: media?.favicon != nil)
    }

    private func siteBrand(for host: String) -> (glyph: String, color: Color, label: String) {
        let lower = host.lowercased()
        if lower.contains("xhslink") || lower.contains("xiaohongshu") {
            return ("红", Color(hex: "#FF2442") ?? .red, "小红书")
        }
        if lower == "x.com" || lower.hasSuffix(".x.com") || lower.contains("twitter.com") {
            return ("𝕏", Color.primary, "X")
        }
        if lower.contains("bilibili") || lower.contains("b23.tv") {
            return ("B", Color(hex: "#00A1D6") ?? .cyan, "B站")
        }
        if lower.contains("figma.com") {
            return ("F", Color(hex: "#A259FF") ?? .purple, "Figma")
        }
        if lower.contains("github.com") {
            return ("G", Color.primary, "GitHub")
        }
        if lower.contains("dribbble.com") {
            return ("D", Color(hex: "#EA4C89") ?? .pink, "Dribbble")
        }
        if lower.contains("youtube.com") || lower.contains("youtu.be") {
            return ("▶", Color(hex: "#FF0000") ?? .red, "YouTube")
        }
        let letter = String(lower.prefix(1)).uppercased()
        return (letter.isEmpty ? "W" : letter, Palette.color(for: lower), host)
    }

    private func clipboardMeta(
        for content: PastePipeline.ClipboardContent,
        media: ProjectLibrary.ClipboardRichMedia?
    ) -> (icon: String, title: String, badge: String?) {
        switch content {
        case .image(let img):
            let w = Int(img.size.width)
            let h = Int(img.size.height)
            return ("photo", "剪贴板图片", w > 0 ? "\(w)×\(h)" : nil)
        case .imageFile(let name):
            return ("photo", name, "图片")
        case .videoFile(let name):
            return ("play.rectangle", name, "视频")
        case .documentFile(let name, let ext):
            let style = VaultIcons.documentStyle(for: ext)
            return (style.icon, name, style.badge)
        case .link(let url):
            let host = media?.host ?? url.host ?? "链接"
            let brand = siteBrand(for: host)
            let title = (media?.title?.isEmpty == false) ? media!.title! : host
            return ("link", title, brand.label)
        case .text(let string):
            let first = string.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? string
            let cleaned = first.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let host = media?.host {
                let brand = siteBrand(for: host)
                let title = (media?.title?.isEmpty == false) ? media!.title! : (cleaned.isEmpty ? host : cleaned)
                return ("link", String(title.prefix(40)), brand.label)
            }
            return ("doc.text", String((cleaned.isEmpty ? first : cleaned).prefix(40)), "\(string.count)字")
        }
    }

    private var floatingAddOrb: some View {
        Button {
            showAddPopover.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15.5, weight: .regular))
                .foregroundStyle(Color.primary)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .projectGlass(radius: 20)
        .help("添加素材或文件夹")
        .popover(isPresented: $showAddPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                popoverActionRow("导入本地文件…", icon: "folder.badge.plus") {
                    showAddPopover = false
                    searchFocused = false
                    importing = true
                }
                popoverActionRow(voice.isRecording ? "停止并保存语音灵感" : "语音输入（原声 + 文字）",
                                 icon: voice.isRecording ? "stop.circle.fill" : "mic") {
                    showAddPopover = false
                    searchFocused = false
                    voice.toggle()
                }
                popoverActionRow(shelf.isVisible ? "隐藏桌面快捷悬浮窗" : "打开桌面快捷悬浮窗",
                                 icon: shelf.isVisible ? "pip.exit" : "pip.enter") {
                    showAddPopover = false
                    shelf.toggle()
                }
                popoverActionRow(recorder.phase == .recording ? "停止录屏" : "录制屏幕 / 窗口",
                                 icon: recorder.phase == .recording ? "stop.circle.fill" : "record.circle") {
                    showAddPopover = false
                    searchFocused = false
                    if recorder.phase == .recording {
                        recorder.stop()
                    } else if let target = library.ensureCaptureTarget() {
                        recorder.chooseSource(in: target.project)
                    }
                }
                popoverActionRow("从剪贴板重新读取", icon: "doc.on.clipboard") {
                    showAddPopover = false
                    library.pollClipboard(force: true)
                    if library.clipboardPreview == nil {
                        library.showNotice("剪贴板暂无可收集的图片、视频、链接或文本")
                    }
                }

                popoverActionRow("分享链接与设置…", icon: "link.badge.plus") {
                    showAddPopover = false
                    showShareManager = true
                }
                popoverActionRow(
                    bridge.isExtensionConnected ? "Chrome 插件（已连接）…" : "安装 Chrome 插件…",
                    icon: "puzzlepiece.extension"
                ) {
                    showAddPopover = false
                    showChromeExtension = true
                }

                Rectangle()
                    .fill(ProjectAppearance.line)
                    .frame(height: 0.75)
                    .padding(.vertical, 4)

                popoverActionRow("新建集合…", icon: "folder") {
                    showAddPopover = false
                    editor = .project(nil)
                }

                if let pid = library.scope.projectID {
                    popoverActionRow("新建子文件夹…", icon: "folder.badge.plus") {
                        showAddPopover = false
                        expandedIDs.insert(pid)
                        if let gid = library.scope.groupID { expandedIDs.insert(gid) }
                        editor = .newFolder(projectID: pid, parentID: library.scope.groupID)
                    }
                }
            }
            .padding(6)
            .frame(width: 196)
            .preferredColorScheme(themeMode.colorScheme)
        }
    }

    private func popoverActionRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(PopoverRowButtonStyle())
        .focusEffectDisabled()
    }

    // MARK: - Zero-Flicker Apple-Native Drop Perimeter & Notice Toast

    private func updateFileDropTargeted(_ targeted: Bool) {
        monitors.fileDropExitTask?.cancel()
        if targeted {
            if !fileDropTargeted {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    fileDropTargeted = true
                }
            }
        } else {
            // Absorb transient false->true blips as the cursor crosses subviews/tiles during drag
            monitors.fileDropExitTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    fileDropTargeted = false
                }
            }
        }
    }

    @ViewBuilder
    private var dropOverlay: some View {
        if fileDropTargeted {
            ZStack(alignment: .bottom) {
                ProjectAppearance.selectionBlue.opacity(0.05)

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ProjectAppearance.selectionBlue.opacity(0.90), lineWidth: 2.5)
                    .padding(6)

                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ProjectAppearance.selectionBlue)
                    Text("松开即可收入「\(library.currentTitle)」")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(Color(red: 0.10, green: 0.10, blue: 0.13).opacity(0.88), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                .padding(.bottom, 26)
            }
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var notice: some View {
        if let notice = library.notice {
            HStack(spacing: 8) {
                Circle()
                    .fill(notice.actionURL != nil ? ProjectAppearance.selectionBlue : Color.primary.opacity(0.8))
                    .frame(width: 6, height: 6)
                Text(notice.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                if let actionURL = notice.actionURL {
                    Button {
                        NSWorkspace.shared.open(actionURL)
                        library.dismissNotice()
                    } label: {
                        Text(notice.actionTitle ?? "打开")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .frame(height: 22)
                            .background(ProjectAppearance.selectionBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, notice.actionURL != nil ? 8 : 16)
            .padding(.vertical, notice.actionURL != nil ? 6 : 9)
            .projectGlass(radius: 99)
            .padding(.bottom, 20)
            .allowsHitTesting(notice.actionURL != nil)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - Unified Drag-and-Drop Dispatch (Items AND Folders!)

    private func handleStringDrop(_ payloads: [String], toProjectID projectID: String, parentID: String?) -> Bool {
        var handled = false
        for payload in payloads {
            if payload == "clipboard:current" {
                if library.paste(intoProjectID: projectID, preferredGroupID: parentID) {
                    handled = true
                }
            } else if payload.hasPrefix("folder:") {
                let folderID = String(payload.dropFirst("folder:".count))
                if library.moveFolder(id: folderID, toProjectID: projectID, parentID: parentID) {
                    expandedIDs.insert(projectID)
                    if let parentID { expandedIDs.insert(parentID) }
                    handled = true
                }
            } else if payload.hasPrefix("items:") {
                let rawIDs = String(payload.dropFirst("items:".count))
                    .split(separator: ",")
                    .map(String.init)
                let matched = rawIDs.compactMap { id in library.board.items.first(where: { $0.id == id }) }
                if !matched.isEmpty {
                    if let parentID {
                        if library.moveItems(matched, toGroupID: parentID) { handled = true }
                    } else {
                        if library.moveItems(matched, toProjectID: projectID) { handled = true }
                    }
                }
            } else {
                let itemID = payload.hasPrefix("item:") ? String(payload.dropFirst("item:".count)) : payload
                if let item = library.board.items.first(where: { $0.id == itemID }) {
                    if let parentID {
                        if library.move(item, toGroupID: parentID) { handled = true }
                    } else {
                        if library.move(item, toProjectID: projectID) { handled = true }
                    }
                }
            }
        }
        return handled
    }

    private func toggleExpand(_ id: String) {
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
    }

    // MARK: - Keyboard Shortcuts

    private func startMonitors() {
        if monitors.keyMonitor == nil {
            monitors.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard let window = windowReference.window, event.window === window, window.attachedSheet == nil
                else { return event }

                // Lightbox keyboard navigation (Esc / Space to close, Left / Right arrows to flip items)
                if let activeDetail = library.detail {
                    if event.keyCode == 53 || (event.keyCode == 49 && !(window.firstResponder is NSTextView)) {
                        withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                            library.detail = nil
                        }
                        return nil
                    }
                    if event.keyCode == 123 || event.keyCode == 124 {
                        let list = library.selectedItems
                        if let idx = list.firstIndex(where: { $0.id == activeDetail.id }) {
                            let nextIdx = event.keyCode == 123 ? idx - 1 : idx + 1
                            if list.indices.contains(nextIdx) {
                                withAnimation(reduceMotion ? nil : Motion.easeOut150) {
                                    library.detail = list[nextIdx]
                                }
                                return nil
                            }
                        }
                    }
                    return event
                }

                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let isEditingText = window.firstResponder is NSTextView

                // Board selection keyboard controls (Esc, Space/Return preview, Backspace/Delete, Arrows)
                if !isEditingText {
                    if event.keyCode == 53 && !library.selectedItemIDs.isEmpty {
                        library.clearSelection()
                        return nil
                    }
                    if (event.keyCode == 49 || event.keyCode == 36), flags.isEmpty,
                       let primary = library.primarySelectedItem {
                        library.open(primary)
                        return nil
                    }
                    if (event.keyCode == 51 || event.keyCode == 117),
                       (flags.isEmpty || flags == .command),
                       !library.selectedItemIDs.isEmpty {
                        let deletable = library.selectedItemList.filter { $0.status != .pending }
                        if !deletable.isEmpty {
                            removingItems = deletable
                            return nil
                        }
                    }
                    if (event.keyCode == 123 || event.keyCode == 124),
                       (flags.isEmpty || flags == .shift) {
                        let delta = event.keyCode == 123 ? -1 : 1
                        library.moveSelection(by: delta, extend: flags.contains(.shift))
                        return nil
                    }
                }

                guard flags == .command,
                      let key = event.charactersIgnoringModifiers?.lowercased()
                else { return event }

                switch key {
                case "a":
                    guard !isEditingText else { return event }
                    library.selectAll()
                    return nil
                case "c":
                    guard !isEditingText, !library.selectedItemIDs.isEmpty else { return event }
                    library.copyItems(library.selectedItemList)
                    return nil
                case "v":
                    guard !isEditingText else { return event }
                    return library.paste() ? nil : event
                case "f":
                    searchFocused = true
                    return nil
                case "n":
                    editor = .project(nil)
                    return nil
                case "=", "+":
                    stepZoom(by: 1)
                    return nil
                case "-":
                    stepZoom(by: -1)
                    return nil
                default:
                    return event
                }
            }
        }

        if monitors.magnifyMonitor == nil {
            monitors.magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { event in
                guard let window = windowReference.window,
                      event.window === window,
                      window.attachedSheet == nil,
                      library.detail == nil
                else { return event }

                switch event.phase {
                case .began:
                    beginPinch(at: event.locationInWindow)
                case .changed:
                    if !monitors.pinchActive {
                        beginPinch(at: event.locationInWindow)
                    }
                    let delta = event.magnification
                    guard abs(delta) >= 0.0004 else { return nil }
                    monitors.pinchAccumulator += delta
                    // Ignore microscopic resting-finger tremor at gesture onset
                    guard abs(monitors.pinchAccumulator) >= 0.004 else { return nil }

                    let boardW = max(1, monitors.pinchBoardWidth)
                    let startColW = max(1, monitors.pinchStartColumnWidth)
                    let maxCols = BoardZoom.maxAllowedColumns(for: boardW)
                    let minColW = BoardZoom.columnWidth(for: maxCols, containerWidth: boardW)
                    let maxColW = BoardZoom.columnWidth(for: 1, containerWidth: boardW)
                    let minScale = minColW / startColW
                    let maxScale = maxColW / startColW

                    // True continuous 120fps optical lens zoom around cursor — zero mid-pinch detents or reflows!
                    let rawScale = exp(monitors.pinchAccumulator)
                    let clampedLogical = BoardZoom.rubberBand(rawScale, min: minScale, max: maxScale)
                    // Keep visual lens comfortable on extreme multi-level sweeps (never a tiny postage stamp or over-blurred blowup)
                    let visualScale = BoardZoom.rubberBand(clampedLogical, min: max(minScale, 0.56), max: min(maxScale, 2.35))
                    pinchState.previewScale = visualScale

                case .ended, .cancelled:
                    guard monitors.pinchActive else { return nil }
                    monitors.pinchActive = false
                    let trueScale = exp(monitors.pinchAccumulator)
                    monitors.pinchAccumulator = 0

                    let finalVisualScale = pinchState.previewScale
                    let boardW = max(1, monitors.pinchBoardWidth)
                    let startColW = max(1, monitors.pinchStartColumnWidth)
                    let startCols = max(1, monitors.pinchStartColumns)
                    let maxCols = BoardZoom.maxAllowedColumns(for: boardW)
                    let minColW = BoardZoom.columnWidth(for: maxCols, containerWidth: boardW)
                    let maxColW = BoardZoom.columnWidth(for: 1, containerWidth: boardW)

                    let desiredWidth = min(maxColW, max(minColW, startColW * trueScale))
                    let visualWidth = startColW * finalVisualScale
                    var targetCols = BoardZoom.resolvedLayout(containerWidth: boardW, targetWidth: desiredWidth).columns

                    // Respect intentional subtle micro-pinches (>= 9% scale) without snapping back,
                    // while letting tiny accidental finger tremors (< 4%) settle calmly in place.
                    if targetCols == startCols {
                        if trueScale >= 1.09 && startCols > 1 {
                            targetCols = startCols - 1
                        } else if trueScale <= 0.92 && startCols < maxCols {
                            targetCols = startCols + 1
                        }
                    }

                    monitors.settleGeneration &+= 1
                    let gen = monitors.settleGeneration

                    if targetCols == startCols {
                        zoomAnchor.pendingAnchor = nil
                        withAnimation(reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.20)) {
                            pinchState.previewScale = 1.0
                        }
                    } else {
                        let targetWidth = BoardZoom.columnWidth(for: targetCols, containerWidth: boardW)
                        if zoomAnchor.pendingAnchor == nil {
                            zoomAnchor.captureBeforeZoom(at: monitors.pinchAnchorPoint)
                        }
                        commitZoomWithCrossDissolve(
                            targetWidth: targetWidth,
                            visualWidth: visualWidth,
                            fromScale: finalVisualScale,
                            generation: gen
                        )
                    }
                default:
                    break
                }
                return nil
            }
        }
    }

    private func beginPinch(at location: NSPoint) {
        HoverVideoCoordinator.shared.stopAll()
        zoomAnchor.clearTransitionGhost()
        monitors.settleGeneration &+= 1
        monitors.pinchActive = true
        monitors.pinchAccumulator = 0

        let boardW = zoomAnchor.currentBoardWidth
        let startLayout = BoardZoom.resolvedLayout(containerWidth: boardW, targetWidth: zoomCardWidth)
        monitors.pinchBoardWidth = boardW
        monitors.pinchStartColumnWidth = startLayout.columnWidth
        monitors.pinchStartColumns = startLayout.columns
        monitors.pinchAnchorPoint = location

        // Lock cursor anchor ONCE at gesture start — never mutate mid-pinch so there is zero lateral jitter!
        zoomAnchor.captureBeforeZoom(at: location)
        zoomAnchor.updatePinchAnchor(at: location)

        if abs(pinchState.previewScale - 1.0) > 0.001 {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                pinchState.previewScale = 1.0
            }
        }
    }

    private func commitZoomWithCrossDissolve(
        targetWidth: CGFloat,
        visualWidth: CGFloat,
        fromScale: CGFloat,
        generation gen: Int
    ) {
        if reduceMotion {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                zoomCardWidth = targetWidth
                pinchState.previewScale = 1.0
            }
            return
        }

        let ratio = visualWidth / max(1, targetWidth)
        let incomingStartScale = min(1.07, max(0.93, ratio))
        let ghostDrift: CGFloat = ratio < 1.0
            ? min(1.07, max(1.02, 1.0 / incomingStartScale))
            : max(0.93, min(0.98, 1.0 / incomingStartScale))
        let ghostEndScale = fromScale * ghostDrift

        // 1. Freeze the exact on-screen scaled viewport on top (opacity = 1) so 0 pixels jump on finger lift!
        zoomAnchor.captureTransitionGhost(scale: fromScale, anchor: pinchState.anchor)

        // 2. Behind the opaque curtain, swap column layout & stage the incoming wall's cohesive glide scale.
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            zoomCardWidth = targetWidth
            pinchState.previewScale = incomingStartScale
        }

        // 3. After 1 layout pass (~22ms), NSScrollView has resized & locked scrollToY invisibly behind the curtain.
        //    Now dissolve like a cinema focus-rack: outgoing ghost fades + softly defocuses while new wall glides to 1.0!
        let duration = 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.022) {
            guard monitors.settleGeneration == gen else { return }
            zoomAnchor.animateGhostDissolve(toScale: ghostEndScale, duration: duration)
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)) {
                pinchState.previewScale = 1.0
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.022 + duration + 0.03) {
            guard monitors.settleGeneration == gen else { return }
            zoomAnchor.clearTransitionGhost()
        }
    }

    private func stepZoom(by delta: Int, at windowPoint: NSPoint? = nil) {
        let boardW = zoomAnchor.currentBoardWidth
        let current = BoardZoom.resolvedLayout(containerWidth: boardW, targetWidth: zoomCardWidth)
        let maxCols = BoardZoom.maxAllowedColumns(for: boardW)
        // Zooming IN (+1) decreases columns by 1; zooming OUT (-1) increases columns by 1
        let targetCols = max(1, min(maxCols, current.columns - delta))
        guard targetCols != current.columns else { return }

        HoverVideoCoordinator.shared.stopAll()
        zoomAnchor.clearTransitionGhost()
        monitors.settleGeneration &+= 1
        let gen = monitors.settleGeneration

        let targetWidth = BoardZoom.columnWidth(for: targetCols, containerWidth: boardW)
        zoomAnchor.captureBeforeZoom(at: windowPoint)
        zoomAnchor.updatePinchAnchor(at: windowPoint)

        commitZoomWithCrossDissolve(
            targetWidth: targetWidth,
            visualWidth: current.columnWidth,
            fromScale: 1.0,
            generation: gen
        )
    }

    private func stopMonitors() {
        monitors.fileDropExitTask?.cancel()
        monitors.fileDropExitTask = nil
        if let keyMonitor = monitors.keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let magnifyMonitor = monitors.magnifyMonitor { NSEvent.removeMonitor(magnifyMonitor) }
        monitors.keyMonitor = nil
        monitors.magnifyMonitor = nil
        monitors.pinchAccumulator = 0
        monitors.pinchActive = false
        monitors.settleGeneration &+= 1
        zoomAnchor.clearTransitionGhost()
        pinchState.previewScale = 1.0
    }
}

private struct PopoverRowButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                hovering ? ProjectAppearance.pillHover : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .opacity(configuration.isPressed ? 0.72 : 1)
            .onHover { hovering = $0 }
    }
}

@MainActor
private final class WindowReference {
    weak var window: NSWindow?
}

private struct WindowReader: NSViewRepresentable {
    let reference: WindowReference

    func makeNSView(context: Context) -> View {
        let view = View()
        view.reference = reference
        return view
    }

    func updateNSView(_ nsView: View, context: Context) {}

    final class View: NSView {
        var reference: WindowReference?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
            if let window {
                window.isOpaque = false
                window.backgroundColor = .clear
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
                window.isMovableByWindowBackground = false
                window.acceptsMouseMovedEvents = true
            }
        }
    }
}
