import Darwin
import dnssd
import Foundation
import Network

/// Keep the concrete interface alongside each address so a listener and its
/// Bonjour announcement use the same network, even when a VPN is connected.
public struct ServerInterface: Hashable, Sendable {
    public let address: String
    public let index: UInt32
    public let name: String
    public let tailnet: Bool
    public let lan: Bool
    let advertise: Bool
    public var host: String { address.contains(":") ? "[\(address)]" : address }

    public static func current() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result = Set<Self>()
        var cursor = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let socket = entry.ifa_addr,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let index = if_nametoindex(entry.ifa_name)
            guard index != 0 else { continue }
            let name = String(cString: entry.ifa_name)
            let address: String
            let local, vpn: Bool
            switch Int32(socket.pointee.sa_family) {
            case AF_INET:
                let n = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                guard n != 0, n >> 16 != 0xa9fe else { continue }
                address = [24, 16, 8, 0].map { String((n >> $0) & 255) }.joined(separator: ".")
                local = n >> 24 == 10 || n >> 20 == 0xac1 || n >> 16 == 0xc0a8
                vpn = n >> 22 == 401 // 100.64.0.0/10
            case AF_INET6:
                var ip = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: &ip) { Array($0) }
                // Link-local addresses require a zone identifier and are not
                // portable between the server and a client scanning its code.
                guard bytes[0] != 0xfe, bytes[0] != 0xff, bytes.contains(where: { $0 != 0 }),
                      let value = IPv6Address(Data(bytes)) else { continue }
                address = value.debugDescription
                local = bytes[0] & 0xfe == 0xfc
                vpn = bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
            default: continue
            }
            let tailnet = name.hasPrefix("utun") && vpn
            let lan = name.hasPrefix("en") && local && !vpn
            // An explicitly requested public or cellular IP may listen, but
            // it must never publish a service on the public interface.
            let advertise = tailnet || (local && !name.hasPrefix("pdp_ip"))
            result.insert(Self(address: address, index: index, name: name, tailnet: tailnet, lan: lan, advertise: advertise))
        }
        return result.sorted {
            if $0.tailnet != $1.tailnet { return $0.tailnet }
            if $0.address.contains(":") != $1.address.contains(":") { return !$0.address.contains(":") }
            return $0.address < $1.address
        }
    }

    public static func selected(_ interfaces: [Self], any: Bool = false, lan: Bool, tailnet: Bool, custom: String?) throws -> [Self] {
        // Enumerate Any too: the native listener and its guest must agree on
        // every literal, without exposing a wildcard to Django or Bonjour.
        if any { return interfaces }
        var addresses = Set(interfaces.filter { lan && $0.lan }.map(\.address))
        if tailnet {
            // A VPN may assign both families but route its own IPv6 back
            // through the tunnel. Prefer its IPv4 endpoint when available.
            for group in Dictionary(grouping: interfaces.filter(\.tailnet), by: \.index).values {
                if let host = group.first(where: { !$0.address.contains(":") }) ?? group.first {
                    addresses.insert(host.address)
                }
            }
        }
        if let custom {
            for item in custom.components(separatedBy: ",") {
                let text = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, let ip = IPv4Address(text)?.debugDescription ?? IPv6Address(text)?.debugDescription,
                      interfaces.contains(where: { $0.address == ip }) else {
                    throw ArchiveBoxError.message("Enter a local IPv4 or IPv6 address for each interface.")
                }
                addresses.insert(ip)
            }
        }
        return interfaces.filter { addresses.remove($0.address) != nil }
    }
}

@MainActor
public final class ArchiveBoxBonjour {
    private var services: [DNSServiceRef] = []
    private var advertised: [URL: UInt32] = [:]
    public init() {}
    public func publish(_ urls: [URL], interfaces: [ServerInterface]) {
        // DNS-SD index zero advertises on every interface. Never fall back to
        // it for a missing adapter, public hostname or forwarded URL.
        var selected: [URL: UInt32] = [:]
        for url in urls {
            guard let local = interfaces.first(where: { $0.host == url.host() || $0.address == url.host() }),
                  local.advertise else { continue }
            // Register once per adapter. Clients prefer IPv4 where both
            // families listen, even when the VPN assigns IPv6 first.
            if let existing = selected.first(where: { $0.value == local.index })?.key {
                guard existing.host()?.contains(":") == true, !local.address.contains(":") else { continue }
                selected.removeValue(forKey: existing)
            }
            selected[url] = local.index
        }
        guard selected != advertised else { return }
        services.forEach(DNSServiceRefDeallocate)
        services = []
        advertised = [:]
        for (url, index) in selected {
            var service: DNSServiceRef?
            let txt = NetService.data(fromTXTRecord: ["url": Data(url.absoluteString.utf8)])
            let port = UInt16(url.port ?? (url.scheme == "https" ? 443 : 80))
            let status = txt.withUnsafeBytes { data in
                DNSServiceRegister(&service, 0, index, "ArchiveBox", "_archivebox._tcp", "local.", nil,
                                   port.bigEndian, UInt16(data.count), data.baseAddress, nil, nil)
            }
            guard status == kDNSServiceErr_NoError, let service else { continue }
            services.append(service)
            advertised[url] = index
        }
    }
}
