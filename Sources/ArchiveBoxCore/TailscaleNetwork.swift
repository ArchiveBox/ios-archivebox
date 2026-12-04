import Foundation

/// Read-only inventory. No login, ACL, Serve, or Funnel changes are made by discovery.
public struct TailscaleNetwork: Decodable, Sendable {
    public struct Device: Decodable, Sendable {
        public let DNSName: String?
        public let TailscaleIPs: [String]?
        public let Online: Bool?
        public var hostname: String? {
            guard let DNSName, !DNSName.isEmpty else { return nil }
            return DNSName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
    }
    public let BackendState: String
    public let `Self`: Device?
    public let Peer: [String: Device]?
    public var devices: [Device] { [Self].compactMap { $0 } + Array((Peer ?? [:]).values) }

    #if os(macOS)
    public static var executable: URL? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
         FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Tailscale.app/Contents/MacOS/Tailscale").path,
         "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
    public static func read() async throws -> Self {
        guard let executable else { throw ArchiveBoxError.message("Install and open Tailscale to discover tailnet devices.") }
        // Large tailnets exceed the diagnostic tail limit. JSON needs the entire
        // document, including its opening object and the local device entry.
        let result = try await ProcessCommand.runAsync(executable, ["status", "--json"], timeout: 8, outputLimit: nil)
        guard result.status == 0 else { throw ArchiveBoxError.message("Tailscale’s device list is unavailable. Open Tailscale and connect, or paste device names below.") }
        let status: TailscaleNetwork
        do { status = try JSONDecoder().decode(TailscaleNetwork.self, from: Data(result.output.utf8)) }
        catch {
            // Log parser context rather than the private tailnet device list.
            NSLog("ArchiveBox Tailscale status decode failed: bytes=%ld startsObject=%d endsObject=%d error=%@",
                  result.output.utf8.count, result.output.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ? 1 : 0,
                  result.output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("}") ? 1 : 0, String(describing: error))
            throw error
        }
        guard status.BackendState == "Running" else { throw ArchiveBoxError.message("Tailscale is not connected. Open Tailscale, connect, and search again.") }
        return status
    }
    #endif
}
