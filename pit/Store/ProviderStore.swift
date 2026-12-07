import Foundation
import GRDB

/// CRUD for AI providers, their models, and feature routing.
/// API keys live in the Keychain (see KeychainKeys); the DB only stores the
/// account name in `providers.keychain_key`.
final class ProviderStore: @unchecked Sendable {
    static let didChangeNotification = Notification.Name("ProviderStoreDidChange")

    let db: DatabaseQueue

    init(db: DatabaseQueue) {
        self.db = db
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    // MARK: - Providers

    func providers() throws -> [Provider] {
        try db.read { try Provider.order(Column("created_at")).fetchAll($0) }
    }

    func provider(id: String) throws -> Provider? {
        try db.read { try Provider.fetchOne($0, key: id) }
    }

    /// Creates a provider; `keychainKey` mirrors the Keychain account (the id).
    @discardableResult
    func createProvider(name: String, kind: ProviderKind, baseURL: String?, apiKey: String?) throws -> Provider {
        let provider = Provider(
            id: UUID().uuidString,
            name: name,
            kind: kind,
            baseURL: baseURL,
            keychainKey: nil,
            createdAt: Date().timeIntervalSince1970)
        try db.write { try provider.insert($0) }
        if let apiKey, !apiKey.isEmpty {
            try KeychainKeys.setKey(apiKey, for: provider.id)
            try db.write { db in
                try db.execute(sql: "UPDATE providers SET keychain_key = ? WHERE id = ?",
                               arguments: [provider.id, provider.id])
            }
        }
        notifyChange()
        return provider
    }

    func updateProvider(_ provider: Provider) throws {
        try db.write { try provider.update($0) }
        notifyChange()
    }

    /// Replaces the provider's API key; empty string deletes it.
    func updateAPIKey(_ key: String, for providerID: String) throws {
        if key.isEmpty {
            KeychainKeys.deleteKey(for: providerID)
            try db.write { db in
                try db.execute(sql: "UPDATE providers SET keychain_key = NULL WHERE id = ?",
                               arguments: [providerID])
            }
        } else {
            try KeychainKeys.setKey(key, for: providerID)
            try db.write { db in
                try db.execute(sql: "UPDATE providers SET keychain_key = ? WHERE id = ?",
                               arguments: [providerID, providerID])
            }
        }
        notifyChange()
    }

    /// Deletes the provider row (models cascade, routes reset to NULL) and its key.
    func deleteProvider(id: String) throws {
        KeychainKeys.deleteKey(for: id)
        try db.write { try Provider.deleteOne($0, key: id) }
        notifyChange()
    }

    // MARK: - Models

    func models(for providerID: String) throws -> [ProviderModel] {
        try db.read {
            try ProviderModel
                .filter(Column("provider_id") == providerID)
                .order(Column("is_default").desc, Column("model"))
                .fetchAll($0)
        }
    }

    @discardableResult
    func addModel(providerID: String, model: String) throws -> ProviderModel {
        let isFirst = try models(for: providerID).isEmpty
        let record = ProviderModel(
            id: UUID().uuidString,
            providerID: providerID,
            model: model,
            isDefault: isFirst,
            capImg: false,
            capVid: false,
            capAud: false)
        try db.write { try record.insert($0) }
        notifyChange()
        return record
    }

    func updateModel(_ model: ProviderModel) throws {
        try db.write { try model.update($0) }
        notifyChange()
    }

    func setDefaultModel(providerID: String, modelID: String) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE provider_models SET is_default = 0 WHERE provider_id = ?",
                           arguments: [providerID])
            try db.execute(sql: "UPDATE provider_models SET is_default = 1 WHERE id = ?",
                           arguments: [modelID])
        }
        notifyChange()
    }

    func deleteModel(id: String) throws {
        try db.write { try ProviderModel.deleteOne($0, key: id) }
        notifyChange()
    }

    // MARK: - Feature routes

    func route(for feature: Feature) throws -> FeatureRoute? {
        try db.read { try FeatureRoute.fetchOne($0, key: feature.rawValue) }
    }

    /// Upserts a binding; nil provider unbinds the feature.
    func setRoute(feature: Feature, providerID: String?, model: String?) throws {
        let route = FeatureRoute(feature: feature, providerID: providerID, model: model)
        try db.write { try route.save($0) }
        notifyChange()
    }

    /// Fully resolved binding for a feature. Nil when unbound, dangling, or the
    /// provider row is gone. `modelRecord` is nil when the model string has no
    /// provider_models row (then no capability flags are known).
    func resolvedRoute(for feature: Feature) throws
        -> (provider: Provider, model: String, modelRecord: ProviderModel?)? {
        guard let route = try route(for: feature),
              let providerID = route.providerID,
              let model = route.model,
              let provider = try provider(id: providerID) else { return nil }
        let record = try db.read {
            try ProviderModel
                .filter(Column("provider_id") == providerID && Column("model") == model)
                .fetchOne($0)
        }
        return (provider, model, record)
    }
}
