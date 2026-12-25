#if os(macOS)
import AppKit
import Foundation
import Observation
import ArchiveBoxCore

@MainActor @Observable
final class LocalServer {
    static let address = ServerAddress.localAPI.absoluteString
    private static let bundleID = "io.archivebox.Server"
    private static let downloadURL = URL(string: "https://github.com/ArchiveBox/ios-archivebox/releases/latest/download/ArchiveBox.Server.app.zip")!
    var busy = false
    var message = ""
    var error: String?
    var progress: Double?
    var downloadRequired = false
    private var task: Task<Void, Never>?
    var installedApp: URL? {
        // The sandbox can see a registered app in ~/Applications but cannot
        // read its Info.plist. Ask Launch Services for the exact identifier.
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID),
           FileManager.default.fileExists(atPath: registered.appending(path: "Contents/Info.plist").path) {
            return registered
        }
        // An unregistered app needs its own identity check before we open it.
        return [FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/ArchiveBox Server.app"),
                URL(fileURLWithPath: "/Applications/ArchiveBox Server.app")].first {
            Bundle(url: $0)?.bundleIdentifier == Self.bundleID
        }
    }

    func launch(settings: SettingsModel) {
        guard !busy else { return }
        busy = true; error = nil; progress = nil
        task = Task {
            defer { busy = false; task = nil; progress = nil }
            do {
                let app: URL
                if let installedApp {
                    app = installedApp
                } else {
                    #if DIRECT_DOWNLOAD
                    app = try await download()
                    #else
                    downloadRequired = NSWorkspace.shared.open(Self.downloadURL)
                    if !downloadRequired { error = "Couldn’t open the download in your browser. Try again." }
                    return
                    #endif
                }
                try Task.checkCancellation()
                message = "Opening your archive…"
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                let running = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
                guard running.bundleIdentifier == Self.bundleID else {
                    throw ArchiveBoxError.message("Move ArchiveBox Server to Applications, then try again.")
                }
                let deadline = Date().addingTimeInterval(180)
                while Date() < deadline {
                    try Task.checkCancellation()
                    guard !running.isTerminated else {
                        throw ArchiveBoxError.message("ArchiveBox Server closed. Open it again to continue.")
                    }
                    do {
                        let server = try await ArchiveBoxClient().discoverServer(Self.address)
                        guard settings.connectionMode == .local else { return }
                        try await settings.localServerReady(server)
                        return
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        guard !Task.isCancelled, settings.connectionMode == .local else { return }
                        settings.serverError = error.localizedDescription
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                throw ArchiveBoxError.message("Your archive isn’t ready yet. Open the helper’s settings to see what needs attention.")
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func cancel() { task?.cancel() }

    #if DIRECT_DOWNLOAD
    // Only the direct-distribution configuration downloads executable companions.
    // App Store builds use the public download page and normal user installation.
    private func download() async throws -> URL {
        message = "Finding ArchiveBox Server download…"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let releaseURL = URL(string: "https://api.github.com/repos/ArchiveBox/ios-archivebox/releases/latest")!
        let (data, response) = try await session.data(from: releaseURL)
        struct Release: Decodable { struct Asset: Decodable { let name: String; let browser_download_url: URL; let digest: String? }; let assets: [Asset] }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try? JSONDecoder().decode(Release.self, from: data),
              let asset = release.assets.first(where: { $0.name == "ArchiveBox.Server.app.zip" }),
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              digest.dropFirst(7).count == 64,
              digest.dropFirst(7).allSatisfy({ $0.isHexDigit }) else {
            throw ArchiveBoxError.message("No verified ArchiveBox Server release is published yet. Install the companion manually, or try again after a release is available.")
        }
        guard asset.browser_download_url.scheme == "https", asset.browser_download_url.host == "github.com",
              asset.browser_download_url.path.hasPrefix("/ArchiveBox/ios-archivebox/releases/download/") else {
            throw ArchiveBoxError.message("Unexpected companion download location.")
        }
        message = "Downloading ArchiveBox Server…"
        let delegate = ToolsetDownload { [weak self] done, total in
            Task { @MainActor in
                self?.progress = total > 0 ? Double(done) / Double(total) : nil
                self?.message = "Downloading \(ByteCountFormatter.string(fromByteCount: done, countStyle: .file))" +
                    (total > 0 ? " of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))" : "")
            }
        }
        let transfer = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { transfer.invalidateAndCancel() }
        let (temporary, downloadResponse) = try await transfer.download(from: asset.browser_download_url, delegate: delegate)
        guard (downloadResponse as? HTTPURLResponse)?.statusCode == 200 else { throw ArchiveBoxError.message("The companion download failed.") }
        let fm = FileManager.default
        let applications = fm.homeDirectoryForCurrentUser.appending(path: "Applications")
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        let staging = applications.appending(path: ".ArchiveBox-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let zip = staging.appending(path: "server.zip")
        try fm.moveItem(at: temporary, to: zip)
        message = "Verifying and preparing ArchiveBox Server…"; progress = nil
        let hash = try await ProcessCommand.runAsync(URL(fileURLWithPath: "/usr/bin/shasum"), ["-a", "256", zip.path])
        guard hash.status == 0, hash.output.split(whereSeparator: \.isWhitespace).first?.lowercased() == digest.dropFirst(7).lowercased() else { throw ArchiveBoxError.message("The companion download checksum did not match.") }
        let expanded = staging.appending(path: "expanded")
        let extraction = try await ProcessCommand.runAsync(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, expanded.path])
        guard extraction.status == 0 else { throw ArchiveBoxError.message(extraction.output) }
        let app = expanded.appending(path: "ArchiveBox Server.app")
        guard Bundle(url: app)?.bundleIdentifier == Self.bundleID else { throw ArchiveBoxError.message("The download is not ArchiveBox Server.") }
        let signature = try await ProcessCommand.runAsync(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--deep", "--strict", "-R=anchor apple generic and certificate leaf[subject.OU] = Q3VA4FKRSA", app.path])
        guard signature.status == 0 else { throw ArchiveBoxError.message("The companion does not have ArchiveBox’s expected signing identity.") }
        let assessment = try await ProcessCommand.runAsync(URL(fileURLWithPath: "/usr/sbin/spctl"), ["--assess", "--type", "execute", app.path])
        guard assessment.status == 0 else { throw ArchiveBoxError.message("macOS did not approve this companion. The release must be signed and notarized.") }
        try Task.checkCancellation()
        let destination = applications.appending(path: "ArchiveBox Server.app")
        // No overwrite/update logic: a running or existing installation stays intact.
        try fm.moveItem(at: app, to: destination)
        return destination
    }
    #endif
}
final class ToolsetDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    let progress: @Sendable (Int64, Int64) -> Void
    init(progress: @escaping @Sendable (Int64, Int64) -> Void) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
#endif
