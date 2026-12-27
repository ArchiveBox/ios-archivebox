import ArchiveBoxCore
import CryptoKit
import Network
import SwiftUI
import WebKit
import zlib

private final class ImageDownload: NSObject, URLSessionTaskDelegate {
    let created: @Sendable (URLSessionTask) -> Void
    init(created: @escaping @Sendable (URLSessionTask) -> Void) { self.created = created }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { created(task) }
}

@MainActor @Observable
final class LocalServer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let directory = URL.applicationSupportDirectory.appending(path: "ArchiveBox", directoryHint: .isDirectory)
    static let disk = directory.appending(path: "archivebox.img")
    // The snapshot builder and the app must open exactly the same EROFS
    // image. Its digest identifies the disk to Unkernel on every restore.
    nonisolated struct Image: Decodable {
        let version: String
        let imageSize: Int
        let digest: String
        let layerDigest: String
    }
    static let bundledImage: Image? = {
        guard let url = Bundle.main.url(forResource: "core-image", withExtension: "json", subdirectory: "Unkernel"),
              let bytes = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Image.self, from: bytes)
    }()
    static let diskSize = 8 * 1024 * 1024 * 1024
    static var installed: Bool { FileManager.default.fileExists(atPath: disk.path) }
    static var address: String { "http://127.0.0.1:\(UserDefaults.standard.integer(forKey: "localServerPort"))" }
    var status: String?
    var running = false
    private(set) var started = Date()
    private(set) var downloads: [URLSessionTask] = []
    private(set) var progress = 0.0
    private(set) var webView: WKWebView?
    private var listener: NWListener?
    private var sockets: NWListener?
    private var sharedListeners: [NWListener] = []
    private let bonjour = ArchiveBoxBonjour()
    struct SharingOptions {
        var any = UserDefaults.standard.bool(forKey: "localServerAny")
        var lan = UserDefaults.standard.object(forKey: "localServerLAN") as? Bool ?? true
        var tailnet = UserDefaults.standard.object(forKey: "localServerTailnet") as? Bool ?? true
        var custom = UserDefaults.standard.string(forKey: "localServerAddresses")
        var port = UserDefaults.standard.object(forKey: "localServerPublicPort") as? Int ?? 5797

        func save() {
            let defaults = UserDefaults.standard
            defaults.set(any, forKey: "localServerAny")
            defaults.set(lan, forKey: "localServerLAN")
            defaults.set(tailnet, forKey: "localServerTailnet")
            defaults.set(custom, forKey: "localServerAddresses")
            defaults.set(port, forKey: "localServerPublicPort")
        }
    }
    var sharingOptions = SharingOptions()
    private var sharedClients: [ObjectIdentifier: NWConnection] = [:]
    private var networkCheck: Task<Void, Never>?
    private(set) var sharedURLs: [URL] = []
    private(set) var sharing = false
    private(set) var sharingError: String?
    private(set) var interfaces: [ServerInterface] = []
    private var allowedAddresses = Set<String>()
    @ObservationIgnored private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var pending: [String: NWConnection] = [:]
    private var control: NWConnection?
    private var secret = UUID().uuidString
    private var options: [String: Any] = [:]
    private var startup: CheckedContinuation<String, Error>?
    var onExit: ((String) -> Void)?

    // Live removes the old disk as soon as :dev advances. TestFlight builds
    // still need the exact guest used to create their bundled memory snapshot.
    @concurrent
    private static func downloadLayer(_ pin: Image, to output: FileHandle, delegate: ImageDownload) async throws -> SHA256 {
        let repository = "archivebox/archivebox-unkernel"
        let auth = URL(string: "https://ghcr.io/token?service=ghcr.io&scope=repository:\(repository):pull")!
        let (body, response) = try await URLSession.shared.data(from: auth)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let token = try JSONDecoder().decode([String: String].self, from: body)["token"]
        else { throw URLError(.userAuthenticationRequired) }
        var request = URLRequest(url: URL(string: "https://ghcr.io/v2/\(repository)/blobs/\(pin.layerDigest)")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (layer, result) = try await URLSession.shared.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: layer) }
        guard (result as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        // Authenticate the compressed layer before decoding any tar records.
        // Stream both files so a gigabyte-sized disk never has to fit in RAM.
        let input = try FileHandle(forReadingFrom: layer)
        defer { try? input.close() }
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 1024 * 1024) {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard "sha256:" + hash.finalize().map({ String(format: "%02x", $0) }).joined() == pin.layerDigest,
              let stream = gzopen(layer.path, "rb") else { throw URLError(.cannotDecodeContentData) }
        defer { gzclose(stream) }

        // Only read the one regular file produced by the Live image builder.
        // Never use an archive path as a destination on the device.
        var header = [UInt8](repeating: 0, count: 512)
        while gzread(stream, &header, 512) == 512 {
            try Task.checkCancellation()
            let name = String(decoding: header[..<100].prefix { $0 != 0 }, as: UTF8.self)
            let octal = String(decoding: header[124..<136].prefix { $0 != 0 }, as: UTF8.self)
            guard let size = Int(octal, radix: 8), size >= 0, size <= pin.imageSize else { break }
            if name != "guest/archivebox.erofs" {
                guard gzseek(stream, (size + 511) / 512 * 512, SEEK_CUR) >= 0 else { break }
                continue
            }
            guard header[156] == 48, size == pin.imageSize else { break }
            var imageHash = SHA256()
            var remaining = size
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while remaining > 0 {
                try Task.checkCancellation()
                let count = gzread(stream, &buffer, UInt32(min(remaining, buffer.count)))
                guard count > 0 else { throw URLError(.cannotDecodeContentData) }
                let chunk = Data(buffer.prefix(Int(count)))
                imageHash.update(data: chunk)
                try output.write(contentsOf: chunk)
                remaining -= Int(count)
            }
            return imageHash
        }
        throw URLError(.cannotDecodeContentData)
    }

    // The system image can be replaced independently of the user's sparse ext4 disk.
    // Verify before publishing it. A failed download must never become a boot image.
    @concurrent
    private static func image(_ pin: Image, _ delegate: ImageDownload) async throws -> URL {
        let version = pin.version
        let dir = await directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var image = dir.appending(path: version + ".erofs")
        if !FileManager.default.fileExists(atPath: image.path) {
            let source = URL(string: "https://vm.archivebox.io/runtime/artifacts/\(version)/archivebox.erofs")!
            // A single transfer often leaves the CPU waiting on the origin.
            // Download bounded ranges in parallel, then hash in disk order.
            let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            let file = staging.appending(path: version)
            var hash = SHA256()
            try Data().write(to: file)
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            let parts = 4
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in 0..<parts {
                        group.addTask {
                            let start = index * pin.imageSize / parts
                            let end = (index + 1) * pin.imageSize / parts - 1
                            var request = URLRequest(url: source)
                            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                            let (part, response) = try await URLSession.shared.download(for: request, delegate: delegate)
                            defer { try? FileManager.default.removeItem(at: part) }
                            if (response as? HTTPURLResponse)?.statusCode == 404 { throw URLError(.fileDoesNotExist) }
                            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(pin.imageSize)"
                            else { throw URLError(.badServerResponse) }
                            try FileManager.default.moveItem(at: part, to: staging.appending(path: String(index)))
                        }
                    }
                    try await group.waitForAll()
                }
                for index in 0..<parts {
                    let part = staging.appending(path: String(index))
                    let handle = try FileHandle(forReadingFrom: part)
                    defer { try? handle.close() }
                    while let chunk = try handle.read(upToCount: 1024 * 1024) {
                        try Task.checkCancellation()
                        hash.update(data: chunk)
                        try output.write(contentsOf: chunk)
                    }
                    try FileManager.default.removeItem(at: part)
                }
            } catch URLError.fileDoesNotExist {
                hash = try await downloadLayer(pin, to: output, delegate: delegate)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == pin.digest else {
                throw ArchiveBoxError.message("Couldn’t verify the ArchiveBox download.")
            }
            try FileManager.default.moveItem(at: file, to: image)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try image.setResourceValues(values)
        return image
    }

    func start(password: String) async throws -> String {
        if running { return "" }
        guard status == nil else { throw ArchiveBoxError.message("ArchiveBox is starting.") }
        started = Date()
        progress = 0
        status = "Preparing ArchiveBox…"
        do {
            let fresh = !Self.installed
            guard !fresh || !password.isEmpty else { throw ArchiveBoxError.message("Create an administrator password.") }
            guard let pin = Self.bundledImage, pin.imageSize > 0 else {
                throw ArchiveBoxError.message("Missing Unkernel runtime.")
            }
            let image = try await Self.image(pin, ImageDownload { [weak self] task in
                Task { @MainActor in
                    guard let self, self.status != nil, self.webView == nil else { return }
                    self.downloads.append(task)
                }
            })
            downloads = []
            try Task.checkCancellation()
            status = "Starting Linux…"
            secret = UUID().uuidString
            let port = UInt16(UserDefaults.standard.integer(forKey: "localServerPort"))
            let http = try Self.bind(port: port)
            listener = http
            http.newConnectionHandler = { [weak self] client in
                Task { @MainActor in self?.accept(client) }
            }
            let originPort = try await listen(http)
            UserDefaults.standard.set(Int(originPort), forKey: "localServerPort")
            let ws = try Self.bind(webSocket: true)
            sockets = ws
            ws.newConnectionHandler = { [weak self] socket in
                Task { @MainActor in await self?.serve(socket, image: image, fresh: fresh) }
            }
            let wsPort = try await listen(ws)
            try Task.checkCancellation()
            interfaces = ServerInterface.current()
            allowedAddresses = Set(interfaces.map(\.address))
            options = ["origin": Self.address, "hosts": Array(allowedAddresses), "password": password, "secret": secret,
                       "endpoint": "ws://127.0.0.1:\(wsPort)/", "fresh": fresh,
                       "imageSize": try image.resourceValues(forKeys: [.fileSizeKey]).fileSize!,
                       "diskSize": Self.diskSize, "identity": pin.digest]
            let config = WKWebViewConfiguration()
            // Keep the worker scheduled when a sheet covers the main view.
            config.preferences.inactiveSchedulingPolicy = .none
            config.websiteDataStore = .nonPersistent()
            config.userContentController.add(self, name: "server")
            let page = WKWebView(frame: .zero, configuration: config)
            page.isOpaque = false
            page.backgroundColor = .clear
            webView = page
            page.navigationDelegate = self
            guard let file = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Unkernel") else {
                throw ArchiveBoxError.message("Missing Unkernel runtime.")
            }
            return try await withCheckedThrowingContinuation { continuation in
                startup = continuation
                page.loadFileURL(file, allowingReadAccessTo: file)
            }
        } catch {
            stop()
            throw error
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let arguments = options
        options = [:]
        webView.callAsyncJavaScript("start(options)", arguments: ["options": arguments], in: nil, in: .page) { [weak self] result in
            if case .failure(let error) = result { self?.stop(error.localizedDescription) }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        stop(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { stop("Linux stopped. Start ArchiveBox again.") }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame, let data = message.body as? [String: Any] else { return }
        if let error = data["error"] as? String { stop(error) }
        if let phase = data["status"] as? String {
            NSLog("ArchiveBox local startup %@", phase)
            status = phase
            progress = data["progress"] as? Double ?? progress
        }
        if let token = data["token"] as? String, data["ready"] as? Bool == true {
            running = true
            // The bridge and its administrator are ready. Only the HTTP
            // sockets may be shared; the VM control socket stays on loopback.
            Task { await self.share() }
            // Each dev image is about 1 GB. Retire only prior downloadable
            // system images after the replacement passes its health check.
            // The user's writable archivebox.img is independent of these.
            if let current = Self.bundledImage?.version {
                let directory = Self.directory
                Task.detached(priority: .utility) {
                    for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? [] {
                        guard file.lastPathComponent != current + ".erofs",
                              file.lastPathComponent.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(rc[0-9]+)?-[a-f0-9]{12}\.erofs/) != nil,
                              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            }
            status = nil
            startup?.resume(returning: token)
            startup = nil
        }
    }

    func stop(_ message: String = "ArchiveBox stopped.") {
        let notify = running
        running = false
        downloads = []
        status = nil
        options = [:]
        startup?.resume(throwing: ArchiveBoxError.message(message))
        startup = nil
        stopSharing()
        listener?.cancel(); listener = nil
        sockets?.cancel(); sockets = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        pending.removeAll()
        control = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "server")
        webView?.navigationDelegate = nil
        webView = nil
        if notify { onExit?(message) }
    }

    private func stopSharing() {
        networkCheck?.cancel(); networkCheck = nil
        bonjour.publish([], interfaces: [])
        sharedListeners.forEach { $0.cancel() }
        sharedListeners.removeAll()
        for client in sharedClients.values { client.cancel() }
        sharedClients.removeAll()
        sharedURLs = []
        sharingError = nil
    }

    func share(apply: Bool = false) async {
        guard running, !sharing else { return }
        sharing = true
        defer { sharing = false }
        // A Wi-Fi change must never apply a partially edited address or
        // enable Any before the user presses Apply.
        let saved = apply ? sharingOptions : SharingOptions()
        let port = saved.port
        stopSharing()
        interfaces = ServerInterface.current()
        do {
            guard (1024...65535).contains(port) else {
                throw ArchiveBoxError.message("Choose a listen port between 1024 and 65535.")
            }
            let selected = try ServerInterface.selected(interfaces, any: saved.any, lan: saved.lan,
                                                        tailnet: saved.tailnet, custom: saved.custom)
            var verified = Set<UInt32>()
            for host in selected {
                // The guest's exact Django host allowlist is fixed at boot.
                guard allowedAddresses.contains(host.address) else {
                    sharingError = "Restart ArchiveBox to use \(host.address)."
                    continue
                }
                let url = URL(string: "http://\(host.host):\(port)")!
                do {
                    let server = try Self.bind(port: UInt16(port), address: host.address)
                    sharedListeners.append(server)
                    server.newConnectionHandler = { [weak self, weak server] client in
                        Task { @MainActor in
                            guard let self, let server, self.sharedListeners.contains(where: { $0 === server }),
                                  self.sharedClients.count < 32 else {
                                client.cancel(); return
                            }
                            self.sharedClients[ObjectIdentifier(client)] = client
                            self.accept(client)
                        }
                    }
                    do {
                        _ = try await listen(server)
                        guard running else { return }
                        // Some VPNs cannot reach the local tunnel's own IPv6
                        // address. Validate one endpoint per adapter and keep
                        // the other family listening for remote clients.
                        if !verified.contains(host.index) {
                            _ = try await ArchiveBoxClient().discoverServer(url.absoluteString)
                            verified.insert(host.index)
                        }
                        guard running else { return }
                        sharedURLs.append(url)
                    } catch {
                        server.cancel()
                        sharedListeners.removeAll { $0 === server }
                        throw error
                    }
                } catch {
                    guard running else { return }
                    sharingError = "\(host.address) · \(error.localizedDescription)"
                }
            }
            bonjour.publish(sharedURLs, interfaces: selected)
            if apply { saved.save() }
        } catch {
            sharingError = error.localizedDescription
        }
        // Withdraw and rebind when Wi-Fi or VPN changes, even off-screen.
        networkCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                if ServerInterface.current() != self.interfaces {
                    self.networkCheck = nil
                    await self.share()
                    return
                }
            }
        }
    }

    private static func bind(port: UInt16 = 0, webSocket: Bool = false, address: String = "127.0.0.1") throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!)
        if webSocket {
            let ws = NWProtocolWebSocket.Options()
            ws.autoReplyPing = true
            parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        }
        return try NWListener(using: parameters)
    }

    private func listen(_ listener: NWListener) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                case .failed(let error), .waiting(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    private func accept(_ client: NWConnection) {
        guard let control, pending.count < 64 else {
            sharedClients.removeValue(forKey: ObjectIdentifier(client))
            client.cancel(); return
        }
        let id = UUID().uuidString
        pending[id] = client
        Task {
            do {
                try await control.sendText(id)
                try await Task.sleep(for: .seconds(10))
            } catch {}
            if let expired = pending.removeValue(forKey: id) {
                sharedClients.removeValue(forKey: ObjectIdentifier(expired))
                expired.cancel()
            }
        }
    }

    // WebKit cannot accept TCP. Authenticate each private socket before allowing
    // any access to the disk, guest HTTP streams or the device's network.
    private func serve(_ socket: NWConnection, image: URL, fresh: Bool) async {
        connections[ObjectIdentifier(socket)] = socket
        socket.start(queue: .global())
        defer { connections.removeValue(forKey: ObjectIdentifier(socket)); socket.cancel() }
        do {
            let (hello, _) = try await socket.message()
            let fields = try JSONDecoder().decode([String].self, from: hello)
            guard fields.count >= 2, fields[0] == secret else { return }
            switch fields[1] {
            case "collection":
                try await Self.sendCollection(socket)
            case "disk":
                try await Self.diskIO(socket, image: image, disk: Self.disk, fresh: fresh, size: Self.diskSize)
            case "ready":
                control = socket
                try await socket.sendText("ready")
                _ = try await socket.message()
            case "http":
                guard fields.count == 3, let client = pending.removeValue(forKey: fields[2]) else { return }
                defer { sharedClients.removeValue(forKey: ObjectIdentifier(client)) }
                client.start(queue: .global())
                try await socket.forward(client, outbound: false)
            case "dns":
                guard fields.count == 3 else { return }
                let addresses = await Self.resolve(fields[2])
                try await socket.sendText(String(decoding: JSONEncoder().encode(addresses), as: UTF8.self))
                _ = try await socket.message()
            case "tcp":
                guard fields.count == 4, let host = IPv4Address(fields[2]), Self.isPublic(host),
                      let port = NWEndpoint.Port(fields[3]) else { return }
                let client = NWConnection(host: .ipv4(host), port: port, using: .tcp)
                try await client.connect()
                try await socket.forward(client, outbound: true)
            default: return
            }
        } catch {
            if socket === control { stop("Lost connection to ArchiveBox.") }
        }
    }

    @concurrent
    private static func resolve(_ name: String) async -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var ips: [String] = []
        var item = list
        while let entry = item?.pointee {
            let address = entry.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            ips.append(withUnsafeBytes(of: address) { $0.map(String.init).joined(separator: ".") })
            item = entry.ai_next
        }
        return ips
    }

    // Match the Windows guest policy. Check the actual destination, even
    // when a hostname resolves to a private or loopback address.
    private static func isPublic(_ ip: IPv4Address) -> Bool {
        let b = ip.rawValue
        return switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
             (172, 16...31, _), (192, 0, 0), (192, 168, _), (198, 18...19, _), (224..., _, _): false
        default: true
        }
    }

    // Keep the compressed guest out of the main thread and the HTML page.
    @concurrent
    private static func sendCollection(_ socket: NWConnection) async throws {
        guard let url = Bundle.main.url(forResource: "collection", withExtension: "gz", subdirectory: "Unkernel")
        else { throw URLError(.fileDoesNotExist) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        while let chunk = try file.read(upToCount: 1024 * 1024) {
            try await socket.sendFrame(chunk)
        }
        try await socket.sendText("end")
        _ = try await socket.message()
    }

    @concurrent
    private static func diskIO(_ socket: NWConnection, image: URL, disk: URL, fresh: Bool, size: Int) async throws {
        let partial = disk.appendingPathExtension("partial")
        if fresh {
            try Data().write(to: partial, options: .atomic)
        }
        let root = try FileHandle(forReadingFrom: image)
        let data = try FileHandle(forUpdating: fresh ? partial : disk)
        defer { try? root.close(); try? data.close() }
        if fresh { try data.truncate(atOffset: UInt64(size)) }
        guard try data.seekToEnd() == size else { throw URLError(.cannotOpenFile) }
        while true {
            let (bytes, binary) = try await socket.message()
            if binary {
                guard bytes.count >= 8 else { throw URLError(.badServerResponse) }
                let offset = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
                guard offset <= size, bytes.count - 8 <= size - Int(offset) else { throw URLError(.cannotWriteToFile) }
                try data.seek(toOffset: offset)
                try data.write(contentsOf: bytes.dropFirst(8))
            } else {
                let command = String(decoding: bytes, as: UTF8.self)
                if command == "flush" || command == "commit" {
                    try data.synchronize()
                    // Only publish a fully seeded ext4 disk after the template writes.
                    if command == "commit" && fresh { try FileManager.default.moveItem(at: partial, to: disk) }
                } else {
                    let fields = command.split(separator: " ")
                    guard fields.count == 3, let offset = UInt64(fields[1]), let count = Int(fields[2]),
                          (1...4194304).contains(count) else { throw URLError(.cannotDecodeContentData) }
                    let file = fields[0] == "image" ? root : data
                    try file.seek(toOffset: offset)
                    guard let result = try file.read(upToCount: count), result.count == count else { throw URLError(.cannotOpenFile) }
                    try await socket.sendFrame(result)
                    continue
                }
            }
            try await socket.sendFrame(Data([1]))
        }
    }
}

