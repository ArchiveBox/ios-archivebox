import Foundation
import Security

/// A saved destination. Identity survives credential rotation and display-name edits.
public struct ServerConfiguration: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let server: URL
    public let token: String
    // Optional fields preserve existing single-address Keychain records.
    private let alternatives: [URL]?
    public let collectionID: String?
    public var addresses: [URL] { [server] + (alternatives ?? []) }
    public var shortestAddress: URL {
        addresses.min { $0.absoluteString.count < $1.absoluteString.count } ?? server
    }
    /// nil selects the server's named Default persona. It never grants cookie-sync consent.
    public let persona: String?
    public init(id: String = UUID().uuidString.lowercased(), name: String = "", server: URL, token: String, persona: String? = nil,
                addresses: [URL] = [], collectionID: String? = nil) {
        self.id = id; self.name = name.isEmpty ? (server.host() ?? server.absoluteString) : name
        self.server = server; self.token = token; self.persona = persona
        var seen = Set([server])
        let others = addresses.filter { seen.insert($0).inserted }
        alternatives = others.isEmpty ? nil : others
        self.collectionID = collectionID
    }
    // Keep the saved origin and credentials intact when presenting the
    // same device under its loopback IP or ArchiveBox's local API name.
    public var isLocalhost: Bool {
        guard let host = server.host()?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost")
    }
    public var displayName: String { isLocalhost ? "Localhost" : (shortestAddress.host() ?? shortestAddress.absoluteString) }

    public func menuLabel(in servers: [Self]) -> String {
        guard isLocalhost else { return shortestAddress.absoluteString }
        // Two local collections can run on separate ports. Keep their full origins distinct.
        return servers.contains { $0.id != id && $0.isLocalhost } ? "Localhost · \(server.absoluteString)" : "Localhost"
    }
    public var hasAPIKey: Bool { !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    enum CodingKeys: String, CodingKey {
        case id, name, server, token, persona, alternatives
        // Match the other clients. The old collectionID field was a cookie
        // suffix shared by some installs, so it must never authorize aliases.
        case collectionID = "collectionId"
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(server, forKey: .server)
        try values.encode(token, forKey: .token)
        try values.encode(persona, forKey: .persona)
        try values.encodeIfPresent(alternatives, forKey: .alternatives)
        try values.encodeIfPresent(collectionID, forKey: .collectionID)
    }

}

public struct ServerRegistry: Codable, Sendable, Equatable {
    public var schema_version = 1
    public var servers: [ServerConfiguration] = []
    public var active_server_id: String?
    public var default_server_ids: [String] = []
    public init() {}
    public var active_server: ServerConfiguration? { servers.first { $0.id == active_server_id } }
    public var default_servers: [ServerConfiguration] {
        default_server_ids.compactMap { id in servers.first { $0.id == id } }
    }
    // A share destination also selects the collection to open in the app.
    // Browsing alone still changes only active_server_id.
    public mutating func selectDefaultServer(_ id: String) {
        active_server_id = id
        default_server_ids = [id]
    }

