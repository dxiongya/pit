import Foundation
import GRDB

/// Owns on-disk locations (app support dir, files/, thumbs/, pit.sqlite),
/// runs migrations and seeds preset collections on first launch.
/// All stored properties are immutable after init; DatabaseQueue is thread-safe.
final class DatabaseManager: @unchecked Sendable {
    struct Directories: Sendable {
        let root: URL
        let files: URL
        let thumbs: URL
    }

    static let shared: DatabaseManager = {
        do {
            return try DatabaseManager()
        } catch {
            fatalError("pit: failed to open database: \(error)")
        }
    }()

    let dbQueue: DatabaseQueue
    let directories: Directories

    init(inMemory: Bool = false, rootDirectory: URL? = nil, seedCollections: Bool = true,
         registerMigrations: (inout DatabaseMigrator) -> Void = { _ in }) throws {
        let fm = FileManager.default
        let root: URL
        if inMemory {
            root = fm.temporaryDirectory.appending(path: "pit-test-\(UUID().uuidString)")
        } else if let rootDirectory {
            root = rootDirectory
        } else {
            root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "pit", directoryHint: .isDirectory)
        }
        let files = root.appending(path: "files", directoryHint: .isDirectory)
        let thumbs = root.appending(path: "thumbs", directoryHint: .isDirectory)
        for dir in [root, files, thumbs] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        directories = Directories(root: root, files: files, thumbs: thumbs)

        var config = Configuration()
        config.foreignKeysEnabled = true
        if !inMemory {
            config.prepareDatabase { db in
                // WAL + NORMAL sync eliminates per-write fsync stalls and speeds up batch writes 5-10x.
                try db.execute(sql: "PRAGMA journal_mode = WAL")
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
                try db.execute(sql: "PRAGMA temp_store = MEMORY")
                try db.execute(sql: "PRAGMA cache_size = -16000")
            }
        }
        if inMemory {
            dbQueue = try DatabaseQueue(configuration: config)
        } else {
            dbQueue = try DatabaseQueue(
                path: root.appending(path: "pit.sqlite").path,
                configuration: config)
        }

        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-schema") { db in
            try Self.createSchema(db)
        }
        registerMigrations(&migrator)
        try migrator.migrate(dbQueue)
        if seedCollections { try seedIfNeeded() }
    }

    // MARK: - Schema (see SPEC.md)

    private static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE collections (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                allowed_type TEXT NOT NULL,
                color TEXT NOT NULL,
                sort INTEGER NOT NULL DEFAULT 0,
                is_inbox INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL
            );
            CREATE TABLE items (
                id TEXT PRIMARY KEY,
                type TEXT NOT NULL,
                content_text TEXT,
                file_path TEXT,
                thumb_path TEXT,
                source_url TEXT,
                title TEXT,
                summary TEXT,
                collection_id TEXT REFERENCES collections(id) ON DELETE SET NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE INDEX idx_items_created_at ON items(created_at DESC);
            CREATE INDEX idx_items_collection ON items(collection_id);
            CREATE INDEX idx_items_status ON items(status);
            CREATE TABLE tags (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                color TEXT
            );
            CREATE TABLE item_tags (
                item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                source TEXT NOT NULL,
                PRIMARY KEY (item_id, tag_id)
            );
            CREATE TABLE providers (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                kind TEXT NOT NULL,
                base_url TEXT,
                keychain_key TEXT,
                created_at REAL NOT NULL
            );
            CREATE TABLE provider_models (
                id TEXT PRIMARY KEY,
                provider_id TEXT NOT NULL REFERENCES providers(id) ON DELETE CASCADE,
                model TEXT NOT NULL,
                is_default INTEGER NOT NULL DEFAULT 0,
                cap_img INTEGER NOT NULL DEFAULT 0,
                cap_vid INTEGER NOT NULL DEFAULT 0,
                cap_aud INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE feature_routes (
                feature TEXT PRIMARY KEY,
                provider_id TEXT REFERENCES providers(id) ON DELETE SET NULL,
                model TEXT
            );
            -- FTS index over title/summary/content_text/tags, kept in sync
            -- with `items` via triggers + store-side tag updates.
            CREATE VIRTUAL TABLE items_fts USING fts5(title, summary, content_text, tags);
            CREATE TRIGGER items_fts_insert AFTER INSERT ON items BEGIN
                INSERT INTO items_fts(rowid, title, summary, content_text, tags)
                VALUES (new.rowid,
                        coalesce(new.title, ''),
                        coalesce(new.summary, ''),
                        coalesce(new.content_text, ''),
                        '');
            END;
            CREATE TRIGGER items_fts_delete AFTER DELETE ON items BEGIN
                DELETE FROM items_fts WHERE rowid = old.rowid;
            END;
            CREATE TRIGGER items_fts_update AFTER UPDATE OF title, summary, content_text ON items BEGIN
                UPDATE items_fts SET
                    title = coalesce(new.title, ''),
                    summary = coalesce(new.summary, ''),
                    content_text = coalesce(new.content_text, '')
                WHERE rowid = new.rowid;
            END;
            """)
    }

    // MARK: - Seed

    private func seedIfNeeded() throws {
        try dbQueue.write { db in
            let count = try PitCollection.fetchCount(db)
            guard count == 0 else { return }
            let now = Date().timeIntervalSince1970
            let presets: [(String, String, AllowedType, String, Int, Bool)] = [
                ("Inbox",  "未分类内容的兜底集合", .any,   "#8E8E93", 0, true),
                ("Links",  "网页链接收藏",         .link,  "#0A84FF", 1, false),
                ("Images", "图片与截图",           .image, "#FF375F", 2, false),
                ("Notes",  "文字笔记",             .text,  "#FFD60A", 3, false),
                ("Videos", "视频素材",             .video, "#BF5AF2", 4, false),
            ]
            for (name, desc, type, color, sort, isInbox) in presets {
                let collection = PitCollection(
                    id: UUID().uuidString,
                    name: name,
                    collectionDescription: desc,
                    allowedType: type,
                    color: color,
                    sort: sort,
                    isInbox: isInbox,
                    createdAt: now)
                try collection.insert(db)
            }
        }
    }
}
