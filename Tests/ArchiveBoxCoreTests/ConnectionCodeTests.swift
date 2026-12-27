#if os(macOS)
import SwiftUI
import Testing
import Vision
@testable import ArchiveBoxCore

@Test @MainActor func displayedConnectionCodesContainOnlyServerOrigins() throws {
    let server = URL(string: "http://100.100.10.20:5797")!
    let ipv6 = URL(string: "http://[::1]:5797")!
    for addresses in [[server], [server, ipv6]] {
        let input = addresses.map { $0.appending(queryItems: [.init(name: "api_key", value: "test-only-admin-key")]) }
        let renderer = ImageRenderer(content: ConnectionCode(servers: input)
            .frame(width: 440).padding().background(.white))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        #expect(request.results?.count == 1)
        let payload = try #require(request.results?.first?.payloadStringValue)
        let link = try #require(URL(string: payload))
        #expect(payload.contains("server=http%3A%2F%2F"))
        #expect(ConnectionLink.server(from: link) == server)
        #expect(ConnectionLink.servers(from: link) == addresses)
        #expect(ConnectionLink.apiKey(from: link) == nil)
        #expect(!payload.contains("test-only-admin-key"))
    }
}
#endif
