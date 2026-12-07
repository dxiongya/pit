import AppKit
import AVFoundation
import Observation
import os

enum LibraryScope: Hashable {
    case all
    case uncategorized
    case project(String)
    case folder(projectID: String, groupID: String)

    var projectID: String? {
        switch self {
        case .all, .uncategorized: nil
        case .project(let id): id
        case .folder(let projectID, _): projectID
        }
    }

    var groupID: String? {
        switch self {
        case .folder(_, let groupID): groupID
        default: nil
        }
    }
}

@MainActor
@Observable
final class ProjectLibrary {
    let store: ProjectStore
    let intelligence: ProjectIntelligenceService
    private let pipeline: PastePipeline

    private(set) var projects: [ProjectSummary] = []
    private(set) var allItemCount = 0
    private(set) var uncategorizedCount = 0
    private(set) var scope: LibraryScope = .all
    private(set) var board = ProjectBoard()

    var search = "" { didSet { scheduleSearchRefresh() } }
    var type: ItemType? { didSet { rebuildVisibleItems(); pruneSelection() } }
    var activeTag: String? { didSet { rebuildVisibleItems(); pruneSelection() } }
    var detail: Item?
    var selectedItemIDs: Set<String> = []
    var selectionAnchorID: String?
    private(set) var notice: Notice?
    private(set) var indexingProgress: (done: Int, total: Int)?
    private(set) var sharingProgress: (done: Int, total: Int)?
    private(set) var shareHistory: [ShareRecord] = ProjectShareConfig.loadHistory()
    private(set) var scopedTagCounts: [(name: String, count: Int)] = []

    // Pre-indexed O(1) lookup tables (rebuilt only on refreshProjects / refreshBoard)
    @ObservationIgnored private var groupByID: [String: ProjectGroup] = [:]
    @ObservationIgnored private var projectByID: [String: PitProject] = [:]
    @ObservationIgnored private var folderLabelByGroupID: [String: String] = [:]
    @ObservationIgnored private var linkMediaByID: [String: LinkMediaSummary] = [:]
    @ObservationIgnored private var linkVideoURLByID: [String: URL] = [:]
    @ObservationIgnored private var tagsByItemID: [String: [String]] = [:]
    @ObservationIgnored private var typeCountByType: [ItemType: Int] = [:]
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var refreshCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var backfillTask: Task<Void, Never>?
    private(set) var cachedScopedItems: [Item] = []
    private(set) var cachedVisibleItems: [Item] = []
    private(set) var itemsRevision: Int = 0

    // Live clipboard quick-stash preview
    private(set) var clipboardPreview: PastePipeline.ClipboardContent?
    private(set) var clipboardMedia: ClipboardRichMedia?
    @ObservationIgnored private var clipboardFetchTask: Task<Void, Never>?
    @ObservationIgnored private var clipboardPollTimer: Timer?
    @ObservationIgnored private var lastObservedChangeCount = -1
    @ObservationIgnored private var dismissedChangeCount = -1

    struct ClipboardRichMedia {
        var thumbnail: NSImage?
        var favicon: NSImage?
        var title: String?
        var host: String?
        var isVideo: Bool = false
        var loading: Bool = false
    }

    struct Notice: Equatable {
        let id = UUID()
        let message: String
        var actionTitle: String? = nil
        var actionURL: URL? = nil
    }

    init(store: ProjectStore) {
        self.store = store
        let intel = ProjectIntelligenceService(store: store)
        self.intelligence = intel
        pipeline = PastePipeline(store: store.items, ai: intel,
                                 directories: store.directories) { itemID, page, metadata in
            if let preview = ProjectLinkReader.preview(from: page, metadata: metadata) {
                try? store.saveLinkPreview(preview, for: itemID)
            }
        }
        refresh()
        // Quietly backfill OCR, summaries, and labels for existing items after startup settles
        startIntelligenceBackfill(force: false, initialDelaySeconds: 1.0)
    }

    // MARK: - Derived State

    var activeProject: PitProject? {
        guard let pid = scope.projectID else { return nil }
        return projectByID[pid]
    }

    var activeFolder: ProjectGroup? {
        guard let gid = scope.groupID else { return nil }
        return groupByID[gid]
    }

    var allGroups: [ProjectGroup] {
        projects.flatMap(\.groups)
    }

    var currentTitle: String {
        switch scope {
        case .all: "全部灵感"
        case .uncategorized: "未分类"
        case .project: activeProject?.name ?? "集合"
        case .folder: activeFolder?.name ?? "文件夹"
        }
    }

    /// Breadcrumb trail for the current folder selection.
    var folderPath: [ProjectGroup] {
        guard let folder = activeFolder else { return [] }
        var chain: [ProjectGroup] = [folder]
        var cursor = folder
        var visited: Set<String> = [folder.id]
        while let parentID = cursor.parentID,
              !visited.contains(parentID),
              let parent = groupByID[parentID] {
            chain.insert(parent, at: 0)
            visited.insert(parentID)
            cursor = parent
        }
        return chain
    }

    func childFolders(of parentID: String?, in projectID: String) -> [ProjectGroup] {
        guard let summary = projects.first(where: { $0.id == projectID }) else { return [] }
        return summary.folders.filter { $0.parentID == parentID }
    }

    /// All descendant folder IDs including the folder itself (for recursive viewing & counts).
    func subtreeGroupIDs(for rootGroupID: String, in groups: [ProjectGroup]) -> Set<String> {
        var result: Set<String> = [rootGroupID]
        var queue = [rootGroupID]
        while let current = queue.popLast() {
            for child in groups where child.parentID == current && !result.contains(child.id) {
                result.insert(child.id)
                queue.append(child.id)
            }
        }
        return result
    }