    public mutating func upsert(_ configuration: ServerConfiguration) {
        if let index = servers.firstIndex(where: { $0.id == configuration.id }) {
            servers[index] = configuration
        } else {
            if servers.isEmpty { selectDefaultServer(configuration.id) }
            servers.append(configuration)
        }
    }
    public mutating func remove(_ id: String) {
        servers.removeAll { $0.id == id }
        default_server_ids.removeAll { $0 == id }
        if active_server_id == id { active_server_id = servers.first?.id }
    }
    enum CodingKeys: String, CodingKey { case schema_version, servers, active_server_id, default_server_ids }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schema_version, forKey: .schema_version)
        try values.encode(servers, forKey: .servers)
        try values.encode(active_server_id, forKey: .active_server_id)
        try values.encode(default_server_ids, forKey: .default_server_ids)
    }
    public func validate() throws {
        let ids = Set(servers.map(\.id))
        guard schema_version == 1, ids.count == servers.count,
              servers.allSatisfy({ UUID(uuidString: $0.id)?.uuidString.lowercased() == $0.id && ["http", "https"].contains($0.server.scheme ?? "") && $0.server.host() != nil && $0.server.user() == nil && $0.server.password() == nil && $0.server.query() == nil && $0.server.fragment() == nil }),
              servers.allSatisfy({ saved in saved.addresses.dropFirst().allSatisfy { url in
                  (try? ServerAddress.normalize(url.absoluteString)) == url
              } }),
              active_server_id.map({ ids.contains($0) }) ?? true,
              Set(default_server_ids).count == default_server_ids.count,
              default_server_ids.allSatisfy({ ids.contains($0) }) else {
            throw ArchiveBoxError.message("Saved server settings are invalid or from an unsupported version.")
        }
    }
}

/// One atomic, device-only Keychain registry shared with the app extensions.
/// Submitted URLs, receipts, and browser sessions remain in memory.
public struct ConfigurationStore: Sendable {
    private let item: KeychainItem
    private let accessGroup: String
    public init(accessGroup: String) {
        self.accessGroup = accessGroup
        item = KeychainItem(service: "io.archivebox.configuration", account: "server_registry", accessGroup: accessGroup)
    }
    public func load() throws -> ServerRegistry {
        guard let data = try item.load() else { return ServerRegistry() }
        let registry = try JSONDecoder().decode(ServerRegistry.self, from: data)
        try registry.validate()
        return registry
    }
    public func save(_ registry: ServerRegistry) throws {
        try registry.validate()
        let removed = try load().servers.filter { old in !registry.servers.contains { $0.id == old.id } }
        try item.save(JSONEncoder().encode(registry))
        for server in removed { try tagItem(server.id).clear() }
    }
    public func clear() throws {
        for server in try load().servers { try tagItem(server.id).clear() }
        try item.clear()
    }

    // Share-extension preferences must be forgettable by the containing app,
    // so server-scoped suggestions live in the same shared Keychain group.
    private func tagItem(_ id: String) -> KeychainItem {
        KeychainItem(service: "io.archivebox.recent-tags", account: id, accessGroup: accessGroup)
    }
    public func recentTags(serverID: String, adding tags: [String] = []) throws -> [String] {
        guard try load().servers.contains(where: { $0.id == serverID }) else { return [] }
        let item = tagItem(serverID)
        let previous = try item.load().map { try JSONDecoder().decode([String].self, from: $0) } ?? []
        guard !tags.isEmpty else { return previous }
        let recent = Array(ArchiveTags.normalize(Array(tags.reversed()) + previous).prefix(2))
        try item.save(JSONEncoder().encode(recent))
        return recent
    }
}

/// Shared Keychain mechanics; each caller chooses its own service/account scope.
/// The client/extensions use a shared data-protection group. The independently
/// signed server companion keeps a collection-scoped item in its own Keychain.
public struct KeychainItem: Sendable {
    private let service: String
    private let account: String
    private let accessGroup: String?
    public init(service: String, account: String, accessGroup: String? = nil) {
        self.service = service; self.account = account; self.accessGroup = accessGroup
    }

    private var query: [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public func load() throws -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw ArchiveBoxError.message("Saved settings could not be read.") }
        return data
    }

    public func save(_ data: Data) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil))
        } else { try check(status) }
    }

    public func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let detail: String
            switch status {
            case errSecInteractionNotAllowed:
                detail = "Unlock your device and try again."
            case errSecMissingEntitlement:
                detail = "This build is missing permission to access secure settings. Reinstall ArchiveBox with correct signing."
            default:
                detail = SecCopyErrorMessageString(status, nil) as String? ?? "Keychain access failed."
            }
            throw ArchiveBoxError.message("Could not access secure settings (\(status)). \(detail)")
        }
    }
}