private extension NWConnection {
    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    self?.stateUpdateHandler = nil
                    self?.cancel()
                    continuation.resume(throwing: error)
                default: break
                }
            }
            start(queue: .global())
        }
    }

    func message() async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            receiveMessage { data, context, _, error in
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard let data, metadata?.opcode == .binary || metadata?.opcode == .text else {
                    continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET)); return
                }
                continuation.resume(returning: (data, metadata?.opcode == .binary))
            }
        }
    }

    func sendText(_ message: String) async throws {
        try await sendFrame(Data(message.utf8), opcode: .text)
    }

    func sendFrame(_ data: Data, opcode: NWProtocolWebSocket.Opcode = .binary) async throws {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "ArchiveBox", metadata: [metadata])
        try await deliver(data, context: context)
    }

    func deliver(_ data: Data?, context: NWConnection.ContentContext = .defaultMessage) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func readChunk() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data) }
            }
        }
    }

    func forward(_ tcp: NWConnection, outbound: Bool) async throws {
        defer { tcp.cancel() }
        if outbound { try await sendText("connected") }
        // Read the next TCP chunk only after the guest has consumed the
        // previous one. Otherwise a fast download queues unbounded WebKit messages.
        let (flow, update) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        update.yield()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in flow {
                    if let data = try await tcp.readChunk() {
                        try await self.sendFrame(data)
                    } else {
                        try await self.sendText("end")
                        return
                    }
                }
            }
            group.addTask {
                while true {
                    let (data, binary) = try await self.message()
                    if binary {
                        try await tcp.deliver(data)
                        if outbound { try await self.sendText(String(data.count)) }
                    } else {
                        switch String(decoding: data, as: UTF8.self) {
                        case "resume": update.yield()
                        case "end":
                            try await tcp.deliver(nil, context: .finalMessage)
                            if !outbound { return }
                        default: return
                        }
                    }
                }
            }
            defer { update.finish(); tcp.cancel(); cancel(); group.cancelAll() }
            try await group.next()
        }
    }
}

