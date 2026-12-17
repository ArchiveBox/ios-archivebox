import Foundation

public enum ServerAddress {
    // Client discovery and the optional companion must agree on the local origins.
    public static let localServer = URL(string: "http://archivebox.localhost:5797")!
    public static let localAPI = URL(string: "http://api.archivebox.localhost:5797")!

    /// Pasted admin/API links are normalized to the server origin, as in the browser extension.
    public static func normalize(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }) else {
            throw ArchiveBoxError.message("Enter your ArchiveBox server address.")
        }
        let qualified = text.contains("://") ? text : "https://" + text
        guard var parts = URLComponents(string: qualified),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw ArchiveBoxError.message("Use an http:// or https:// server address without a username or password.")
        }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw ArchiveBoxError.message("That server address is not valid.") }
        return url
    }

    /// Probe only the known ArchiveBox host variants, without ever sending a token.
    public static func candidates(for input: String) throws -> [URL] {
        let original = try normalize(input)
        guard var parts = URLComponents(url: original, resolvingAgainstBaseURL: false), let host = parts.host else {
            return [original]
        }
        if host.contains(":") || host.split(separator: ".").allSatisfy({ UInt8($0) != nil }) {
            return [original]
        }
        let prefixes = ["api.", "admin.", "web."]
        let stripped = prefixes.first(where: { host.hasPrefix($0) }).map { String(host.dropFirst($0.count)) } ?? host
        let base = stripped == "localhost" ? "archivebox.localhost" : stripped
        var result = [original]
        for candidate in ["api." + base, base] {
            parts.host = candidate
            if let url = parts.url, !result.contains(url) { result.append(url) }
        }
        return result
    }
}

public enum ArchiveBoxError: LocalizedError, Sendable {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

extension ServerAddress {
    /// Match archiveBoxDomainCrawlUrl in the browser popup. The user reviews
    /// the server's Add URLs form before starting this much larger crawl.
    public static func domainCrawlURL(server: URL, page: URL, persona: String) -> URL? {
        guard let host = page.host(), let scheme = page.scheme, ["http", "https"].contains(scheme) else { return nil }
        // Only propagate the origin, never an article's path, credentials or query.
        let authority = host + (page.port.map { ":\($0)" } ?? "")
        let seeds = "\(scheme)://\(authority)/\nhttps://\(authority)/sitemap.xml"
        let filters = [
            "url": seeds, "persona": persona, "permissions": "private", "depth": "4",
            "max_urls": "1000", "crawl_timeout": "3600", "crawl_max_concurrent_snapshots": "2",
            "url_filters_same_domain_only": "1", "url_filters_subpaths_only": "0", "url_filters_only_new": "1",
            "url_filters_allowlist": "^https?://(\(NSRegularExpression.escapedPattern(for: host)))([:/]|$)",
        ]
        let url = server.appending(path: "add/").appending(queryItems: filters.map { URLQueryItem(name: $0.key, value: $0.value) })
        // Django parses a literal + as a space in form query strings.
        return URL(string: url.absoluteString.replacingOccurrences(of: "+", with: "%2B"))
    }
}
