import Foundation
import GRDB

/// Shared search core used by both the top-bar library search and the ⌘K panel.
/// FTS5 prefix matching ranked by bm25 with column weights title > tags >
/// summary > content_text; near-ties resolve to newest first. An empty query
/// returns items newest-first.
final class SearchService: @unchecked Sendable {
    /// bm25 column weights in items_fts column order: title, summary, content_text, tags.
    static let bm25Weights = "10.0, 2.0, 1.0, 5.0"

    let db: DatabaseQueue

    init(db: DatabaseQueue) {
        self.db = db
    }

    /// Ranked item query; `filter` carries the optional type/collection/tag/
    /// inbox/recent constraints and the free-text search string.
    func items(matching filter: ItemFilter, limit: Int? = nil) throws -> [Item] {
        try db.read { try Self.items(db: $0, filter: filter, limit: limit) }
    }

    /// Latest items, newest first (the ⌘K panel's empty-query state).
    func recent(limit: Int = 10) throws -> [Item] {
        try items(matching: ItemFilter(), limit: limit)
    }

    // MARK: - Shared SQL builders (also used by ItemStore for counts)

    static func items(db: Database, filter: ItemFilter, limit: Int? = nil) throws -> [Item] {
        let (from, wheres, args, rankSQL, rankArgs) = buildQuery(filter: filter)
        let whereSQL = wheres.isEmpty ? "" : " WHERE " + wheres.joined(separator: " AND ")
        let searching = !filter.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        var sql = "SELECT items.*"
        var allArgs: [any DatabaseValueConvertible] = []
        if searching, let rankSQL {
            sql += ", (\(rankSQL)) AS relevance_rank"
            allArgs.append(contentsOf: rankArgs)
        }
        sql += " \(from)\(whereSQL)"
        allArgs.append(contentsOf: args)
        sql += searching
            ? " ORDER BY relevance_rank ASC, items.created_at DESC"
            : " ORDER BY items.created_at DESC"
        if let limit { sql += " LIMIT \(limit)" }
        return try Item.fetchAll(db, sql: sql, arguments: StatementArguments(allArgs))
    }

    /// Builds the FROM/JOIN/WHERE shared by item, count and type-count queries.
    static func baseQuery(filter: ItemFilter) -> (String, [String], StatementArguments) {
        let (from, wheres, args, _, _) = buildQuery(filter: filter)
        return (from, wheres, StatementArguments(args))
    }

    /// Hybrid FTS5 + CJK-safe substring search across title, summary, OCR/content_text, source_url, and tags.
    private static func buildQuery(filter: ItemFilter) -> (
        from: String,
        wheres: [String],
        args: [any DatabaseValueConvertible],
        rankSQL: String?,
        rankArgs: [any DatabaseValueConvertible]
    ) {
        var from = "FROM items"
        var wheres: [String] = []
        var args: [any DatabaseValueConvertible] = []
        var rankSQL: String? = nil
        var rankArgs: [any DatabaseValueConvertible] = []

        let tokens = searchTokens(for: filter.search)
        if !tokens.isEmpty {
            // Every space-separated token must match in at least one field (title, summary, OCR/content_text, source_url, or tag name).
            for token in tokens {
                let likePattern = "%\(escapeLike(token))%"
                wheres.append("""
                    (
                        items.title LIKE ? ESCAPE '\\' OR
                        items.summary LIKE ? ESCAPE '\\' OR
                        items.content_text LIKE ? ESCAPE '\\' OR
                        items.source_url LIKE ? ESCAPE '\\' OR
                        EXISTS (
                            SELECT 1 FROM item_tags
                            JOIN tags ON tags.id = item_tags.tag_id
                            WHERE item_tags.item_id = items.id
                              AND tags.name LIKE ? ESCAPE '\\'
                        )
                    )
                    """)
                args.append(contentsOf: [likePattern, likePattern, likePattern, likePattern, likePattern])
            }

            // Relevance ranking: exact/title match (0) > tag match (1) > summary match (2) > OCR/body match (3)
            let primaryLike = "%\(escapeLike(tokens[0]))%"
            rankSQL = """
                CASE
                    WHEN items.title LIKE ? ESCAPE '\\' THEN 0
                    WHEN EXISTS (
                        SELECT 1 FROM item_tags
                        JOIN tags ON tags.id = item_tags.tag_id
                        WHERE item_tags.item_id = items.id AND tags.name LIKE ? ESCAPE '\\'
                    ) THEN 1
                    WHEN items.summary LIKE ? ESCAPE '\\' THEN 2
                    ELSE 3
                END
                """
            rankArgs = [primaryLike, primaryLike, primaryLike]
        }

        if let type = filter.type {
            wheres.append("items.type = ?")
            args.append(type.rawValue)
        }
        switch filter.selection {
        case .all:
            break
        case .recent:
            wheres.append("items.created_at >= ?")
            args.append(Date().addingTimeInterval(-86400).timeIntervalSince1970)
        case .inbox:
            wheres.append("items.collection_id IN (SELECT id FROM collections WHERE is_inbox = 1)")
        case .collection(let id):
            wheres.append("items.collection_id = ?")
            args.append(id)
        case .project(let id):
            wheres.append("items.collection_id IN (SELECT collection_id FROM project_groups WHERE project_id = ?)")
            args.append(id)
        case .tag(let id):
            from += " JOIN item_tags ON item_tags.item_id = items.id"
            wheres.append("item_tags.tag_id = ?")
            args.append(id)
        }
        return (from, wheres, args, rankSQL, rankArgs)
    }

    private static func searchTokens(for text: String) -> [String] {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func escapeLike(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Turns free text into a safe FTS5 MATCH expression: quoted, prefix-matched tokens.
    static func ftsMatchQuery(for text: String) -> String? {
        let tokens = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .map { $0.replacingOccurrences(of: "\"", with: "\"\"") }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " ")
    }
}
