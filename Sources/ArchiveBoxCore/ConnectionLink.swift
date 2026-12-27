import Foundation
import SwiftUI
import CoreImage.CIFilterBuiltins
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum ConnectionLink {
    // Only the explicit handoff to the installed desktop client includes
    // credentials. A shareable link or displayed QR is always origins only.
    public static func make(server: URL, apiKey: String? = nil) -> URL {
        var link = URLComponents(url: make(servers: [server]), resolvingAgainstBaseURL: false)!
        if let apiKey, !apiKey.isEmpty { link.queryItems?.append(URLQueryItem(name: "api_key", value: apiKey)) }
        return link.url!
    }

    public static func make(servers: [URL]) -> URL {
        var link = URLComponents()
        link.scheme = "archivebox"; link.host = "connect"
        let origins = servers.compactMap { try? ServerAddress.normalize($0.absoluteString) }
        link.percentEncodedQuery = origins.compactMap {
            $0.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))
                .map { "server=" + $0 }
        }.joined(separator: "&")
        return link.url!
    }

    public static func apiKey(from link: URL) -> String? {
        guard servers(from: link).count == 1 else { return nil }
        return URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "api_key" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func server(from link: URL) -> URL? { servers(from: link).first }

    public static func servers(from link: URL) -> [URL] {
        guard link.scheme == "archivebox", link.host == "connect",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems else { return [] }
        var result: [URL] = []
        for item in items where item.name == "server" {
            guard let value = item.value, let url = try? ServerAddress.normalize(value) else { return [] }
            if !result.contains(url) { result.append(url) }
        }
        return result
    }
}

public struct ConnectionAddresses: View {
    private let servers: [URL]
    @State private var showingCode = false

    public init(urls: [URL], interfaces: [ServerInterface]) {
        // Another device cannot use our loopback addresses. Put direct
        // private IPv4 addresses before public and IPv6 alternatives.
        let privateIPv4 = Set(interfaces.filter { $0.advertise && !$0.address.contains(":") }.map(\.address))
        let remote = urls.filter {
            guard let host = $0.host()?.lowercased() else { return false }
            return !host.hasSuffix(".localhost") && !host.hasPrefix("127.") &&
                !["::1", "[::1]", "localhost"].contains(host)
        }
        servers = remote.sorted { privateIPv4.contains($0.host() ?? "") && !privateIPv4.contains($1.host() ?? "") }
    }

    public var body: some View {
        if !servers.isEmpty {
            DisclosureGroup("Show addresses") {
                ForEach(servers, id: \.self) { url in
                    HStack {
                        Link(url.absoluteString, destination: url).textSelection(.enabled)
                        Spacer()
                        Button {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            #else
                            UIPasteboard.general.url = url
                            #endif
                        } label: { Label("Copy address", systemImage: "doc.on.doc").labelStyle(.iconOnly) }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Button("Show QR code", systemImage: "qrcode") { showingCode = true }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("network.showCode")
                .sheet(isPresented: $showingCode) {
                    VStack(spacing: 16) {
                        ConnectionCode(servers: servers)
                        Button("Done") { showingCode = false }
                    }.padding(24)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
                }
        }
    }
}

public struct ConnectionCode: View {
    private let link: URL
    public init(servers: [URL]) { link = ConnectionLink.make(servers: servers) }

    public var body: some View {
        VStack(spacing: 12) {
            Text("Connect another device").font(.headline)
            if let code {
                Image(decorative: code, scale: 1).resizable().interpolation(.none).scaledToFit()
                    .frame(width: 240, height: 240).padding(18).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("ArchiveBox connection QR code")
                    .accessibilityIdentifier("connection.qr")
            }
            ShareLink("Share connection link", item: link)
        }
    }

    private var code: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
