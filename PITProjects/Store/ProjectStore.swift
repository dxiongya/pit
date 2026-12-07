import Foundation
import GRDB

struct PitProject: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord, Sendable {
    let id: String
    var name: String
    let createdAt: TimeInterval

    static let databaseTableName = "projects"

    enum CodingKeys: String, CodingKey {
        case id, name
        case createdAt = "created_at"
    }
}

struct ProjectGroup: Identifiable, Hashable, Sendable {
    let collection: PitCollection
    let projectID: String
    let parentID: String?
    let isAutomatic: Bool
    let itemCount: Int

    var id: String { collection.id }
    var name: String { collection.name }
    var isInbox: Bool { collection.isInbox }
}

struct ProjectSummary: Identifiable, Sendable {
    let project: PitProject
    let itemCount: Int
    let groupCount: Int
    let coverPaths: [String]
    let updatedAt: TimeInterval
    let groups: [ProjectGroup]

    var id: String { project.id }
    var coverPath: String? { coverPaths.first }

    /// Non-inbox subfolders belonging to this project.
    var folders: [ProjectGroup] {
        groups.filter { !$0.isInbox }
    }
}

struct ProjectBoard: Sendable {
    var groups: [ProjectGroup] = []
    var items: [Item] = []
}

struct LinkMediaSummary: Equatable, Sendable {
    let videoCount: Int
    let imageCount: Int

    var hasVideo: Bool { videoCount > 0 }
}

enum ProjectStoreError: LocalizedError {
    case missingProject
    case invalidGroup
    case invalidName
    case duplicateName

    var errorDescription: String? {
        switch self {
        case .missingProject: "集合已不可用"
        case .invalidGroup: "无法操作这个文件夹或素材"
        case .invalidName: "请输入名称"
        case .duplicateName: "这个名称已被使用"
        }
    }
}

struct ProjectStore: Sendable {
    let items: ItemStore
    let directories: DatabaseManager.Directories

    init(rootDirectory: URL) throws {
        let database = try DatabaseManager(rootDirectory: rootDirectory, seedCollections: false,
                                           registerMigrations: Self.registerSchema)
        items = ItemStore(db: database.dbQueue)
        directories = database.directories
    }

