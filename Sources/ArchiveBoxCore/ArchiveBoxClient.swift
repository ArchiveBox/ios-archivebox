import Foundation

// A native client must not forward tokens (including JSON-body tokens) through redirects.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class ArchiveBoxClient: Sendable {
    private let session: URLSession

    public init(discoveryTimeout: TimeInterval? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = discoveryTimeout ?? 15
        configuration.timeoutIntervalForResource = discoveryTimeout ?? 30
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Select the destination before starting an operation. In particular,
    /// never replay a write when its response was lost after acceptance.
    public func resolve(_ configuration: ServerConfiguration, preferCurrent: Bool = false) async throws -> ServerConfiguration {
        guard configuration.addresses.count > 1 else { return configuration }
        let expected = configuration.collectionID?.wholeMatch(of: /[a-f0-9]{32}/).map { String($0.output) }
        if configuration.hasAPIKey && expected == nil {
            // An older server can still authenticate at its own address.
            // Until that login verifies the new header, keep the key there.
            if preferCurrent { try await healthCheck(server: configuration.server) }
            return configuration
        }
        // Keep an active browser on its current origin while healthy. Probe
        // alternatives without credentials before sending a single request.
        if preferCurrent {
            do {
                let id = try await collectionID(at: configuration.server)
                if expected == nil || expected == id { return configuration }
            } catch { try Task.checkCancellation() }
        }
        typealias Match = (URL, String?)
        let result = await withTaskGroup(of: Match?.self, returning: Match?.self) { group in
            for address in configuration.addresses {
                if preferCurrent && address == configuration.server { continue }
                if configuration.server.scheme == "https" && address.scheme != "https" { continue }
                group.addTask {
                    do {
                        let id = try await self.collectionID(at: address)
                        guard expected == nil || expected == id else { return nil }
                        return (address, id)
                    } catch { return nil }
                }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
        try Task.checkCancellation()
        guard let (url, id) = result else { throw ArchiveBoxError.message("Couldn’t reach this archive at any saved address.") }
        return ServerConfiguration(id: configuration.id, name: configuration.name, server: url,
            token: configuration.token, persona: configuration.persona, addresses: configuration.addresses, collectionID: id)
    }

    /// nil means a healthy ArchiveBox predating the collection header.
    /// Failed probes must never be confused with a successful legacy response.
    public func collectionID(at server: URL) async throws -> String? {
        var request = URLRequest(url: server.appending(path: "health/"), timeoutInterval: 4)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "X-ArchiveBox-Health") == "OK" else {
            throw ArchiveBoxError.message("The server returned an invalid ArchiveBox health response.")
        }
        guard let value = http.value(forHTTPHeaderField: "X-ArchiveBox-Collection") else { return nil }
        guard value.wholeMatch(of: /[a-f0-9]{32}/) != nil else {
            throw ArchiveBoxError.message("The server returned an invalid ArchiveBox collection ID.")
        }
        return value
    }

    public func discoverServer(_ input: String) async throws -> URL {
        let candidates = try ServerAddress.candidates(for: input)
        var failures: [String] = []
        for server in candidates {
            try Task.checkCancellation()
            do {
                let data = try await request(server, path: "api/v1/openapi.json")
                let schema = try JSONDecoder().decode(APISchema.self, from: data)
                guard schema.info.title.localizedCaseInsensitiveContains("archivebox"),
                      schema.paths.keys.contains(where: { $0.hasSuffix("/cli/add") }),
                      schema.paths.keys.contains(where: { $0.hasSuffix("/auth/check_api_token") }) else {
                    throw ArchiveBoxError.message("This address does not expose the ArchiveBox submission API.")
                }
                return server
            } catch is CancellationError { throw CancellationError() }
            catch {
                if Task.isCancelled { throw CancellationError() }
                failures.append("\(server.host() ?? server.absoluteString): \(error.localizedDescription)")
            }
        }
        throw ArchiveBoxError.message("Could not connect to the ArchiveBox API. Check the address and your Wi-Fi or VPN.\n\n" + failures.joined(separator: "\n"))
    }

    /// Check availability after `discoverServer` has verified the API capabilities.
    /// The long-standing "OK" body also works with older servers that do not send
    /// the newer health marker header; availability alone does not verify the API.
    public func healthCheck(server: URL) async throws {
        let data = try await request(server, path: "health/")
        guard data == Data("OK".utf8) else {
            throw ArchiveBoxError.message("The server returned an invalid ArchiveBox health response.")
        }
    }

    public func testToken(server: URL, token: String) async throws {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArchiveBoxError.message("Enter your API key.")
        }
        let body = try JSONEncoder().encode(TokenRequest(token: token))
        let data = try await request(server, path: "api/v1/auth/check_api_token", body: body)
        try Self.validateTokenResponse(data)
    }

    // Only call after request() accepts the HTTP status. Missing or contradictory
    // protocol fields must not be treated as a confirmed credential rejection.
    static func validateTokenResponse(_ data: Data) throws {
        let result = try JSONDecoder().decode(TokenResponse.self, from: data)
        if result.success == false, result.user_id == nil, result.username == nil {
            throw APIKeyValidationError.rejected
        }
        guard result.success == true, let userID = result.user_id, !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArchiveBoxError.message("The server returned an incomplete API key validation response. Try again.")
        }
    }

    public func browserSession(server: URL, token: String) async throws -> BrowserSession {
        let data = try await request(server, path: "api/v1/auth/browser_session", body: Data("{}".utf8), token: token)
        return try JSONDecoder().decode(BrowserSession.self, from: data)
    }

    public func personas(server: URL, token: String, site: String? = nil) async throws -> [ServerPersona] {
        var personas: [ServerPersona] = []
        while true {
            let data = try await request(server, path: "api/v1/personas/personas", token: token,
                                         query: [URLQueryItem(name: "offset", value: String(personas.count))] +
                                            (site.map { [URLQueryItem(name: "site", value: $0)] } ?? []))
            let page = try JSONDecoder().decode(PersonaPage.self, from: data)
            personas += page.items
            if personas.count >= page.total_items { return personas }
            guard !page.items.isEmpty else {
                throw ArchiveBoxError.message("The server returned an incomplete persona list. Refresh to try again.")
            }
        }
    }

    public func sidebarProgress(server: URL, cookie: String) async throws -> SidebarProgress {
        // Use the existing short-lived progress sample shared by monitor polls.
        let data = try await request(server, path: "progress.json",
                                     query: [URLQueryItem(name: "poll", value: "1"),
                                             URLQueryItem(name: "collection", value: "1")], cookie: cookie)
        return try JSONDecoder().decode(SidebarProgress.self, from: data)
    }

    public func search(query: String, limit: Int = 20, configuration: ServerConfiguration) async throws -> [ArchiveSnapshot] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ArchiveBoxError.message("Enter something to search for.") }
        return try await snapshots(query: query, limit: limit, configuration: configuration)
    }

    public func snapshots(query: String = "", limit: Int = 50, configuration: ServerConfiguration) async throws -> [ArchiveSnapshot] {
        let configuration = try await resolve(configuration)
        // Match the API's page-size ceiling; request one bounded result set so a
        // Shortcut cannot accidentally download the user's entire collection.
        guard (1...500).contains(limit) else { throw ArchiveBoxError.message("Choose between 1 and 500 results.") }
        let data = try await request(configuration.server, path: "api/v1/core/snapshots", token: configuration.token,
                                     query: [URLQueryItem(name: "search", value: query),
                                             URLQueryItem(name: "limit", value: String(limit))])
        return try JSONDecoder().decode(SnapshotPage.self, from: data).items
    }

    public func snapshot(id: String, configuration: ServerConfiguration) async throws -> ArchiveSnapshot {
        let configuration = try await resolve(configuration)
        guard ArchiveRoute.isSnapshotID(id) else { throw ArchiveBoxError.message("Invalid archived page identifier.") }
        let data = try await request(configuration.server, path: "api/v1/core/snapshot/\(id)", token: configuration.token,
                                     query: [URLQueryItem(name: "with_archiveresults", value: "false")])
        return try JSONDecoder().decode(ArchiveSnapshot.self, from: data)
    }

    public func submit(urls: [URL], configuration: ServerConfiguration, depth: Int = 0,
                       tags: [String] = [], onlyNew: Bool? = nil, available: [ServerPersona]? = nil) async throws -> SubmissionReceipt {
        let configuration = try await resolve(configuration)
        guard (0...4).contains(depth) else { throw ArchiveBoxError.message("Choose a crawl depth between 0 and 4.") }
        guard !urls.isEmpty, urls.allSatisfy({ SharedLinks.isWebURL($0) }) else {
            throw ArchiveBoxError.message("Share an http:// or https:// link to ArchiveBox.")
        }
        if let selected = configuration.persona, selected != "Anonymous" {
            var choices = available
            if choices == nil { choices = try await personas(server: configuration.server, token: configuration.token) }
            guard choices?.contains(where: { $0.name == selected }) == true else {
                throw ArchiveBoxError.message("The saved persona is no longer available. Choose a persona in the ArchiveBox app and save your settings again.")
            }
        }
        let submission = AddRequest(urls: urls.map(\.absoluteString), persona: configuration.persona ?? "Default",
                                    depth: depth, tag: ArchiveTags.normalize(tags).joined(separator: ","), only_new: onlyNew)
        let body = try JSONEncoder().encode(submission)
        let data = try await request(configuration.server, path: "api/v1/cli/add", body: body, token: configuration.token)
        let response = try JSONDecoder().decode(AddResponse.self, from: data)
        guard response.success, response.errors?.isEmpty != false, let result = response.result,
              result.confirms(urls: urls) else {
            throw ArchiveBoxError.message("The server did not confirm the submission. Check your ArchiveBox server before trying again.")
        }
        return SubmissionReceipt(server_id: configuration.id, crawl_id: result.crawl_id, queued_urls: result.queued_urls, supports_crawl_edits: result.supports_crawl_edits)
    }

    public func submitAgentTask(_ task: String, url: URL, for receipt: SubmissionReceipt, configuration: ServerConfiguration) async throws -> URL {
        let configuration = try await resolve(configuration)
        guard receipt.server_id == configuration.id, !receipt.crawl_id.isEmpty, receipt.queued_urls.contains(url.absoluteString) else {
            throw ArchiveBoxError.message("The server did not confirm this capture.")
        }
        let prompt = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...8000).contains(prompt.unicodeScalars.count) else {
            throw ArchiveBoxError.message("Enter a task of 1–8000 characters.")
        }
        // /cli/add queues work. Like the popup, resolve the actual snapshot via
        // the idempotent metadata POST, even when ONLY_NEW reuses an older copy.
        // Leave tags to the crawl so this lookup cannot overwrite later edits.
        let metadata = try JSONEncoder().encode(["url": url.absoluteString, "crawl_id": receipt.crawl_id])
        let capture = try await request(configuration.server, path: "api/v1/core/snapshots", body: metadata, token: configuration.token)
        let snapshot = try JSONDecoder().decode(ArchiveSnapshot.self, from: capture)
        guard ArchiveRoute.isSnapshotID(snapshot.id), snapshot.url == url else {
            throw ArchiveBoxError.message("The server did not confirm this capture.")
        }
        let body = try JSONEncoder().encode(["snapshot_id": snapshot.id, "task": prompt])
        let data = try await request(configuration.server, path: "api/v1/agent/tasks/", body: body, token: configuration.token)
        let result = try JSONDecoder().decode(AgentTaskReceipt.self, from: data)
        guard result.snapshot_id.replacingOccurrences(of: "-", with: "") == snapshot.id.replacingOccurrences(of: "-", with: ""),
              result.session_id.wholeMatch(of: /ses_[A-Za-z0-9]+/) != nil,
              SharedLinks.isWebURL(result.session_url), result.session_url.path == "/admin/agent",
              result.session_url.query() == "session=\(result.session_id)" else {
            throw ArchiveBoxError.message("Invalid AI task response from server.")
        }
        // Use the authenticated admin origin, including on split API/admin servers.
        return configuration.server.appending(path: "admin/agent/").appending(queryItems: [
            URLQueryItem(name: "session", value: result.session_id),
        ])
    }

    public func restartCrawl(_ receipt: SubmissionReceipt, configuration: ServerConfiguration,
                             depth: Int, persona: String?) async throws -> Bool {
        let destination = try await resolve(configuration)
        guard receipt.server_id == destination.id, ArchiveRoute.isSnapshotID(receipt.crawl_id), (0...4).contains(depth) else {
            throw ArchiveBoxError.message("Invalid crawl for this server.")
        }
        let body = try JSONEncoder().encode(ShareEdit(max_depth: depth, persona: persona))
        let data = try await request(destination.server, path: "api/v1/crawls/crawl/\(receipt.crawl_id)",
                                     body: body, token: destination.token, method: "PATCH")
        let result = try JSONDecoder().decode(ShareEditResponse.self, from: data)
        guard result.id == receipt.crawl_id, result.max_depth == depth, result.accepted,
              persona == nil || result.persona_name == persona else {
            throw ArchiveBoxError.message("Server did not confirm the crawl update.")
        }
        return result.delete_existing_snapshots
    }

    public func updateTags(_ tags: [String], for receipt: SubmissionReceipt, configuration: ServerConfiguration) async throws {
        let configuration = try await resolve(configuration)
        let crawl_id = receipt.crawl_id
        guard receipt.server_id == configuration.id, !crawl_id.isEmpty else {
            throw ArchiveBoxError.message("The server did not return a crawl ID for updating tags.")
        }
        let tags = ArchiveTags.normalize(tags)
        if receipt.supports_crawl_edits != true {
            return try await updateLegacyTags(tags, crawl: crawl_id, configuration: configuration)
        }
        let body = try JSONEncoder().encode(ShareEdit(tags: tags))
        let data = try await request(configuration.server, path: "api/v1/crawls/crawl/\(crawl_id)",
                                     body: body, token: configuration.token, method: "PATCH")
        let result = try JSONDecoder().decode(ShareEditResponse.self, from: data)
        guard result.id == crawl_id, result.accepted,
              Set(ArchiveTags.normalize([result.tags_str]).map { $0.lowercased() }) == Set(tags.map { $0.lowercased() }) else {
            throw ArchiveBoxError.message("The server did not confirm the tag update.")
        }
    }

    // 0.9.77 and rc113–rc115 only apply tags to future snapshots. Change the crawl
    // first so new snapshots inherit them, then patch just its existing children.
    // Remove after ArchiveBox >=1.0.0 has been released for more than one year.
    private func updateLegacyTags(_ tags: [String], crawl: String, configuration: ServerConfiguration) async throws {
        struct LegacyCrawl: Decodable { let id: String; let tags_str: String }
        let body = try JSONEncoder().encode(["tags": tags])
        let failure = ArchiveBoxError.message("The server did not confirm the tag update.")
        let data = try await request(configuration.server, path: "api/v1/crawls/crawl/\(crawl)",
                                     body: body, token: configuration.token, method: "PATCH")
        let result = try JSONDecoder().decode(LegacyCrawl.self, from: data)
        func matches(_ values: [String]) -> Bool {
            Set(values.map { $0.lowercased() }) == Set(tags.map { $0.lowercased() })
        }
        guard result.id == crawl, matches(ArchiveTags.normalize([result.tags_str])) else { throw failure }
        var offset = 0
        while true {
            let data = try await request(configuration.server, path: "api/v1/core/snapshots", token: configuration.token,
                                         query: [.init(name: "crawl_id", value: crawl), .init(name: "offset", value: String(offset)),
                                                 .init(name: "limit", value: "100")])
            let page = try JSONDecoder().decode(SnapshotPage.self, from: data)
            for item in page.items {
                guard item.crawl_id == crawl, ArchiveRoute.isSnapshotID(item.id) else { throw failure }
                if matches(item.tags) { continue }
                let updated = try await request(configuration.server, path: "api/v1/core/snapshot/\(item.id)",
                                                body: body, token: configuration.token, method: "PATCH")
                let saved = try JSONDecoder().decode(ArchiveSnapshot.self, from: updated)
                guard saved.id == item.id, saved.crawl_id == crawl, matches(saved.tags) else { throw failure }
            }
            offset += page.items.count
            if offset >= page.total_items { return }
            guard !page.items.isEmpty else { throw failure }
        }
    }

    public func removeSubmission(_ receipt: SubmissionReceipt, configuration: ServerConfiguration) async throws {
        let configuration = try await resolve(configuration)
        let crawl_id = receipt.crawl_id
        guard receipt.server_id == configuration.id, !crawl_id.isEmpty else {
            throw ArchiveBoxError.message("The server did not return a crawl ID for removal.")
        }
        // Delete only the crawl returned by this share, never all captures of its URL.
        // The server cancels its workers before removing its snapshots.
        let data = try await request(configuration.server, path: "api/v1/crawls/crawl/\(crawl_id)",
                                     token: configuration.token, method: "DELETE")
        let result = try JSONDecoder().decode(RemovalResponse.self, from: data)
        guard result.success, result.crawl_id == crawl_id else {
            throw ArchiveBoxError.message("The server did not confirm removal. Check your archive before trying again.")
        }
    }

    private func request(_ server: URL, path: String, body: Data? = nil, token: String? = nil, query: [URLQueryItem] = [], cookie: String? = nil, method: String? = nil) async throws -> Data {
        var request = URLRequest(url: server.appending(path: path).appending(queryItems: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let method { request.httpMethod = method }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // Siri entity queries send errors across XPC, including during app
            // launch. URLSession's diagnostic userInfo can contain NWPath,
            // which cannot be securely encoded and crashes the app. Preserve
            // the error code and message without the process-local diagnostics.
            throw NSError(domain: NSURLErrorDomain, code: error.code.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
        }
        guard let http = response as? HTTPURLResponse else { throw ArchiveBoxError.message("The server returned an invalid response.") }
        if path == "api/v1/agent/tasks/", (400...599).contains(http.statusCode),
           let message = try? JSONDecoder().decode([String: String].self, from: data)["error"] {
            throw ArchiveBoxError.message(message)
        }
        switch http.statusCode {
        case 200..<300: return data
        case 300..<400: throw ArchiveBoxError.message("The server redirected this request. Test and save its API address in Settings.")
        case 401, 403: throw ArchiveBoxError.message("Access denied. Check that your API key belongs to an ArchiveBox administrator.")
        case 404: throw ArchiveBoxError.message("ArchiveBox API not found at this address.")
        default: throw ArchiveBoxError.message("The server returned HTTP \(http.statusCode).")
        }
    }
}

public enum ArchiveTags {
    private static let suffixRules: Set<String> = {
        // A bundled PSL handles co.uk, wildcard suffixes and hosted domains without
        // a network lookup or guessing which label belongs to the site.
        let file = Bundle.module.url(forResource: "public_suffix_list", withExtension: "dat")!
        let text = try! String(contentsOf: file, encoding: .utf8)
        return Set(text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("//") else { return nil }
            let prefix = line.hasPrefix("!") ? "!" : line.hasPrefix("*.") ? "*." : ""
            guard let host = URL(string: "https://" + line.dropFirst(prefix.count))?.host() else { return nil }
            return prefix + host.lowercased()
        })
    }()

    public static func domainTag(for url: URL) -> String? {
        siteDomain(for: url)?.split(separator: ".").first.map(String.init)
    }

    public static func siteDomain(for url: URL) -> String? {
        guard let host = url.host()?.lowercased(), !host.contains(":") else { return nil }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 1, !labels.allSatisfy({ UInt8($0) != nil }) else { return nil }
        var suffixCount = 1
        for index in labels.indices {
            let suffix = labels[index...].joined(separator: ".")
            if suffixRules.contains("!" + suffix) {
                suffixCount = labels.count - index - 1
                break
            }
            if suffixRules.contains(suffix) { suffixCount = max(suffixCount, labels.count - index) }
            if index > 0, suffixRules.contains("*." + suffix) { suffixCount = max(suffixCount, labels.count - index + 1) }
        }
        return labels.count > suffixCount ? labels.suffix(suffixCount + 1).joined(separator: ".") : nil
    }

    public static func recentlyUsed(server_id: String, adding tags: [String] = [], defaults: UserDefaults = .standard) -> [String] {
        let key = "share.recentTags." + server_id
        let previous = defaults.stringArray(forKey: key) ?? []
        guard !tags.isEmpty else { return previous }
        // Only confirmed additions call this, so failures/removals never become
        // suggestions. Keep preferences separate for unrelated servers.
        let recent = Array(normalize(Array(tags.reversed()) + previous).prefix(2))
        defaults.set(recent, forKey: key)
        return recent
    }

    public static func normalize(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.flatMap { $0.components(separatedBy: CharacterSet(charactersIn: ",\n")) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

private struct ShareEdit: Encodable {
    var max_depth: Int?
    var persona: String?
    var tags: [String]?
    enum CodingKeys: String, CodingKey {
        case max_depth, persona, tags, delete_existing_snapshots, update_existing_snapshots, status
    }

    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encodeIfPresent(max_depth, forKey: .max_depth)
        try body.encodeIfPresent(persona, forKey: .persona)
        try body.encodeIfPresent(tags, forKey: .tags)
        try body.encodeNil(forKey: .delete_existing_snapshots)
        try body.encode(true, forKey: .update_existing_snapshots)
        try body.encode("started", forKey: .status)
    }
}
private struct ShareEditResponse: Decodable {
    let id: String
    let max_depth: Int
    let persona_name: String?
    let tags_str: String
    let status: String
    let update_existing_snapshots: Bool
    let delete_existing_snapshots: Bool
    var accepted: Bool { update_existing_snapshots && ["queued", "started"].contains(status) }
}
private struct RemovalResponse: Decodable { let success: Bool; let crawl_id: String }

public struct ArchiveSnapshot: Decodable, Sendable, Identifiable {
    public let id: String
    public let crawl_id: String
    public let title: String?
    public let url: URL
    public let tags: [String]
}
private struct SnapshotPage: Decodable { let items: [ArchiveSnapshot]; let total_items: Int }

private struct APISchema: Decodable {
    struct Info: Decodable { let title: String }
    struct Operation: Decodable {}
    let info: Info
    let paths: [String: Operation]
}
public enum APIKeyValidationError: LocalizedError {
    case rejected
    public var errorDescription: String? {
        "This API key is invalid or expired. Sign in to obtain a replacement."
    }
}

private struct TokenRequest: Encodable { let token: String }
private struct TokenResponse: Decodable {
    private enum CodingKeys: String, CodingKey { case success, user_id, username }
    let success: Bool?
    let user_id: String?
    let username: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = try container.decodeIfPresent(Bool.self, forKey: .success)
        // A genuine rejection explicitly returns null. An absent key is an
        // incomplete response; older servers omit only username.
        user_id = try container.decode(Optional<String>.self, forKey: .user_id)
        username = try container.decodeIfPresent(String.self, forKey: .username)
    }
}
public struct ServerPersona: Decodable, Sendable, Identifiable {
    public let site_cookie_count: Int?
    private struct Settings: Decodable, Sendable { let BROWSER_EXTENSION_SYNCED_AT: String? }
    private let config: Settings?
    public var syncAge: String? {
        guard let raw = config?.BROWSER_EXTENSION_SYNCED_AT,
              let last = (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
                         (try? Date(raw, strategy: .iso8601)) else { return nil }
        let minutes = Int(-last.timeIntervalSinceNow / 60)
        if minutes >= 1440 { return "\(minutes / 1440)d old" }
        if minutes >= 60 { return "\(minutes / 60)h old" }
        return minutes > 0 ? "\(minutes)m old" : "Just now"
    }

    public static func anonymous(_ name: String) -> Bool {
        name.lowercased() == "anonymous" || name.lowercased().hasPrefix("anonymous ")
    }
    public let id: String
    public let name: String
}
private struct PersonaPage: Decodable {
    let items: [ServerPersona]
    let total_items: Int
}
private struct AgentTaskReceipt: Decodable {
    let snapshot_id: String
    let session_id: String
    let session_url: URL
}
private struct AddRequest: Encodable {
    let urls: [String]
    let persona: String
    let depth: Int
    let tag: String
    let only_new: Bool?
}
private struct AddResponse: Decodable {
    let success: Bool
    let errors: [String]?
    let result: AddResult?
}
public struct SubmissionReceipt: Codable, Sendable {
    public let server_id: String
    public let crawl_id: String
    public let queued_urls: [String]
    public var supports_crawl_edits: Bool?
}
private struct AddResult: Decodable {
    let supports_crawl_edits: Bool?
    let crawl_id: String
    let queued_urls: [String]

    func confirms(urls: [URL]) -> Bool {
        !crawl_id.isEmpty && Set(urls.map(\.absoluteString)).isSubset(of: Set(queued_urls))
    }
}

public struct BrowserSession: Decodable, Sendable {
    public struct Cookie: Decodable, Sendable {
        public let name: String
        public let value: String
        public let expires: Double
        public let secure: Bool
    }
    public let admin_url: URL
    public let cookie: Cookie
}