// WebKit can suspend a detached page even while the app is foregrounded.
// Keep the worker's blank document in the same scene as the local client.
struct LocalServerPage: UIViewRepresentable {
    let page: WKWebView
    func makeUIView(context: Context) -> WKWebView { page }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct LocalNetworkAccess: View {
    @Bindable var server: LocalServer
    @State private var guide = false
    var body: some View {
        NetworkAccessRow(interfaces: server.interfaces, any: $server.sharingOptions.any,
                         lan: $server.sharingOptions.lan, tailnet: $server.sharingOptions.tailnet,
                         custom: $server.sharingOptions.custom) { guide = true }
            .disabled(server.sharing)
            .sheet(isPresented: $guide) { TailscaleGuide(role: .server) }
        HStack {
            TextField("Port", value: $server.sharingOptions.port, format: .number.grouping(.never))
                .keyboardType(.numberPad).textFieldStyle(.roundedBorder).frame(width: 84)
            Button("Apply & verify access") { Task { await server.share(apply: true) } }
                .buttonStyle(.borderless)
            if server.sharing { ProgressView() }
        }.disabled(server.sharing)
        if let error = server.sharingError { Text(error).foregroundStyle(.red) }
        ConnectionAddresses(urls: server.sharedURLs, interfaces: server.interfaces)
    }
}

struct LocalServerSection: View {
    @Bindable var model: SettingsModel
    @State private var password = ""

