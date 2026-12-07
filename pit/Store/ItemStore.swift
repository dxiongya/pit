import Foundation
import GRDB

/// Filter describing which slice of the library the UI is showing.
struct ItemFilter: Sendable {
    enum Selection: Sendable {
        case all
        case recent           // created within the last 24 hours
        case inbox
        case collection(String)
        case project(String)
        case tag(String)
    }
    var selection: Selection = .all
    var type: ItemType? = nil
    var search: String = ""
}

/// Single read-only snapshot consumed by the UI.
struct LibrarySnapshot: Sendable {
    struct CountedCollection: Sendable { let collection: PitCollection; let count: Int }
    struct CountedTag: Sendable { let tag: PitTag; let count: Int }

    var items: [Item] = []
    var collections: [CountedCollection] = []
    var tags: [CountedTag] = []
    var allCount = 0
    var recentCount = 0
    var inboxCount = 0
    /// Per-type counts honoring the current selection + search (not the type chip itself).
    var typeCounts: [ItemType: Int] = [:]
}

/// GRDB-backed store: CRUD, FTS search, counts, tag management.
/// Thread-safe (all access goes through the DatabaseQueue); call from any context.
final class ItemStore: @unchecked Sendable {
    static let didChangeNotification = Notification.Name("ItemStoreDidChange")

    let db: DatabaseQueue
    /// Ranked search core shared with the ⌘K panel.
    let search: SearchService

    init(db: DatabaseQueue) {
        self.db = db
        self.search = SearchService(db: db)
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    // MARK: - Item CRUD

    func insertItem(_ item: Item) throws {
        try db.write { db in
            try item.insert(db)
        }
        notifyChange()
    }

    func item(id: String) throws -> Item? {
        try db.read { try Item.fetchOne($0, key: id) }
    }

    /// Read-modify-write helper; always bumps `updated_at`.
    func updateItem(id: String, mutate: (inout Item) -> Void) throws {
        try db.write { db in
            guard var item = try Item.fetchOne(db, key: id) else { return }
            mutate(&item)
            item.updatedAt = Date().timeIntervalSince1970
            try item.update(db)
        }
        notifyChange()
    }

    /// Deletes the DB row (tags cascade) and any on-disk files.
    func deleteItem(id: String) throws {
        try deleteItems(ids: [id])
    }

    /// Single-transaction batch delete: 1 DB write, 1 orphan-tag cleanup, async file unlink, 1 change notification.
    func deleteItems(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let filePaths: [String] = try db.write { db in
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let args = StatementArguments(ids)
            let rows = try Row.fetchAll(db, sql: """
                SELECT file_path, thumb_path FROM items WHERE id IN (\(placeholders))
                """, arguments: args)
            var paths: [String] = []
            paths.reserveCapacity(rows.count * 2)
            for row in rows {
                if let file: String = row["file_path"] { paths.append(file) }
                if let thumb: String = row["thumb_path"] { paths.append(thumb) }
            }
            try db.execute(sql: "DELETE FROM items WHERE id IN (\(placeholders))", arguments: args)
            try deleteOrphanTags(db: db)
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
        notifyChange()
    }

    /// Manual classification: move an item into a collection.
    func move(itemID: String, toCollectionID collectionID: String?) throws {
        try updateItem(id: itemID) { $0.collectionID = collectionID }
    }

    // MARK: - Collections

    func createCollection(name: String, description: String, type: AllowedType, color: String) throws -> PitCollection {
        let maxSort = try db.read {
            try Int.fetchOne($0, sql: "SELECT MAX(sort) FROM collections") ?? 0
        }
        let collection = PitCollection(
            id: UUID().uuidString,
            name: name,
            collectionDescription: description,
            allowedType: type,
            color: color,
            sort: maxSort + 1,
            isInbox: false,
            createdAt: Date().timeIntervalSince1970)
        try db.write { try collection.insert($0) }
        notifyChange()
        return collection
    }

    func inboxCollection() throws -> PitCollection? {
        try db.read {
            try PitCollection.fetchOne($0, sql: "SELECT * FROM collections WHERE is_inbox = 1")
        }
    }

    /// Collections accepting the given item type (classify candidates; caller
    /// filters out Inbox if needed).
    func collections(allowedType: ItemType) throws -> [PitCollection] {
        try db.read {
            try PitCollection.fetchAll($0,
                sql: "SELECT * FROM collections WHERE allowed_type = ? OR allowed_type = ? ORDER BY sort",
                arguments: [allowedType.rawValue, AllowedType.any.rawValue])
        }
    }

    /// True when the item carries at least one user-curated tag.
    func hasUserTags(for itemID: String) throws -> Bool {
        try db.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM item_tags WHERE item_id = ? AND source = ?
                """, arguments: [itemID, TagSource.user.rawValue]) ?? 0 > 0
        }
    }

    // MARK: - Tags

    /// Canonical tag form: trimmed and lowercased (dedup is case-insensitive).
    static func normalizedTagName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Replaces the item's tags with the given names, creating tag rows as needed.
    /// `source = .user` marks tags so AI re-runs must not overwrite them.
    func setTags(_ names: [String], for itemID: String, source: TagSource) throws {
        try db.write { db in
            try ItemTag
                .filter(Column("item_id") == itemID)
                .deleteAll(db)
            var seen = Set<String>()
            for name in names.map(Self.normalizedTagName).filter({ !$0.isEmpty }) {
                guard seen.insert(name).inserted else { continue }  // dedup after normalization
                let tagID = try findOrCreateTagID(name: name, db: db)
                let link = ItemTag(itemID: itemID, tagID: tagID, source: source)
                try link.insert(db)
            }
            try updateFTSTags(db: db, itemID: itemID)
            try deleteOrphanTags(db: db)
        }
        notifyChange()
    }

    /// Attaches a single tag to the item. No-op when empty or already attached.
    func addTag(_ name: String, for itemID: String, source: TagSource) throws {
        let normalized = Self.normalizedTagName(name)
        guard !normalized.isEmpty else { return }
        try db.write { db in
            let tagID = try findOrCreateTagID(name: normalized, db: db)
            let alreadyAttached = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM item_tags WHERE item_id = ? AND tag_id = ?
                """, arguments: [itemID, tagID]) ?? 0 > 0
            if !alreadyAttached {
                let link = ItemTag(itemID: itemID, tagID: tagID, source: source)
                try link.insert(db)
            }
            try updateFTSTags(db: db, itemID: itemID)
        }
        notifyChange()
    }