    private static func registerSchema(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v2-projects") { db in
            try db.execute(sql: """
                CREATE TABLE projects (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE TABLE project_groups (
                    collection_id TEXT PRIMARY KEY REFERENCES collections(id) ON DELETE CASCADE,
                    project_id TEXT NOT NULL REFERENCES projects(id),
                    is_automatic INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_project_groups_project ON project_groups(project_id);
                """)
        }
        migrator.registerMigration("v3-link-previews") { db in
            try db.execute(sql: """
                CREATE TABLE link_previews (
                    item_id TEXT PRIMARY KEY REFERENCES items(id) ON DELETE CASCADE,
                    payload BLOB NOT NULL
                );
                """)
        }
        migrator.registerMigration("v4-folder-hierarchy") { db in
            try db.execute(sql: """
                ALTER TABLE project_groups
                ADD COLUMN parent_id TEXT REFERENCES collections(id) ON DELETE SET NULL;
                CREATE INDEX idx_project_groups_parent ON project_groups(parent_id);
                """)
        }
        migrator.registerMigration("v5-link-media-counts") { db in
            try db.execute(sql: """
                ALTER TABLE link_previews ADD COLUMN video_count INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE link_previews ADD COLUMN image_count INTEGER NOT NULL DEFAULT 0;
                """)
            struct SlimPreview: Decodable {
                struct SlimAttachment: Decodable { let kind: String }
                let attachments: [SlimAttachment]?
            }
            let decoder = JSONDecoder()
            let rows = try Row.fetchAll(db, sql: "SELECT item_id, payload FROM link_previews")
            for row in rows {
                guard let id: String = row["item_id"],
                      let data: Data = row["payload"],
                      let slim = try? decoder.decode(SlimPreview.self, from: data),
                      let attachments = slim.attachments, !attachments.isEmpty else { continue }
                var videos = 0
                var images = 0
                for att in attachments {
                    if att.kind == "video" { videos += 1 }
                    else if att.kind == "image" { images += 1 }
                }
                if videos > 0 || images > 0 {
                    try db.execute(sql: """
                        UPDATE link_previews SET video_count = ?, image_count = ? WHERE item_id = ?
                        """, arguments: [videos, images, id])
                }
            }
        }
    }

    // MARK: - Projects & Global Tree

    func projects() throws -> [ProjectSummary] {
        try items.db.read { db in
            let allGroups = try Self.allGroups(db)
            let groupsByProject = Dictionary(grouping: allGroups, by: \.projectID)
            // Single aggregated query — eliminates per-project N+1 cover subqueries!
            let rows = try Row.fetchAll(db, sql: """
                SELECT projects.*,
                    COALESCE(stats.item_count, 0) AS item_count,
                    COALESCE(stats.group_count, 0) AS group_count,
                    COALESCE(stats.max_created_at, projects.created_at) AS updated_at
                FROM projects
                LEFT JOIN (
                    SELECT pg.project_id AS pid,
                        COUNT(items.id) AS item_count,
                        COUNT(DISTINCT CASE WHEN c.is_inbox = 0 THEN c.id END) AS group_count,
                        MAX(items.created_at) AS max_created_at
                    FROM project_groups pg
                    JOIN collections c ON c.id = pg.collection_id
                    LEFT JOIN items ON items.collection_id = pg.collection_id
                    GROUP BY pg.project_id
                ) stats ON stats.pid = projects.id
                ORDER BY updated_at DESC, created_at DESC
                """)
            return try rows.map { row in
                let project = try PitProject(row: row)
                return ProjectSummary(project: project,
                                      itemCount: row["item_count"],
                                      groupCount: row["group_count"],
                                      coverPaths: [],
                                      updatedAt: row["updated_at"],
                                      groups: groupsByProject[project.id] ?? [])
            }
        }
    }

    func globalCounts() throws -> (all: Int, uncategorized: Int) {
        try items.db.read { db in
            let all = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
            let uncategorized = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM items
                JOIN collections ON collections.id = items.collection_id
                WHERE collections.is_inbox = 1
                """) ?? 0
            return (all, uncategorized)
        }
    }

    func createProject(name: String) throws -> PitProject {
        let name = try Self.validName(name)
        return try items.db.write { db in
            try Self.validateUniqueName(name, among: PitProject.fetchAll(db).map(\.name))
            let project = PitProject(id: UUID().uuidString, name: name, createdAt: Date().timeIntervalSince1970)
            try project.insert(db)
            _ = try Self.insertGroup(db, projectID: project.id, parentID: nil, name: "未分类", keywords: "",
                                     type: .any, color: "#8E8E93", sort: 0, isInbox: true)
            return project
        }
    }

    func renameProject(id: String, name: String) throws {
        let name = try Self.validName(name)
        try items.db.write { db in
            guard var project = try PitProject.fetchOne(db, key: id) else { throw ProjectStoreError.missingProject }
            let peers = try PitProject.fetchAll(db).filter { $0.id != id }
            try Self.validateUniqueName(name, among: peers.map(\.name))
            project.name = name
            try project.update(db)
        }
    }

    func deleteProject(id: String) throws {
        let filePaths: [String] = try items.db.write { db in
            guard try PitProject.fetchOne(db, key: id) != nil else { throw ProjectStoreError.missingProject }
            let collectionIDs = try String.fetchAll(db, sql: """
                SELECT collection_id FROM project_groups WHERE project_id = ?
                """, arguments: [id])
            var paths: [String] = []
            if !collectionIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: collectionIDs.count).joined(separator: ",")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT file_path, thumb_path FROM items WHERE collection_id IN (\(placeholders))
                    """, arguments: StatementArguments(collectionIDs))
                for row in rows {
                    if let file: String = row["file_path"] { paths.append(file) }
                    if let thumb: String = row["thumb_path"] { paths.append(thumb) }
                }
                try db.execute(sql: "DELETE FROM items WHERE collection_id IN (\(placeholders))",
                               arguments: StatementArguments(collectionIDs))
                try db.execute(sql: "UPDATE project_groups SET parent_id = NULL WHERE project_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM project_groups WHERE project_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM collections WHERE id IN (\(placeholders))",
                               arguments: StatementArguments(collectionIDs))
            }
            try db.execute(sql: "DELETE FROM projects WHERE id = ?", arguments: [id])
            return paths
        }
        if !filePaths.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                let fm = FileManager.default
                for path in filePaths {
                    try? fm.removeItem(atPath: path)
                }
            }
        }
    }

    // MARK: - Board Queries

    func allItems(search: String) throws -> ProjectBoard {
        let filter = ItemFilter(selection: .all, type: nil, search: search)
        return try items.db.read { db in
            ProjectBoard(groups: try Self.allGroups(db),
                         items: try SearchService.items(db: db, filter: filter, limit: nil))
        }
    }

    func uncategorizedItems(search: String) throws -> ProjectBoard {
        let filter = ItemFilter(selection: .inbox, type: nil, search: search)
        return try items.db.read { db in
            ProjectBoard(groups: try Self.allGroups(db),
                         items: try SearchService.items(db: db, filter: filter, limit: nil))
        }
    }

    func board(projectID: String, search: String, type: ItemType?) throws -> ProjectBoard {
        let filter = ItemFilter(selection: .project(projectID), type: type, search: search)
        return try items.db.read { db in
            ProjectBoard(groups: try Self.groups(db, projectID: projectID),
                         items: try SearchService.items(db: db, filter: filter, limit: nil))
        }
    }

    // MARK: - Folders & Subfolders

    @discardableResult
    func saveGroup(id: String?, projectID: String, parentID: String? = nil,
                   name: String, keywords: String, type: AllowedType, color: String) throws -> String {
        let name = try Self.validName(name)
        let keywords = Self.keywords(in: keywords).joined(separator: "\n")
        return try items.db.write { db in
            let groups = try Self.groups(db, projectID: projectID)
            let resolvedParentID: String?
            if let parentID {
                guard groups.contains(where: { $0.id == parentID && !$0.isInbox && $0.id != id }) else {
                    throw ProjectStoreError.invalidGroup
                }
                resolvedParentID = parentID
            } else {
                resolvedParentID = nil
            }

            // Enforce sibling uniqueness under the same parent
            let siblings = groups.filter { !$0.isInbox && $0.parentID == resolvedParentID && $0.id != id }
            try Self.validateUniqueName(name, among: siblings.map(\.name))

            if let id {
                guard var collection = groups.first(where: { $0.id == id && !$0.isInbox })?.collection else {
                    throw ProjectStoreError.invalidGroup
                }
                collection.name = name
                collection.collectionDescription = keywords
                collection.allowedType = type
                collection.color = color
                try collection.update(db)
                try db.execute(sql: """
                    UPDATE project_groups SET is_automatic = 0, parent_id = ? WHERE collection_id = ?
                    """, arguments: [resolvedParentID, id])
                return id
            } else {
                let inserted = try Self.insertGroup(db, projectID: projectID, parentID: resolvedParentID,
                                                    name: name, keywords: keywords,
                                                    type: type, color: color, sort: Self.nextSort(groups))
                return inserted.id
            }
        }
    }

    func removeGroup(id: String, projectID: String) throws {
        try items.db.write { db in
            let groups = try Self.groups(db, projectID: projectID)
            guard let group = groups.first(where: { $0.id == id && !$0.isInbox }),
                  let inbox = groups.first(where: \.isInbox) else { throw ProjectStoreError.invalidGroup }
            // Promote child subfolders up to the deleted folder's parent so nothing is orphaned
            try db.execute(sql: "UPDATE project_groups SET parent_id = ? WHERE parent_id = ?",
                           arguments: [group.parentID, id])
            // Move items in the deleted folder into the project's inbox
            try db.execute(sql: "UPDATE items SET collection_id = ? WHERE collection_id = ?",
                           arguments: [inbox.id, id])
            try group.collection.delete(db)
        }
    }

    func moveFolder(id: String, toProjectID targetProjectID: String, parentID targetParentID: String?) throws {
        try items.db.write { db in
            let all = try Self.allGroups(db)
            guard let moving = all.first(where: { $0.id == id && !$0.isInbox }) else {
                throw ProjectStoreError.invalidGroup
            }
            guard try PitProject.fetchOne(db, key: targetProjectID) != nil else {
                throw ProjectStoreError.missingProject
            }
            // No-op if already in target position
            if moving.projectID == targetProjectID && moving.parentID == targetParentID {
                return
            }

            // Collect entire subtree to prevent cycles and move descendants if cross-project
            var subtree: Set<String> = [id]
            var queue = [id]
            while let current = queue.popLast() {
                for child in all where child.parentID == current && !subtree.contains(child.id) {
                    subtree.insert(child.id)
                    queue.append(child.id)
                }
            }

            if let targetParentID {
                guard !subtree.contains(targetParentID),
                      let parent = all.first(where: { $0.id == targetParentID && !$0.isInbox && $0.projectID == targetProjectID }) else {
                    throw ProjectStoreError.invalidGroup
                }
                _ = parent
            }

            let siblings = all.filter {
                $0.projectID == targetProjectID && !$0.isInbox && $0.parentID == targetParentID && $0.id != id
            }
            try Self.validateUniqueName(moving.name, among: siblings.map(\.name))

            try db.execute(sql: """
                UPDATE project_groups SET project_id = ?, parent_id = ?, is_automatic = 0 WHERE collection_id = ?
                """, arguments: [targetProjectID, targetParentID, id])

            if moving.projectID != targetProjectID {
                let descendants = Array(subtree.subtracting([id]))
                if !descendants.isEmpty {
                    let placeholders = Array(repeating: "?", count: descendants.count).joined(separator: ",")
                    var args: [any DatabaseValueConvertible] = [targetProjectID]
                    args.append(contentsOf: descendants)
                    try db.execute(sql: """
                        UPDATE project_groups SET project_id = ? WHERE collection_id IN (\(placeholders))
                        """, arguments: StatementArguments(args))
                }
            }
        }
    }

    // MARK: - Item Insertion & Movement

    func add(_ item: Item, to projectID: String, preferredGroupID: String? = nil) throws -> ProjectGroup {
        try items.db.write { db in
            let groups = try Self.groups(db, projectID: projectID)
            guard let inbox = groups.first(where: \.isInbox) else { throw ProjectStoreError.missingProject }

            let destination: ProjectGroup
            if let preferredGroupID, let explicit = groups.first(where: { $0.id == preferredGroupID }) {
                destination = explicit
            } else {
                destination = try Self.destination(in: groups, for: item, db: db, projectID: projectID) ?? inbox
            }

            var item = item
            item.collectionID = destination.id
            try item.insert(db)
            return destination
        }
    }

    func move(itemID: String, toGroupID groupID: String) throws -> ProjectGroup {
        try moveItems(ids: [itemID], toGroupID: groupID).destination
    }

    func moveItems(ids: [String], toGroupID groupID: String) throws -> (destination: ProjectGroup, movedCount: Int) {
        guard !ids.isEmpty else { throw ProjectStoreError.invalidGroup }
        return try items.db.write { db in
            let all = try Self.allGroups(db)
            guard let destination = all.first(where: { $0.id == groupID }) else {
                throw ProjectStoreError.invalidGroup
            }
            let now = Date().timeIntervalSince1970
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            var args: [any DatabaseValueConvertible] = [groupID, now]
            args.append(contentsOf: ids)
            args.append(groupID)
            try db.execute(sql: """
                UPDATE items SET collection_id = ?, updated_at = ?
                WHERE id IN (\(placeholders)) AND (collection_id IS NULL OR collection_id != ?)
                """, arguments: StatementArguments(args))
            return (destination, db.changesCount)
        }
    }

    func move(itemID: String, toProjectID projectID: String) throws -> ProjectGroup {
        try items.db.write { db in
            let groups = try Self.groups(db, projectID: projectID)
            guard let inbox = groups.first(where: \.isInbox),
                  var item = try Item.fetchOne(db, key: itemID) else {
                throw ProjectStoreError.missingProject
            }
            let destination = try Self.destination(in: groups, for: item, db: db, projectID: projectID) ?? inbox
            item.collectionID = destination.id
            item.updatedAt = Date().timeIntervalSince1970
            try item.update(db)
            return destination
        }
    }

    func moveItems(ids: [String], toProjectID projectID: String) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        return try items.db.write { db in
            let groups = try Self.groups(db, projectID: projectID)
            guard let inbox = groups.first(where: \.isInbox) else {
                throw ProjectStoreError.missingProject
            }
            let now = Date().timeIntervalSince1970
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let fetched = try Item.fetchAll(db, sql: "SELECT * FROM items WHERE id IN (\(placeholders))",
                                            arguments: StatementArguments(ids))
            var currentGroups = groups
            var movedCount = 0
            for var item in fetched {
                let dest = try Self.destination(in: currentGroups, for: item, db: db, projectID: projectID) ?? inbox
                if !currentGroups.contains(where: { $0.id == dest.id }) {
                    currentGroups.append(dest)
                }
                if item.collectionID != dest.id {
                    item.collectionID = dest.id
                    item.updatedAt = now
                    try item.update(db)
                    movedCount += 1
                }
            }
            return movedCount
        }
    }

    func linkPreview(for itemID: String) throws -> ProjectLinkPreview? {
        try items.db.read { db in
            guard let payload = try Data.fetchOne(db, sql: "SELECT payload FROM link_previews WHERE item_id = ?",
                                                  arguments: [itemID]) else { return nil }
            return try JSONDecoder().decode(ProjectLinkPreview.self, from: payload)
        }
    }

    func saveLinkPreview(_ preview: ProjectLinkPreview, for itemID: String) throws {
        let payload = try JSONEncoder().encode(preview)
        var videos = 0
        var images = 0
        for att in preview.attachments {
            switch att.kind {
            case .video: videos += 1
            case .image: images += 1
            }
        }
        try items.db.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO link_previews (item_id, payload, video_count, image_count)
                VALUES (?, ?, ?, ?)
                """, arguments: [itemID, payload, videos, images])
        }
        NotificationCenter.default.post(name: ItemStore.didChangeNotification, object: nil)
    }

    /// Reads pre-computed integer media counts directly from SQLite — ZERO JSON BLOB deserialization!
    func linkMediaSummaries() throws -> [String: LinkMediaSummary] {
        try items.db.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT item_id, video_count, image_count
                FROM link_previews
                WHERE video_count > 0 OR image_count > 0
                """)
            var map: [String: LinkMediaSummary] = Dictionary(minimumCapacity: rows.count)
            for row in rows {
                guard let id: String = row["item_id"] else { continue }
                let videos: Int = row["video_count"] ?? 0
                let images: Int = row["image_count"] ?? 0
                map[id] = LinkMediaSummary(videoCount: videos, imageCount: images)
            }
            return map
        }
    }

    /// Single-query batch load of all item labels/tags (eliminates per-card SQL queries).
    func allItemTags() throws -> [String: [String]] {
        try items.db.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT item_tags.item_id, tags.name
                FROM item_tags
                JOIN tags ON tags.id = item_tags.tag_id
                ORDER BY CASE WHEN item_tags.source = 'user' THEN 0 ELSE 1 END, tags.name ASC
                """)
            var map: [String: [String]] = [:]
            for row in rows {
                guard let itemID: String = row["item_id"],
                      let name: String = row["name"] else { continue }
                map[itemID, default: []].append(name)
            }
            return map
        }
    }

    // MARK: - Auto-Routing & Helpers

    private static func destination(in groups: [ProjectGroup], for item: Item,
                                    db: Database, projectID: String) throws -> ProjectGroup? {
        let compatible = groups.filter {
            !$0.isInbox && !$0.isAutomatic &&
            ($0.collection.allowedType == .any || $0.collection.allowedType.rawValue == item.type.rawValue)
        }
        let contents = [item.title, item.contentText, item.sourceURL]
            .compactMap { $0 }
            .joined(separator: "\n")
        let keywordMatches = compatible.filter { group in
            let explicit = keywords(in: group.collection.collectionDescription)
            let terms = explicit.isEmpty ? [group.name] : explicit
            return terms.contains { contents.localizedCaseInsensitiveContains($0) }
        }
        if !keywordMatches.isEmpty { return keywordMatches.count == 1 ? keywordMatches.first : nil }

        let typeMatches = compatible.filter {
            $0.collection.allowedType != .any && $0.collection.collectionDescription.isEmpty
        }
        if !typeMatches.isEmpty { return typeMatches.count == 1 ? typeMatches.first : nil }

        guard compatible.isEmpty, item.type != .text else { return nil }
        if let existing = groups.first(where: { $0.isAutomatic && $0.collection.allowedType.rawValue == item.type.rawValue }) {
            return existing
        }

        let (name, type, color): (String, AllowedType, String) = switch item.type {
        case .image: ("图片", .image, "#FF375F")
        case .video: ("视频", .video, "#BF5AF2")
        case .link: ("链接", .link, "#64D2FF")
        case .text: ("文字", .text, "#FFD60A")
        }
        guard !groups.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            return nil
        }
        return try insertGroup(db, projectID: projectID, parentID: nil, name: name, keywords: "", type: type,
                               color: color, sort: nextSort(groups), isAutomatic: true)
    }

    private static func allGroups(_ db: Database) throws -> [ProjectGroup] {
        try Row.fetchAll(db, sql: """
            SELECT collections.*, project_groups.project_id, project_groups.parent_id, project_groups.is_automatic,
                (SELECT COUNT(*) FROM items WHERE items.collection_id = collections.id) AS item_count
            FROM project_groups JOIN collections ON collections.id = project_groups.collection_id
            ORDER BY collections.sort, collections.created_at
            """).map {
                ProjectGroup(collection: try PitCollection(row: $0),
                             projectID: $0["project_id"],
                             parentID: $0["parent_id"],
                             isAutomatic: $0["is_automatic"],
                             itemCount: $0["item_count"])
            }
    }

    private static func groups(_ db: Database, projectID: String) throws -> [ProjectGroup] {
        try Row.fetchAll(db, sql: """
            SELECT collections.*, project_groups.project_id, project_groups.parent_id, project_groups.is_automatic,
                (SELECT COUNT(*) FROM items WHERE items.collection_id = collections.id) AS item_count
            FROM project_groups JOIN collections ON collections.id = project_groups.collection_id
            WHERE project_groups.project_id = ? ORDER BY collections.sort, collections.created_at
            """, arguments: [projectID]).map {
                ProjectGroup(collection: try PitCollection(row: $0),
                             projectID: $0["project_id"],
                             parentID: $0["parent_id"],
                             isAutomatic: $0["is_automatic"],
                             itemCount: $0["item_count"])
            }
    }

    private static func insertGroup(_ db: Database, projectID: String, parentID: String?, name: String,
                                    keywords: String, type: AllowedType, color: String,
                                    sort: Int, isInbox: Bool = false, isAutomatic: Bool = false) throws -> ProjectGroup {
        let group = PitCollection(id: UUID().uuidString, name: name, collectionDescription: keywords,
                                  allowedType: type, color: color, sort: sort, isInbox: isInbox,
                                  createdAt: Date().timeIntervalSince1970)
        try group.insert(db)
        try db.execute(sql: """
            INSERT INTO project_groups (collection_id, project_id, parent_id, is_automatic) VALUES (?, ?, ?, ?)
            """, arguments: [group.id, projectID, parentID, isAutomatic])
        return ProjectGroup(collection: group, projectID: projectID, parentID: parentID,
                            isAutomatic: isAutomatic, itemCount: 0)
    }

    private static func nextSort(_ groups: [ProjectGroup]) -> Int {
        (groups.map(\.collection.sort).max() ?? 0) + 1
    }

    private static func validName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProjectStoreError.invalidName }
        return trimmed
    }

    private static func validateUniqueName(_ name: String, among names: [String]) throws {
        if names.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw ProjectStoreError.duplicateName
        }
    }

    func findExistingLink(canonicalURL: String, xPostID: String?, xhsNoteID: String? = nil) -> (id: String, collectionID: String?)? {
        try? items.db.read { db in
            if let xPostID, !xPostID.isEmpty {
                let pattern = "%/status/\(xPostID)%"
                if let row = try Row.fetchOne(db, sql: """
                    SELECT id, collection_id FROM items
                    WHERE type = 'link' AND (source_url LIKE ? OR content_text LIKE ?)
                    LIMIT 1
                    """, arguments: [pattern, pattern]) {
                    return (row["id"], row["collection_id"])
                }
            }
            if let xhsNoteID, !xhsNoteID.isEmpty {
                let pattern = "%/\(xhsNoteID)%"
                if let row = try Row.fetchOne(db, sql: """
                    SELECT id, collection_id FROM items
                    WHERE type = 'link' AND (source_url LIKE ? OR content_text LIKE ?)
                    LIMIT 1
                    """, arguments: [pattern, pattern]) {
                    return (row["id"], row["collection_id"])
                }
            }
            if let row = try Row.fetchOne(db, sql: """
                SELECT id, collection_id FROM items
                WHERE type = 'link' AND (source_url = ? OR content_text = ?)
                LIMIT 1
                """, arguments: [canonicalURL, canonicalURL]) {
                return (row["id"], row["collection_id"])
            }
            return nil
        }
    }

    private static func keywords(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",，、").union(.newlines))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