    var body: some View {
        Section {
            if model.showLocalServer && (model.localServer.status != nil || (model.usingLocalServer && model.busy)) {
                LocalServerProgress(local: model.localServer)
            } else if model.showLocalServer && model.localServer.running && model.usingLocalServer && model.verifiedServer != nil {
                Label("Running on this device", systemImage: "checkmark.circle")
                LocalNetworkAccess(server: model.localServer)
            } else if model.showLocalServer {
                if !LocalServer.installed {
                    LabeledContent("Administrator", value: "admin")
                    SecureField("Administrator password", text: $password)
                        .textContentType(.newPassword)
                        .accessibilityIdentifier("localPassword")
                }
                Button(LocalServer.installed ? "Start Server" : "Download and Start", systemImage: "play.fill") {
                    model.startLocalServer(password: password)
                    password = ""
                }
                .disabled(!LocalServer.installed && (password.isEmpty || password.contains(where: { $0.isNewline })))
                .accessibilityIdentifier("startLocalServer")
            } else {
                Button("Run Server Locally", systemImage: "internaldrive") { model.showLocalServer = true }
            }
            if model.showLocalServer && !model.busy {
                if let error = model.serverError { Text(error).foregroundStyle(.red) }
                Button("Connect to remote server", systemImage: "network") {
                    model.showLocalServer = false
                    password = ""
                }
            }
        } header: {
            if model.showLocalServer { Text("Run Server Locally") }
        } footer: {
            if model.showLocalServer && !model.busy && model.localServer.status == nil && !LocalServer.installed, let pin = LocalServer.bundledImage {
                Text("Download ArchiveBox (\(ByteCountFormatter.string(fromByteCount: Int64(pin.imageSize), countStyle: .file))) to save pages on this device. Keep the app open while archiving.")
            }
        }
    }
}

struct LocalServerProgress: View {
    let local: LocalServer