    /// Detaches a single tag (matched by normalized name); cleans up orphan tags.
    func removeTag(_ name: String, for itemID: String) throws {
        let normalized = Self.normalizedTagName(name)
        guard !normalized.isEmpty else { return }
        try db.write { db in
            if let tag = try PitTag.fetchOne(db,
                    sql: "SELECT * FROM tags WHERE name = ?", arguments: [normalized]) {
                try ItemTag
                    .filter(Column("item_id") == itemID && Column("tag_id") == tag.id)
                    .deleteAll(db)
            }
            try updateFTSTags(db: db, itemID: itemID)
            try deleteOrphanTags(db: db)
        }
        notifyChange()
    }

    /// Existing tag names containing the given prefix, for autocomplete suggestions.
    func tagSuggestions(matching prefix: String, limit: Int = 8) throws -> [PitTag] {
        let normalized = Self.normalizedTagName(prefix)
        guard !normalized.isEmpty else { return [] }
        return try db.read { db in
            try PitTag.fetchAll(db, sql: """
                SELECT * FROM tags
                WHERE name LIKE ? ESCAPE '\\'
                ORDER BY name LIMIT ?
                """, arguments: ["\(Self.escapeLike(normalized))%", limit])
        }
    }

    private static func escapeLike(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private func findOrCreateTagID(name: String, db: Database) throws -> String {
        if let existing = try PitTag.fetchOne(db,
                sql: "SELECT * FROM tags WHERE name = ?", arguments: [name]) {
            return existing.id
        }
        let tag = PitTag(id: UUID().uuidString, name: name, color: nil)
        try tag.insert(db)
        return tag.id
    }

    /// Drops tag rows no longer referenced by any item, so the sidebar
    /// never shows zero-count leftovers.
    private func deleteOrphanTags(db: Database) throws {
        try db.execute(sql: "DELETE FROM tags WHERE id NOT IN (SELECT tag_id FROM item_tags)")
    }

    func tags(for itemID: String) throws -> [PitTag] {
        try db.read { db in
            try PitTag.fetchAll(db, sql: """
                SELECT tags.* FROM tags
                JOIN item_tags ON item_tags.tag_id = tags.id
                WHERE item_tags.item_id = ?
                ORDER BY tags.name
                """, arguments: [itemID])
        }
    }

    // MARK: - Query / search / counts

    func snapshot(for filter: ItemFilter) throws -> LibrarySnapshot {
        try db.read { db in
            var snapshot = LibrarySnapshot()
            snapshot.items = try SearchService.items(db: db, filter: filter, limit: nil)
            snapshot.collections = try countedCollections(db: db)
            snapshot.tags = try countedTags(db: db)

            var noType = filter
            noType.type = nil
            let (from, wheres, args) = SearchService.baseQuery(filter: noType)
            let whereSQL = wheres.isEmpty ? "" : " WHERE " + wheres.joined(separator: " AND ")
            for row in try Row.fetchAll(db,
                    sql: "SELECT items.type, COUNT(*) AS n \(from)\(whereSQL) GROUP BY items.type",
                    arguments: args) {
                if let type = ItemType(rawValue: row["type"]) {
                    snapshot.typeCounts[type] = row["n"]
                }
            }
            // Sidebar "All" is the global total (independent of the current
            // selection/search); the per-type counts below honor the filter
            // and feed the type chips.
            snapshot.allCount = try count(db: db, filter: ItemFilter(selection: .all, type: nil, search: ""))
            snapshot.recentCount = try count(db: db, filter: ItemFilter(selection: .recent, type: nil, search: filter.search))
            snapshot.inboxCount = try count(db: db, filter: ItemFilter(selection: .inbox, type: nil, search: filter.search))
            return snapshot
        }
    }

    private func count(db: Database, filter: ItemFilter) throws -> Int {
        let (from, wheres, args) = SearchService.baseQuery(filter: filter)
        let whereSQL = wheres.isEmpty ? "" : " WHERE " + wheres.joined(separator: " AND ")
        return try Int.fetchOne(db, sql: "SELECT COUNT(*) \(from)\(whereSQL)", arguments: args) ?? 0
    }

    private func countedCollections(db: Database) throws -> [LibrarySnapshot.CountedCollection] {
        try Row.fetchAll(db, sql: """
            SELECT collections.*, (SELECT COUNT(*) FROM items WHERE items.collection_id = collections.id) AS n
            FROM collections ORDER BY collections.sort
            """).map { row in
            LibrarySnapshot.CountedCollection(
                collection: try! PitCollection(row: row),  // row is guaranteed to decode
                count: row["n"])
        }
    }

    private func countedTags(db: Database) throws -> [LibrarySnapshot.CountedTag] {
        try Row.fetchAll(db, sql: """
            SELECT tags.*, (SELECT COUNT(*) FROM item_tags WHERE item_tags.tag_id = tags.id) AS n
            FROM tags ORDER BY tags.name
            """).map { row in
            LibrarySnapshot.CountedTag(tag: try! PitTag(row: row), count: row["n"])
        }
    }

    /// Keeps the FTS `tags` column in sync after item_tags change.
    private func updateFTSTags(db: Database, itemID: String) throws {
        try db.execute(sql: """
            UPDATE items_fts SET tags = coalesce((
                SELECT group_concat(tags.name, ' ')
                FROM tags JOIN item_tags ON item_tags.tag_id = tags.id
                WHERE item_tags.item_id = ?
            ), '')
            WHERE rowid = (SELECT rowid FROM items WHERE id = ?)
            """, arguments: [itemID, itemID])
    }
}
