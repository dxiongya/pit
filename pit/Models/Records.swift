import Foundation
import GRDB

// MARK: - Enums (stored as raw TEXT values, matching SPEC schema)

enum ItemType: String, Codable, DatabaseValueConvertible, CaseIterable {
    case image, video, link, text
}

enum ItemStatus: String, Codable, DatabaseValueConvertible {
    case pending, enriching, done, failed
}

/// `any` is reserved for the special Inbox collection.
enum AllowedType: String, Codable, DatabaseValueConvertible, CaseIterable {
    case image, video, link, text, any
}

enum TagSource: String, Codable, DatabaseValueConvertible {
    case ai, user
}

enum ProviderKind: String, Codable, DatabaseValueConvertible, CaseIterable {
    case anthropic, openai, gemini, openaiCompat = "openai_compat"
}

enum Feature: String, Codable, DatabaseValueConvertible, CaseIterable {
    case understand, classify
}

// MARK: - Records

/// Named `PitCollection` to avoid shadowing `Swift.Collection`.
struct PitCollection: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var collectionDescription: String
    var allowedType: AllowedType
    var color: String
    var sort: Int
    var isInbox: Bool
    var createdAt: TimeInterval

    static let databaseTableName = "collections"

    enum CodingKeys: String, CodingKey {
        case id, name, color, sort
        case collectionDescription = "description"
        case allowedType = "allowed_type"
        case isInbox = "is_inbox"
        case createdAt = "created_at"
    }
}

struct Item: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var type: ItemType
    var contentText: String?
    var filePath: String?
    var thumbPath: String?
    var sourceURL: String?
    var title: String?
    var summary: String?
    var collectionID: String?
    var status: ItemStatus
    var createdAt: TimeInterval
    var updatedAt: TimeInterval

    static let databaseTableName = "items"

    enum CodingKeys: String, CodingKey {
        case id, type, title, summary, status
        case contentText = "content_text"
        case filePath = "file_path"
        case thumbPath = "thumb_path"
        case sourceURL = "source_url"
        case collectionID = "collection_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var fileURL: URL? { filePath.map(URL.init(fileURLWithPath:)) }
    var thumbURL: URL? { thumbPath.map(URL.init(fileURLWithPath:)) }
}

struct PitTag: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var color: String?

    static let databaseTableName = "tags"
}

struct ItemTag: Codable, Hashable, FetchableRecord, PersistableRecord {
    var itemID: String
    var tagID: String
    var source: TagSource

    static let databaseTableName = "item_tags"

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case tagID = "tag_id"
        case source
    }
}

struct Provider: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var kind: ProviderKind
    var baseURL: String?
    var keychainKey: String?
    var createdAt: TimeInterval

    static let databaseTableName = "providers"

    enum CodingKeys: String, CodingKey {
        case id, name, kind
        case baseURL = "base_url"
        case keychainKey = "keychain_key"
        case createdAt = "created_at"
    }
}

struct ProviderModel: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var providerID: String
    var model: String
    var isDefault: Bool
    var capImg: Bool
    var capVid: Bool
    var capAud: Bool

    static let databaseTableName = "provider_models"

    enum CodingKeys: String, CodingKey {
        case id, model
        case providerID = "provider_id"
        case isDefault = "is_default"
        case capImg = "cap_img"
        case capVid = "cap_vid"
        case capAud = "cap_aud"
    }
}

struct FeatureRoute: Codable, Hashable, FetchableRecord, PersistableRecord {
    var feature: Feature
    var providerID: String?
    var model: String?

    static let databaseTableName = "feature_routes"

    enum CodingKeys: String, CodingKey {
        case feature
        case providerID = "provider_id"
        case model
    }
}