    var body: some View {
        if !local.downloads.isEmpty, let pin = LocalServer.bundledImage {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                // A registry transfer is one compressed blob. Its byte count
                // replaces the missing Live ranges and is smaller than EROFS.
                let layer = local.downloads.last { $0.originalRequest?.url?.host == "ghcr.io" }
                let received = layer?.countOfBytesReceived ?? local.downloads.reduce(Int64(0)) { $0 + $1.countOfBytesReceived }
                let expected = layer?.countOfBytesExpectedToReceive ?? -1
                let fraction = min(1, Double(received) / Double(expected > 0 ? expected : Int64(pin.imageSize)))
                progress(fraction == 1 ? "Verifying download…" : "Downloading ArchiveBox…",
                         value: fraction, download: true)
            }
        } else {
            progress(local.status ?? "Signing in…", value: local.status == nil ? 0.95 : local.progress)
        }
    }

    private func progress(_ phase: String, value: Double, download: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(phase)
                Spacer()
                if download {
                    Text(value, format: .percent.precision(.fractionLength(0)))
                } else {
                    Text(local.started, style: .timer)
                }
            }
            .monospacedDigit()
            ProgressView(value: value)
                .progressViewStyle(.linear)
                .accessibilityIdentifier("localServerProgress")
        }
        .padding(.vertical, 4)
    }
}
