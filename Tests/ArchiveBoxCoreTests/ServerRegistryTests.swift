import Foundation
import Testing
@testable import ArchiveBoxCore

@Test func browsingSelectionDoesNotChangeSubmissionDefaults() throws {
    let home = ServerConfiguration(server: ServerAddress.localAPI, token: "home-key", persona: "Personal")
    let work = ServerConfiguration(server: URL(string: "https://work.example")!, token: "work-key", persona: "Work")
    var registry = ServerRegistry()
    registry.upsert(home)
    registry.upsert(work)
    #expect(registry.servers.map { $0.menuLabel(in: registry.servers) } == ["Localhost", work.server.absoluteString])
    for address in ["http://127.0.0.1:5797", "http://localhost:8000", "http://[::1]:8000"] {
        let other = ServerConfiguration(server: try #require(URL(string: address)), token: "")
        #expect(other.displayName == "Localhost")
        #expect(other.menuLabel(in: [home, other]) == "Localhost · \(address)")
    }
    registry.active_server_id = work.id
    #expect(registry.default_servers == [home])
    #expect(registry.active_server == work)
    #expect(try JSONDecoder().decode(ServerRegistry.self, from: JSONEncoder().encode(registry)) == registry)
    registry.remove(work.id)
    #expect(registry.active_server == home)
    #expect(registry.default_servers == [home])
    registry.remove(home.id)
    #expect(registry.default_servers.isEmpty)
    #expect(registry.active_server == nil)
}

@Test func updatingCredentialsPreservesServerIdentityAndOtherProfiles() throws {
    let home = ServerConfiguration(server: URL(string: "https://home.example")!, token: "old", persona: "Personal")
    let work = ServerConfiguration(server: URL(string: "https://work.example")!, token: "work", persona: "Work")
    var registry = ServerRegistry()
    registry.upsert(home)
    registry.upsert(work)
    let updated = ServerConfiguration(id: home.id, name: "Home", server: home.server, token: "new", persona: "Other")
    registry.upsert(updated)
    #expect(registry.servers.count == 2)
    #expect(registry.default_servers == [updated])
    #expect(registry.servers.first { $0.id == work.id } == work)
}

@Test func canonicalRegistrySchemaMatchesTheOtherClients() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "docs/server_registry.example.json"))
    let registry = try JSONDecoder().decode(ServerRegistry.self, from: data)
    try registry.validate()
    #expect(registry.active_server?.name == "Work")
    #expect(registry.default_servers.map(\.name) == ["Home"])
    let source = try JSONSerialization.jsonObject(with: data) as! NSDictionary
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registry)) as! NSDictionary
    #expect(source == encoded)
    var invalid = registry
    invalid.default_server_ids = ["unknown"]
    #expect(throws: (any Error).self) { try invalid.validate() }
    invalid = registry
    invalid.schema_version = 2
    #expect(throws: (any Error).self) { try invalid.validate() }
}

@Test func choosingAShareServerUpdatesBrowsingAndSubmissionTogether() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "docs/server_registry.example.json"))
    var registry = try JSONDecoder().decode(ServerRegistry.self, from: data)
    let profiles = registry.servers
    for profile in profiles {
        registry.selectDefaultServer(profile.id)
        try registry.validate()
        #expect(registry.active_server == profile)
        #expect(registry.default_servers == [profile])
        #expect(registry.servers == profiles)
    }
}

@Test func legacyCookieIdentifiersCannotAuthorizeSavedAlternatives() throws {
    let original = ServerAddress.localAPI
    let alternate = ServerAddress.localServer
    let configuration = ServerConfiguration(server: original, token: "saved", addresses: [alternate])
    var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
    // Existing installs stored the CSRF cookie suffix in collectionID.
    // Even a suffix that looks like a valid fingerprint is not proof.
    fields["collectionID"] = String(repeating: "a", count: 32)
    let saved = try JSONDecoder().decode(ServerConfiguration.self, from: JSONSerialization.data(withJSONObject: fields))
    #expect(saved.collectionID == nil)
    #expect(saved == configuration)
}