    func recursiveItemCount(for group: ProjectGroup) -> Int {
        guard let summary = projects.first(where: { $0.id == group.projectID }) else { return group.itemCount }
        let ids = subtreeGroupIDs(for: group.id, in: summary.groups)
        return summary.groups.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.itemCount }
    }

    var scopedItems: [Item] { cachedScopedItems }

    var selectedItems: [Item] { cachedVisibleItems }

    func typeCount(_ itemType: ItemType?) -> Int {
        guard let itemType else { return cachedScopedItems.count }
        return typeCountByType[itemType] ?? 0
    }

    func group(for item: Item) -> ProjectGroup? {
        guard let cid = item.collectionID else { return nil }
        return groupByID[cid]
    }

    func project(for item: Item) -> PitProject? {
        guard let group = group(for: item) else { return nil }
        return projectByID[group.projectID]
    }

    func folderLabel(for item: Item) -> String? {
        guard let cid = item.collectionID else { return nil }
        return folderLabelByGroupID[cid]
    }

    func linkMedia(for item: Item) -> LinkMediaSummary? {
        guard item.type == .link else { return nil }
        return linkMediaByID[item.id]
    }

    /// Resolves a playable video URL for hover-to-auto-play (local video file or cached X/XHS link MP4).
    func hoverVideoURL(for item: Item) -> URL? {
        if item.type == .video {
            return item.fileURL
        }
        if item.type == .link, linkMediaByID[item.id]?.hasVideo == true {
            if let cached = linkVideoURLByID[item.id] {
                return cached
            }
            if let preview = try? store.linkPreview(for: item.id),
               let videoAtt = preview.attachments.first(where: { $0.kind == .video }) {
                linkVideoURLByID[item.id] = videoAtt.url
                return videoAtt.url
            }
        }
        return nil
    }

    func tags(for item: Item) -> [String] {
        tagsByItemID[item.id] ?? []
    }

    func addTag(_ rawName: String, to item: Item) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try store.items.addTag(trimmed, for: item.id, source: .user)
            refresh()
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    func removeTag(_ name: String, from item: Item) {
        do {
            try store.items.removeTag(name, for: item.id)
            refresh()
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    func reanalyze(_ item: Item) {
        let intel = intelligence
        let itemID = item.id
        showNotice("正在重新识别文字并生成总结与标签…")
        Task.detached(priority: .userInitiated) {
            await intel.enrich(itemID: itemID, force: true)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.refresh()
                if self.detail?.id == itemID, let updated = try? self.store.items.item(id: itemID) {
                    self.detail = updated
                }
                self.showNotice("已完成文字识别与标签整理")
            }
        }
    }

    func startIntelligenceBackfill(force: Bool = false, initialDelaySeconds: Double = 0) {
        backfillTask?.cancel()
        let intel = intelligence
        let onProgress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if total == 0 || done >= total {
                    self.indexingProgress = nil
                    if total > 0 && force {
                        self.showNotice("已完成全部 \(total) 项素材的 OCR 与标签补全")
                    }
                } else {
                    self.indexingProgress = (done, total)
                }
            }
        }
        backfillTask = Task.detached(priority: .utility) {
            if initialDelaySeconds > 0 {
                try? await Task.sleep(for: .seconds(initialDelaySeconds))
            }
            guard !Task.isCancelled else { return }
            await intel.backfillUnenrichedItems(force: force, onProgress: onProgress)
        }
    }

    // MARK: - Navigation & Multi-Selection

    func select(_ newScope: LibraryScope) {
        scope = newScope
        detail = nil
        clearSelection()
        refreshBoard()
    }

    var selectedItemList: [Item] {
        guard !selectedItemIDs.isEmpty else { return [] }
        return selectedItems.filter { selectedItemIDs.contains($0.id) }
    }

    var primarySelectedItem: Item? {
        if let anchor = selectionAnchorID,
           selectedItemIDs.contains(anchor),
           let item = selectedItems.first(where: { $0.id == anchor }) {
            return item
        }
        return selectedItemList.first
    }

    /// Resolves right-click targets just like Finder/Eagle:
    /// right-clicking a selected item acts on the whole selection; right-clicking an unselected item acts on that item alone.
    func contextTargets(for item: Item) -> [Item] {
        if selectedItemIDs.contains(item.id) {
            let list = selectedItemList
            return list.isEmpty ? [item] : list
        }
        return [item]
    }

    func selectOnly(_ item: Item) {
        selectedItemIDs = [item.id]
        selectionAnchorID = item.id
    }

    func toggleSelection(_ item: Item) {
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
            if selectionAnchorID == item.id {
                selectionAnchorID = selectedItemList.first?.id
            }
        } else {
            selectedItemIDs.insert(item.id)
            selectionAnchorID = item.id
        }
    }

    func selectRange(to item: Item) {
        let visible = selectedItems
        guard let targetIdx = visible.firstIndex(where: { $0.id == item.id }) else { return }
        guard let anchorID = selectionAnchorID,
              let anchorIdx = visible.firstIndex(where: { $0.id == anchorID }) else {
            selectOnly(item)
            return
        }
        let lower = min(anchorIdx, targetIdx)
        let upper = max(anchorIdx, targetIdx)
        selectedItemIDs = Set(visible[lower...upper].map(\.id))
    }

    func setSelection(_ ids: Set<String>, anchor: String? = nil) {
        selectedItemIDs = ids
        if let anchor {
            selectionAnchorID = anchor
        } else if let current = selectionAnchorID, !ids.contains(current) {
            selectionAnchorID = selectedItemList.first?.id
        } else if selectionAnchorID == nil {
            selectionAnchorID = selectedItemList.first?.id
        }
    }

    func selectAll() {
        let visible = selectedItems
        selectedItemIDs = Set(visible.map(\.id))
        selectionAnchorID = visible.first?.id
    }

    func clearSelection() {
        selectedItemIDs.removeAll()
        selectionAnchorID = nil
    }

    func moveSelection(by delta: Int, extend: Bool = false) {
        let visible = selectedItems
        guard !visible.isEmpty else { return }
        let currentIdx: Int
        if let anchor = selectionAnchorID, let idx = visible.firstIndex(where: { $0.id == anchor }) {
            currentIdx = idx
        } else if let first = selectedItemList.first, let idx = visible.firstIndex(where: { $0.id == first.id }) {
            currentIdx = idx
        } else {
            selectOnly(delta >= 0 ? visible[0] : visible[visible.count - 1])
            return
        }
        let nextIdx = max(0, min(visible.count - 1, currentIdx + delta))
        let target = visible[nextIdx]
        if extend {
            selectedItemIDs.insert(target.id)
            selectionAnchorID = target.id
        } else {
            selectOnly(target)
        }
    }

    private func pruneSelection() {
        guard !selectedItemIDs.isEmpty else { return }
        let validIDs = Set(selectedItems.map(\.id))
        selectedItemIDs.formIntersection(validIDs)
        if let anchor = selectionAnchorID, !selectedItemIDs.contains(anchor) {
            selectionAnchorID = selectedItemList.first?.id
        }
    }

    // MARK: - Collections & Folders CRUD

    @discardableResult
    func createProject(name: String) throws -> PitProject {
        let created = try store.createProject(name: name)
        refreshProjects()
        select(.project(created.id))
        return created
    }

    func renameProject(id: String, name: String) throws {
        try store.renameProject(id: id, name: name)
        refresh()
    }

    func deleteProject(_ target: PitProject) {
        do {
            try store.deleteProject(id: target.id)
            if scope.projectID == target.id {
                scope = .all
            }
            refresh()
            showNotice("已删除集合「\(target.name)」")
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    @discardableResult
    func saveFolder(id: String?, projectID: String, parentID: String?,
                    name: String, keywords: String, type: AllowedType, color: String) throws -> String {
        let savedID = try store.saveGroup(id: id, projectID: projectID, parentID: parentID,
                                          name: name, keywords: keywords, type: type, color: color)
        refresh()
        return savedID
    }

    func removeFolder(_ group: ProjectGroup) {
        do {
            try store.removeGroup(id: group.id, projectID: group.projectID)
            if scope.groupID == group.id {
                if let parentID = group.parentID {
                    scope = .folder(projectID: group.projectID, groupID: parentID)
                } else {
                    scope = .project(group.projectID)
                }
            }
            refresh()
            showNotice("文件夹已删除，素材已移入「未分类」")
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    @discardableResult
    func moveFolder(id: String, toProjectID projectID: String, parentID: String?) -> Bool {
        do {
            let folderName = allGroups.first { $0.id == id }?.name ?? "文件夹"
            try store.moveFolder(id: id, toProjectID: projectID, parentID: parentID)
            if scope.groupID == id {
                scope = .folder(projectID: projectID, groupID: id)
            }
            refresh()
            let destName: String = if let parentID, let parent = allGroups.first(where: { $0.id == parentID }) {
                parent.name
            } else {
                projects.first { $0.id == projectID }?.project.name ?? "集合"
            }
            showNotice("已将「\(folderName)」移入「\(destName)」")
            return true
        } catch {
            showNotice(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func importFiles(_ urls: [URL], intoProjectID projectID: String, preferredGroupID: String?) -> Bool {
        guard let project = projects.first(where: { $0.id == projectID })?.project else { return false }
        let files = urls.compactMap { importFile($0, into: project, preferredGroupID: preferredGroupID).destination }
        if files.count == 1, let destination = files.first {
            didAdd(to: destination)
        } else if !files.isEmpty {
            refresh()
            showNotice("已收入 \(files.count) 项素材")
        }
        return !files.isEmpty
    }

    // MARK: - Item Actions

    @discardableResult
    func move(_ item: Item, toGroupID groupID: String) -> Bool {
        moveItems([item], toGroupID: groupID)
    }

    @discardableResult
    func move(_ item: Item, toProjectID projectID: String) -> Bool {
        moveItems([item], toProjectID: projectID)
    }

    @discardableResult
    func moveItems(_ items: [Item], toGroupID groupID: String) -> Bool {
        let ids = items.filter { $0.collectionID != groupID }.map(\.id)
        guard !ids.isEmpty else { return false }
        do {
            let result = try store.moveItems(ids: ids, toGroupID: groupID)
            guard result.movedCount > 0 else { return false }
            refresh()
            showNotice(result.movedCount == 1
                       ? "已移入「\(result.destination.name)」"
                       : "已将 \(result.movedCount) 项移入「\(result.destination.name)」")
            return true
        } catch {
            showNotice(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func moveItems(_ items: [Item], toProjectID projectID: String) -> Bool {
        let ids = items.map(\.id)
        guard !ids.isEmpty else { return false }
        do {
            let projectName = projectByID[projectID]?.name ?? "集合"
            let movedCount = try store.moveItems(ids: ids, toProjectID: projectID)
            guard movedCount > 0 else { return false }
            refresh()
            showNotice(movedCount == 1
                       ? "已移入「\(projectName)」"
                       : "已将 \(movedCount) 项移入「\(projectName)」")
            return true
        } catch {
            showNotice(error.localizedDescription)
            return false
        }
    }

    func open(_ item: Item) {
        guard item.status != .failed else {
            showNotice("资源未能写入，请重新导入")
            return
        }
        HoverVideoCoordinator.shared.stopAll()
        switch item.type {
        case .link:
            if item.contentText.flatMap(PastePipeline.singleLineHTTPURL) != nil {
                detail = item
            }
        case .image, .video:
            if item.fileURL != nil || item.thumbURL != nil {
                detail = item
            }
        case .text:
            detail = item
        }
    }

    func quickLook(_ item: Item) {
        guard let fileURL = item.fileURL else { return }
        QuickLookController.shared.open(fileURL)
    }

    func revealInFinder(_ item: Item) {
        revealItemsInFinder([item])
    }

    func revealItemsInFinder(_ items: [Item]) {
        let urls = items.compactMap(\.fileURL)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func openLinksInBrowser(_ items: [Item]) {
        let urls = items.compactMap { $0.type == .link ? $0.contentText.flatMap(PastePipeline.singleLineHTTPURL) : nil }
        for url in urls.prefix(10) {
            NSWorkspace.shared.open(url)
        }
    }

    func copy(_ item: Item) {
        copyItems([item])
    }

    func copyItems(_ items: [Item]) {
        guard !items.isEmpty else { return }
        if items.count == 1, let item = items.first {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            switch item.type {
            case .link:
                if let url = item.contentText {
                    pasteboard.setString(url, forType: .string)
                    showNotice("已复制链接")
                }
            case .text:
                if item.isVoiceMemo, let url = item.fileURL, let text = item.contentText, !text.isEmpty {
                    pasteboard.writeObjects([text as NSString, url as NSURL])
                    showNotice("已复制语音文字与原音频")
                } else if let url = item.fileURL {
                    pasteboard.writeObjects([url as NSURL])
                    showNotice("已复制文件")
                } else if let text = item.contentText {
                    pasteboard.setString(text, forType: .string)
                    showNotice("已复制文本")
                }
            case .image:
                if let url = item.fileURL, let image = NSImage(contentsOf: url) {
                    pasteboard.writeObjects([image, url as NSURL])
                    showNotice("已复制图片")
                } else if let url = item.fileURL {
                    pasteboard.writeObjects([url as NSURL])
                    showNotice("已复制图片文件")
                }
            case .video:
                if let url = item.fileURL {
                    pasteboard.writeObjects([url as NSURL])
                    showNotice("已复制视频文件")
                }
            }
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let fileURLs = items.compactMap { $0.fileURL as NSURL? }
        let textLines = items.compactMap { item -> String? in
            if item.type == .link || item.type == .text { return item.contentText }
            return nil
        }
        var objects: [any NSPasteboardWriting] = fileURLs
        if !textLines.isEmpty {
            objects.append(textLines.joined(separator: "\n") as NSString)
        }
        if !objects.isEmpty {
            pasteboard.writeObjects(objects)
            showNotice("已复制 \(items.count) 项素材")
        }
    }

    func remove(_ item: Item) {
        removeItems([item])
    }

    func removeItems(_ items: [Item]) {
        let removable = items.filter { $0.status != .pending }
        guard !removable.isEmpty else { return }
        do {
            let ids = removable.map(\.id)
            var pathsToEvict: [String] = []
            pathsToEvict.reserveCapacity(removable.count * 2)
            for item in removable {
                if detail?.id == item.id { detail = nil }
                selectedItemIDs.remove(item.id)
                if let thumb = item.thumbPath { pathsToEvict.append(thumb) }
                if let file = item.filePath { pathsToEvict.append(file) }
            }
            try store.items.deleteItems(ids: ids)
            ProjectMediaCache.shared.evict(paths: pathsToEvict, itemIDs: ids)
            refresh()
            showNotice(removable.count == 1 ? "已删除素材" : "已删除 \(removable.count) 项素材")
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    // MARK: - Paste, Import & Screen Recording

    /// Resolves the target project & optional explicit folder for pasting/importing.
    /// Creates a default collection automatically if the library is completely empty.
    func ensureCaptureTarget() -> (project: PitProject, preferredGroupID: String?)? {
        if let active = activeProject {
            return (active, scope.groupID)
        }
        if let first = projects.first?.project {
            return (first, nil)
        }
        if let created = try? store.createProject(name: "灵感收集") {
            refreshProjects()
            return (created, nil)
        }
        return nil
    }

    @discardableResult
    func paste(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let target = ensureCaptureTarget() else { return false }
        return paste(from: pasteboard, intoProjectID: target.project.id, preferredGroupID: target.preferredGroupID)
    }

    @discardableResult
    func paste(from pasteboard: NSPasteboard = .general, intoProjectID projectID: String, preferredGroupID: String?) -> Bool {
        // Intercept pure URLs and rich share-text links (e.g. Xiaohongshu / X / Bilibili share copies)
        // so they are always ingested as rich `.link` cards with Safari-grade OG/XHS/X parsing!
        if pasteboard.data(forType: .png) == nil,
           pasteboard.data(forType: .tiff) == nil,
           (pasteboard.readObjects(forClasses: [NSURL.self],
                                   options: [.urlReadingFileURLsOnly: true]) as? [URL])?.isEmpty != false,
           let rawText = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawText.isEmpty,
           let extractedURL = Self.extractShareLinkURL(from: rawText) {
            return ingestRichLink(url: extractedURL, rawShareText: rawText,
                                  intoProjectID: projectID, preferredGroupID: preferredGroupID,
                                  pasteboard: pasteboard)
        }

        var destination: ProjectGroup?
        let success = pipeline.ingestFromPasteboard(pasteboard) {
            destination = try self.store.add($0, to: projectID, preferredGroupID: preferredGroupID)
        }
        if success {
            dismissedChangeCount = pasteboard.changeCount
            lastObservedChangeCount = pasteboard.changeCount
            clipboardFetchTask?.cancel()
            clipboardPreview = nil
            clipboardMedia = nil
        }
        if let destination { didAdd(to: destination) }
        return success
    }

    /// Ingests a captured tweet or webpage from the local pit Chrome extension with deduplication,
    /// immediate DOM-extracted rich preview, cover download, and background syndication/OCR enrichment.
    func ingestBrowserCapture(
        _ payload: BrowserCapturePayload,
        intoProjectID: String?,
        preferredGroupID: String?
    ) -> BrowserCaptureOutcome {
        let rawURLString = payload.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedURL = URL(string: rawURLString),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return BrowserCaptureOutcome(state: .failed, destination: "", summary: "无效链接", itemID: nil)
        }

        let canonicalURL = XPostReader.publicPostURL(parsedURL) ?? parsedURL
        let xPostID = XPostReader.postID(for: canonicalURL)
        let xhsNoteID = Self.extractXHSNoteID(from: canonicalURL)

        let targetProjectID: String
        let targetGroupID: String?
        if let intoProjectID, projectByID[intoProjectID] != nil {
            targetProjectID = intoProjectID
            targetGroupID = preferredGroupID
        } else if let target = ensureCaptureTarget() {
            targetProjectID = target.project.id
            targetGroupID = target.preferredGroupID
        } else {
            return BrowserCaptureOutcome(state: .failed, destination: "", summary: "无法确定目标集合", itemID: nil)
        }

        let fallbackDestName = targetGroupID.flatMap { groupByID[$0]?.name }
            ?? projectByID[targetProjectID]?.name
            ?? currentTitle

        // Deduplicate by X status ID, Xiaohongshu note ID, or exact canonical URL
        if let existing = store.findExistingLink(
            canonicalURL: canonicalURL.absoluteString,
            xPostID: xPostID,
            xhsNoteID: xhsNoteID
        ) {
            let existingDest = existing.collectionID.flatMap { folderLabelByGroupID[$0] } ?? fallbackDestName
            return BrowserCaptureOutcome(
                state: .duplicate,
                destination: existingDest,
                summary: payload.title ?? payload.handle ?? canonicalURL.host ?? "链接",
                itemID: existing.id
            )
        }

        let now = Date().timeIntervalSince1970
        let cleanText = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanAuthor = payload.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanHandle = payload.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanTitle = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let initialTitle: String = {
            if !cleanTitle.isEmpty { return String(cleanTitle.prefix(88)) }
            if !cleanText.isEmpty {
                let firstLine = cleanText.components(separatedBy: .newlines).first ?? cleanText
                return String(firstLine.prefix(88))
            }
            if !cleanAuthor.isEmpty { return cleanAuthor }
            return Self.cleanHost(canonicalURL) ?? canonicalURL.absoluteString
        }()

        let initialSummary: String? = {
            if !cleanText.isEmpty { return cleanText }
            let byline = [cleanAuthor, cleanHandle].filter { !$0.isEmpty }.joined(separator: " ")
            return byline.isEmpty ? nil : byline
        }()

        let item = Item(
            id: UUID().uuidString,
            type: .link,
            contentText: canonicalURL.absoluteString,
            filePath: nil,
            thumbPath: nil,
            sourceURL: canonicalURL.absoluteString,
            title: initialTitle,
            summary: initialSummary,
            collectionID: nil,
            status: .done,
            createdAt: now,
            updatedAt: now
        )

        do {
            let destination = try store.add(item, to: targetProjectID, preferredGroupID: targetGroupID)
            let destLabel = destination.isInbox
                ? (projectByID[destination.projectID]?.name ?? destination.name)
                : destination.name

            // Immediately persist DOM-extracted preview so images/text/author render even if X syndication is rate-limited
            let domImageURLs = (payload.images ?? []).compactMap { URL(string: $0) }
            let domPosterURL = payload.poster.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            var domAttachments: [ProjectLinkPreview.Attachment] = domImageURLs.map {
                ProjectLinkPreview.Attachment(kind: .image, url: $0, poster: nil)
            }
            if payload.hasVideo == true, domAttachments.isEmpty, let domPosterURL {
                domAttachments.append(ProjectLinkPreview.Attachment(kind: .image, url: domPosterURL, poster: domPosterURL))
            }
            let isXHS = (payload.source == "xhs_share") || XHSReader.isXHSHost(canonicalURL)
            let domPreview: ProjectLinkPreview? = (!cleanText.isEmpty || !domAttachments.isEmpty || !cleanAuthor.isEmpty)
                ? ProjectLinkPreview(
                    title: (isXHS || cleanText.isEmpty) ? initialTitle : nil,
                    author: cleanAuthor.isEmpty ? nil : cleanAuthor,
                    handle: cleanHandle.isEmpty ? nil : cleanHandle,
                    text: cleanText.isEmpty ? nil : cleanText,
                    source: canonicalURL,
                    attachments: domAttachments,
                    links: []
                )
                : nil

            if let domPreview {
                try? store.saveLinkPreview(domPreview, for: item.id)
            }

            refresh()
            showNotice("已通过 Chrome 存入「\(destLabel)」")

            let storeRef = store
            let intelRef = intelligence
            let itemID = item.id
            let immediateCover = domImageURLs.first ?? domPosterURL

            Task.detached(priority: .userInitiated) {
                // 1. Download DOM cover immediately for snappy masonry card display
                var hasThumb = false
                if let immediateCover {
                    let thumbURL = storeRef.directories.thumbs.appending(path: "\(itemID).jpg")
                    if await Self.downloadBrowserImage(immediateCover, to: thumbURL) {
                        hasThumb = true
                        try? storeRef.items.updateItem(id: itemID) {
                            $0.thumbPath = thumbURL.path
                        }
                    }
                }

                // 2. Fetch full syndication/OG preview (upgrades video MP4 streams & extra media) without losing DOM data
                if let fetched = try? await ProjectLinkReader.read(canonicalURL) {
                    let mergedPreview = ProjectLinkPreview(
                        title: fetched.title ?? domPreview?.title,
                        author: fetched.author ?? domPreview?.author,
                        handle: fetched.handle ?? domPreview?.handle,
                        text: (fetched.text?.isEmpty == false) ? fetched.text : domPreview?.text,
                        source: fetched.source,
                        attachments: fetched.attachments.isEmpty ? (domPreview?.attachments ?? []) : fetched.attachments,
                        links: fetched.links,
                        quoted: fetched.quoted
                    )
                    try? storeRef.saveLinkPreview(mergedPreview, for: itemID)

                    if !hasThumb,
                       let coverCandidate = mergedPreview.attachments.first?.poster
                        ?? mergedPreview.attachments.first(where: { $0.kind == .image })?.url {
                        let thumbURL = storeRef.directories.thumbs.appending(path: "\(itemID).jpg")
                        if await Self.downloadBrowserImage(coverCandidate, to: thumbURL) {
                            try? storeRef.items.updateItem(id: itemID) {
                                $0.thumbPath = thumbURL.path
                            }
                        }
                    }

                    try? storeRef.items.updateItem(id: itemID) {
                        if let t = mergedPreview.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, ($0.title ?? "").isEmpty {
                            $0.title = t
                        }
                        if let s = mergedPreview.text?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, ($0.summary ?? "").isEmpty {
                            $0.summary = s
                        }
                        $0.status = .done
                    }
                }

                // 3. Run Vision OCR + Smart Summary + Auto-Labels
                await intelRef.enrich(itemID: itemID)
            }

            return BrowserCaptureOutcome(
                state: .saved,
                destination: destLabel,
                summary: initialTitle,
                itemID: item.id
            )
        } catch {
            return BrowserCaptureOutcome(
                state: .failed,
                destination: fallbackDestName,
                summary: error.localizedDescription,
                itemID: nil
            )
        }
    }

    private nonisolated static func extractXHSNoteID(from url: URL) -> String? {
        guard XHSReader.isXHSHost(url) else { return nil }
        let path = url.path
        guard let regex = try? NSRegularExpression(
            pattern: #"/(?:explore|discovery/item|user/profile/[^/]+)/([a-fA-F0-9]{20,32})"#,
            options: []
        ) else { return nil }
        let ns = path as NSString
        guard let match = regex.firstMatch(in: path, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private func ingestRichLink(url: URL, rawShareText: String,
                                intoProjectID projectID: String, preferredGroupID: String?,
                                pasteboard: NSPasteboard) -> Bool {
        let now = Date().timeIntervalSince1970
        let caption = rawShareText
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "Copy and open rednote to view the note", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "复制后打开小红书查看笔记！", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let initialTitle = caption.isEmpty ? (Self.cleanHost(url) ?? url.absoluteString) : String(caption.prefix(80))
        let item = Item(
            id: UUID().uuidString,
            type: .link,
            contentText: url.absoluteString,
            filePath: nil,
            thumbPath: nil,
            sourceURL: url.absoluteString,
            title: initialTitle,
            summary: caption.isEmpty ? nil : caption,
            collectionID: nil,
            status: .pending,
            createdAt: now,
            updatedAt: now
        )

        do {
            let destination = try store.add(item, to: projectID, preferredGroupID: preferredGroupID)
            dismissedChangeCount = pasteboard.changeCount
            lastObservedChangeCount = pasteboard.changeCount
            clipboardFetchTask?.cancel()
            clipboardPreview = nil
            clipboardMedia = nil
            didAdd(to: destination)

            let storeRef = store
            let intelRef = intelligence
            let itemID = item.id
            Task.detached(priority: .userInitiated) {
                await Self.enrichRichLink(itemID: itemID, url: url, fallbackTitle: initialTitle, store: storeRef)
                await intelRef.enrich(itemID: itemID)
            }
            return true
        } catch {
            showNotice(error.localizedDescription)
            return false
        }
    }

    private nonisolated static func enrichRichLink(itemID: String, url: URL, fallbackTitle: String, store: ProjectStore) async {
        do {
            let preview = try await ProjectLinkReader.read(url)
            try? store.saveLinkPreview(preview, for: itemID)

            var thumbPath: String?
            let coverCandidate = preview.attachments.first?.poster ?? preview.attachments.first(where: { $0.kind == .image })?.url
            if let coverCandidate {
                let thumbURL = store.directories.thumbs.appending(path: "\(itemID).jpg")
                if await downloadBrowserImage(coverCandidate, to: thumbURL) {
                    thumbPath = thumbURL.path
                }
            }

            let resolvedTitle = preview.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedSummary = preview.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            try store.items.updateItem(id: itemID) {
                if let resolvedTitle, !resolvedTitle.isEmpty {
                    $0.title = resolvedTitle
                } else if ($0.title ?? "").isEmpty {
                    $0.title = fallbackTitle
                }
                if let resolvedSummary, !resolvedSummary.isEmpty {
                    $0.summary = resolvedSummary
                }
                if let thumbPath {
                    $0.thumbPath = thumbPath
                }
                $0.contentText = preview.source.absoluteString
                $0.sourceURL = preview.source.absoluteString
                $0.status = .done
            }
        } catch {
            try? store.items.updateItem(id: itemID) {
                if ($0.title ?? "").isEmpty { $0.title = fallbackTitle }
                $0.status = .done
            }
        }
    }

    private nonisolated static func downloadBrowserImage(_ url: URL, to dest: URL) async -> Bool {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        if let host = url.host, host.contains("xhscdn") {
            req.setValue("https://www.xiaohongshu.com/", forHTTPHeaderField: "Referer")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              NSImage(data: data) != nil else { return false }
        return (try? data.write(to: dest, options: .atomic)) != nil
    }

    private nonisolated static func extractShareLinkURL(from text: String) -> URL? {
        if let direct = PastePipeline.singleLineHTTPURL(text) { return direct }
        guard let url = firstHTTPURL(in: text) else { return nil }
        // Treat Xiaohongshu / X / Bilibili share copies or concise share snippets (< 280 chars) as rich links!
        if XHSReader.isXHSHost(url) || XPostReader.postID(for: url) != nil || text.count <= 280 {
            return url
        }
        return nil
    }

    @ObservationIgnored var keepClipboardPollingInBackground = false

    func startClipboardPolling() {
        pollClipboard()
        guard clipboardPollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, NSApp.isActive || self.keepClipboardPollingInBackground else { return }
                self.pollClipboard()
            }
        }
        timer.tolerance = 0.5
        clipboardPollTimer = timer
    }

    func stopClipboardPolling() {
        clipboardPollTimer?.invalidate()
        clipboardPollTimer = nil
    }

    /// Lightweight check for new clipboard content; only inspects pasteboard when `changeCount` advances.
    func pollClipboard(force: Bool = false) {
        let pb = NSPasteboard.general
        let count = pb.changeCount
        if !force && count == lastObservedChangeCount { return }
        lastObservedChangeCount = count
        if !force && count == dismissedChangeCount {
            clipboardFetchTask?.cancel()
            clipboardPreview = nil
            clipboardMedia = nil
            return
        }
        clipboardFetchTask?.cancel()
        let peeked = pipeline.peekPasteboard()
        clipboardPreview = peeked
        guard let peeked else {
            clipboardMedia = nil
            return
        }

        let fileURL = (pb.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first
        resolveClipboardMedia(for: peeked, fileURL: fileURL, changeCount: count)
    }

    func dismissClipboardPreview() {
        dismissedChangeCount = NSPasteboard.general.changeCount
        lastObservedChangeCount = dismissedChangeCount
        clipboardFetchTask?.cancel()
        clipboardPreview = nil
        clipboardMedia = nil
    }

    private func resolveClipboardMedia(for content: PastePipeline.ClipboardContent, fileURL: URL?, changeCount: Int) {
        switch content {
        case .image(let img):
            clipboardMedia = ClipboardRichMedia(thumbnail: img)
        case .imageFile:
            clipboardMedia = ClipboardRichMedia(loading: true)
            guard let fileURL else { return }
            clipboardFetchTask = Task {
                let loaded = await Task.detached(priority: .utility) {
                    MediaProcessing.downsampledImage(at: fileURL, maxPixelSize: 128)?.image
                }.value
                guard !Task.isCancelled, lastObservedChangeCount == changeCount else { return }
                clipboardMedia = ClipboardRichMedia(thumbnail: loaded)
            }
        case .videoFile:
            clipboardMedia = ClipboardRichMedia(isVideo: true, loading: true)
            guard let fileURL else { return }
            clipboardFetchTask = Task {
                let frame = await Self.extractVideoFrame(at: fileURL)
                guard !Task.isCancelled, lastObservedChangeCount == changeCount else { return }
                clipboardMedia = ClipboardRichMedia(thumbnail: frame, isVideo: true)
            }
        case .documentFile:
            clipboardMedia = ClipboardRichMedia(loading: true)
            guard let fileURL else {
                clipboardMedia = nil
                return
            }
            clipboardFetchTask = Task {
                let data = await MediaProcessing.quickLookThumbnailPNG(for: fileURL, maxEdge: 160)
                let thumb = data.flatMap(NSImage.init(data:))
                guard !Task.isCancelled, lastObservedChangeCount == changeCount else { return }
                clipboardMedia = thumb.map { ClipboardRichMedia(thumbnail: $0) }
            }
        case .link(let url):
            fetchRemoteClipboardPreview(for: url, changeCount: changeCount)
        case .text(let string):
            if let embeddedURL = Self.firstHTTPURL(in: string) {
                fetchRemoteClipboardPreview(for: embeddedURL, changeCount: changeCount)
            } else {
                clipboardMedia = nil
            }
        }
    }

    private func fetchRemoteClipboardPreview(for url: URL, changeCount: Int) {
        let initialHost = Self.cleanHost(url)
        clipboardMedia = ClipboardRichMedia(host: initialHost, loading: true)
        clipboardFetchTask = Task {
            let result = await Self.loadRemotePreview(for: url)
            guard !Task.isCancelled, lastObservedChangeCount == changeCount else { return }
            clipboardMedia = ClipboardRichMedia(
                thumbnail: result.thumbnail,
                favicon: result.favicon,
                title: result.title,
                host: result.host ?? initialHost,
                loading: false
            )
        }
    }

    private nonisolated static func extractVideoFrame(at url: URL) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        guard let cg = try? await generator.image(at: .zero).image else { return nil }
        return NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
    }

    private nonisolated static func loadRemotePreview(for url: URL) async -> (thumbnail: NSImage?, favicon: NSImage?, title: String?, host: String?) {
        var resolvedURL = url
        var title: String?
        var coverImage: NSImage?

        if let rich = try? await ProjectLinkReader.read(url) {
            resolvedURL = rich.source
            title = rich.title ?? rich.text?.components(separatedBy: .newlines).first
            if let coverURL = rich.attachments.first?.poster ?? rich.attachments.first(where: { $0.kind == .image })?.url {
                coverImage = await fetchImage(from: coverURL)
            }
        }

        let host = cleanHost(resolvedURL)
        var favicon: NSImage?
        if coverImage == nil, let scheme = resolvedURL.scheme, let rawHost = resolvedURL.host {
            let candidates = [
                URL(string: "\(scheme)://\(rawHost)/apple-touch-icon.png"),
                URL(string: "\(scheme)://\(rawHost)/favicon.ico"),
                URL(string: "https://www.google.com/s2/favicons?domain=\(rawHost)&sz=128"),
            ].compactMap { $0 }
            for candidate in candidates {
                if let icon = await fetchImage(from: candidate), icon.size.width >= 16 {
                    favicon = icon
                    break
                }
            }
        }
        return (coverImage, favicon, title, host)
    }

    private nonisolated static func fetchImage(from url: URL) async -> NSImage? {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(ProjectLinkReader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        if let host = url.host, host.contains("xhscdn") {
            req.setValue("https://www.xiaohongshu.com/", forHTTPHeaderField: "Referer")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              data.count > 64, data.count < 12_000_000,
              let image = NSImage(data: data), image.size.width > 0 else { return nil }
        return image
    }

    private nonisolated static let linkDetectorLock = OSAllocatedUnfairLock<NSDataDetector?>(
        initialState: try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    )

    nonisolated static func firstHTTPURL(in text: String) -> URL? {
        linkDetectorLock.withLock { detector in
            guard let detector else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, range: range) {
                if let url = match.url, let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https", url.host != nil {
                    return url
                }
            }
            return nil
        }
    }

    private nonisolated static func cleanHost(_ url: URL) -> String? {
        guard let host = url.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    @discardableResult
    func importFiles(_ urls: [URL]) -> Bool {
        guard let target = ensureCaptureTarget() else { return false }
        let files = urls.compactMap { importFile($0, into: target.project, preferredGroupID: target.preferredGroupID).destination }
        if files.count == 1, let destination = files.first {
            didAdd(to: destination)
        } else if !files.isEmpty {
            refresh()
            showNotice("已收入 \(files.count) 项素材")
        }
        return !files.isEmpty
    }

    @discardableResult
    func saveVoiceMemo(
        audioURL: URL,
        duration: TimeInterval,
        title: String,
        transcript: String,
        intoProjectID projectID: String,
        preferredGroupID: String?
    ) -> Bool {
        let itemID = UUID().uuidString
        let now = Date().timeIntervalSince1970
        do {
            let stagedURL = try MediaProcessing.stageFile(from: audioURL, into: store.directories.files, id: itemID)
            let durationText = VoiceTextFormatter.formatDuration(duration)
            let summary = "语音灵感 · \(durationText)"
            let item = Item(
                id: itemID,
                type: .text,
                contentText: transcript.isEmpty ? nil : transcript,
                filePath: stagedURL.path,
                thumbPath: nil,
                sourceURL: nil,
                title: title,
                summary: summary,
                collectionID: nil,
                status: .done,
                createdAt: now,
                updatedAt: now
            )
            let destination = try store.add(item, to: projectID, preferredGroupID: preferredGroupID)
            refresh()
            showNotice("语音灵感已存入「\(destination.name)」")
            let intel = intelligence
            Task.detached(priority: .utility) {
                await intel.enrich(itemID: itemID)
            }
            return true
        } catch {
            showNotice("保存语音失败 · \(error.localizedDescription)")
            return false
        }
    }

    /// Unified drop ingestion for the floating Desktop Shelf (handles files, dragged web images, URLs, and text snippets!).
    @discardableResult
    func ingestDroppedPasteboard(_ pasteboard: NSPasteboard, intoProjectID projectID: String, preferredGroupID: String?) -> Bool {
        // 1. Local file URLs (Finder files / folders / dragged desktop files)
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let fileURLs = urls.filter(\.isFileURL)
            if !fileURLs.isEmpty {
                return importFiles(fileURLs, intoProjectID: projectID, preferredGroupID: preferredGroupID)
            }
        }

        // 2. Remote URL dragged from browser address bar / webpage link
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let remote = urls.first(where: { $0.scheme == "http" || $0.scheme == "https" }) {
            return ingestRichLink(
                url: remote,
                rawShareText: remote.absoluteString,
                intoProjectID: projectID,
                preferredGroupID: preferredGroupID,
                pasteboard: pasteboard
            )
        }

        // 3. Raw image bytes (dragged directly from browser / Figma / Preview) or plain text / share-copy links
        return paste(from: pasteboard, intoProjectID: projectID, preferredGroupID: preferredGroupID)
    }

    func saveRecording(_ url: URL, into project: PitProject) async -> Bool {
        let preferredGroup = (scope.projectID == project.id) ? scope.groupID : nil
        let (task, destination) = importFile(url, into: project, preferredGroupID: preferredGroup)
        guard let task, let destination else { return false }
        refresh()
        guard await task.value else { return false }
        refresh()
        showNotice("录屏已保存到「\(destination.name)」")
        return true
    }

    private func importFile(_ url: URL, into project: PitProject,
                            preferredGroupID: String?) -> (task: Task<Bool, Never>?, destination: ProjectGroup?) {
        var destination: ProjectGroup?
        let task = pipeline.ingestFile(url) {
            destination = try self.store.add($0, to: project.id, preferredGroupID: preferredGroupID)
        }
        return (task, destination)
    }

    // MARK: - Refresh, Coalescing & Notices

    func refresh() {
        refreshCoalesceTask?.cancel()
        refreshCoalesceTask = nil
        refreshProjects()
        refreshBoard()
    }

    /// Coalesces bursts of background `ItemStore.didChangeNotification` events (e.g., batch 50-file imports) into a single refresh.
    func scheduleRefresh() {
        refreshCoalesceTask?.cancel()
        refreshCoalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    /// Debounces live typing in the search bar (150ms) while keeping empty-query clear instant.
    private func scheduleSearchRefresh() {
        searchDebounceTask?.cancel()
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            refreshBoard()
            return
        }
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.refreshBoard()
        }
    }

    func showNotice(_ message: String, actionTitle: String? = nil, actionURL: URL? = nil) {
        notice = Notice(message: message, actionTitle: actionTitle, actionURL: actionURL)
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: - Quick Share Link (Cloudflare Worker / xapi-workers)

    func shareItems(_ items: [Item], title: String? = nil, expiry: ShareExpiry = .sevenDays) {
        let valid = items.filter { $0.status != .pending }
        guard !valid.isEmpty else {
            showNotice("没有可分享的素材")
            return
        }
        if sharingProgress != nil {
            showNotice("正在上传分享中，请稍候…")
            return
        }

        let resolvedTitle: String = {
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title
            }
            if valid.count == 1, let t = valid[0].title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return t
            }
            return "\(currentTitle) · \(valid.count) 项灵感"
        }()

        let inputs = valid.map { ProjectShareService.ShareInputItem(item: $0, tags: tags(for: $0)) }
        let endpoint = ProjectShareConfig.endpoint
        let token = ProjectShareConfig.token
        sharingProgress = (0, inputs.count)

        Task {
            do {
                let record = try await ProjectShareService.createShare(
                    inputs: inputs,
                    title: resolvedTitle,
                    expiry: expiry,
                    endpoint: endpoint,
                    token: token
                ) { done, total in
                    Task { @MainActor [weak self] in
                        self?.sharingProgress = (done, total)
                    }
                }
                sharingProgress = nil
                shareHistory.removeAll { $0.id == record.id }
                shareHistory.insert(record, at: 0)
                ProjectShareConfig.saveHistory(shareHistory)

                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.url, forType: .string)
                showNotice(
                    "分享链接已复制（\(record.itemCount) 项 · \(expiry.shortLabel)）",
                    actionTitle: "打开链接",
                    actionURL: URL(string: record.url)
                )
            } catch {
                sharingProgress = nil
                showNotice(error.localizedDescription)
            }
        }
    }

    func shareProject(_ project: PitProject, expiry: ShareExpiry = .sevenDays) {
        do {
            let projectBoard = try store.board(projectID: project.id, search: "", type: nil)
            if projectBoard.items.isEmpty {
                showNotice("「\(project.name)」中暂无可分享的素材")
                return
            }
            shareItems(projectBoard.items, title: project.name, expiry: expiry)
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    func shareFolder(_ folder: ProjectGroup, expiry: ShareExpiry = .sevenDays) {
        do {
            let projectBoard = try store.board(projectID: folder.projectID, search: "", type: nil)
            let ids = subtreeGroupIDs(for: folder.id, in: projectBoard.groups)
            let matched = projectBoard.items.filter { item in
                guard let cid = item.collectionID else { return false }
                return ids.contains(cid)
            }
            if matched.isEmpty {
                showNotice("「\(folder.name)」中暂无可分享的素材")
                return
            }
            shareItems(matched, title: folder.name, expiry: expiry)
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    func revokeShare(_ record: ShareRecord) async {
        do {
            try await ProjectShareService.revokeShare(record, token: ProjectShareConfig.token)
            shareHistory.removeAll { $0.id == record.id }
            ProjectShareConfig.saveHistory(shareHistory)
            showNotice("已撤销「\(record.title)」并清理云端文件")
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    private func didAdd(to group: ProjectGroup) {
        refresh()
        showNotice("已收入「\(group.name)」")
    }

    private func refreshProjects() {
        do {
            projects = try store.projects()
            var gMap: [String: ProjectGroup] = [:]
            var pMap: [String: PitProject] = [:]
            var labelMap: [String: String] = [:]
            for summary in projects {
                pMap[summary.id] = summary.project
                for group in summary.groups {
                    gMap[group.id] = group
                    labelMap[group.id] = group.isInbox ? summary.project.name : group.name
                }
            }
            groupByID = gMap
            projectByID = pMap
            folderLabelByGroupID = labelMap

            let counts = try store.globalCounts()
            allItemCount = counts.all
            uncategorizedCount = counts.uncategorized
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    private func refreshBoard() {
        do {
            switch scope {
            case .all:
                board = try store.allItems(search: search)
            case .uncategorized:
                board = try store.uncategorizedItems(search: search)
            case .project(let pid), .folder(let pid, _):
                board = try store.board(projectID: pid, search: search, type: nil)
            }
            linkMediaByID = (try? store.linkMediaSummaries()) ?? linkMediaByID
            tagsByItemID = (try? store.allItemTags()) ?? tagsByItemID
            rebuildVisibleItems()
            pruneSelection()
            // Keep currently open Lightbox detail item synced when background OCR / summary finishes
            if let currentDetailID = detail?.id,
               let updated = board.items.first(where: { $0.id == currentDetailID }),
               updated != detail {
                detail = updated
            }
            let thumbPaths = cachedVisibleItems.compactMap(\.thumbPath)
            if !thumbPaths.isEmpty {
                ProjectMediaCache.shared.prefetchAspectRatios(for: thumbPaths)
                ProjectMediaCache.shared.prewarmThumbnails(for: thumbPaths)
            }
            // Quietly pre-cache recent X / remote video MP4s to local disk so hover playback starts instantaneously (< 16ms)
            let remoteVideoURLs: [URL] = cachedVisibleItems
                .filter { $0.type == .link && linkMediaByID[$0.id]?.hasVideo == true }
                .prefix(18)
                .compactMap { hoverVideoURL(for: $0) }
            if !remoteVideoURLs.isEmpty {
                VideoPreviewCache.shared.prewarm(urls: remoteVideoURLs, maxCount: 18)
            }
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    private func rebuildVisibleItems() {
        let scoped: [Item]
        switch scope {
        case .all, .uncategorized, .project:
            scoped = board.items
        case .folder(_, let groupID):
            let ids = subtreeGroupIDs(for: groupID, in: board.groups)
            scoped = board.items.filter { item in
                guard let cid = item.collectionID else { return false }
                return ids.contains(cid)
            }
        }
        var counts: [ItemType: Int] = [:]
        var tagCounts: [String: Int] = [:]
        for item in scoped {
            counts[item.type, default: 0] += 1
            for tag in (tagsByItemID[item.id] ?? []) {
                tagCounts[tag, default: 0] += 1
            }
        }
        typeCountByType = counts
        scopedTagCounts = tagCounts
            .sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            .prefix(24)
            .map { (name: $0.key, count: $0.value) }
        cachedScopedItems = scoped

        var visible = scoped
        if let type {
            visible = visible.filter { $0.type == type }
        }
        if let activeTag {
            let needle = activeTag.lowercased()
            visible = visible.filter { item in
                (tagsByItemID[item.id] ?? []).contains(where: { $0.lowercased() == needle })
            }
        }
        cachedVisibleItems = visible
        itemsRevision &+= 1
    }
}
