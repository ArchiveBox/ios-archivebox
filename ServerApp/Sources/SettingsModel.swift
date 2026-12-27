import AppKit
import SwiftUI
import SwiftTerm
import ArchiveBoxCore

@MainActor
final class SettingsModel: ObservableObject {
    @Published var collectionDirectory: URL
    @Published var changingCollection = false
    @Published var collectionError: String?
    @Published var profileImportMessage = ""
    @Published var profileImportError: String?
    @Published var importingProfiles = false
    var showCollectionShell: (() async -> Void)?
    var terminalCompletion: CheckedContinuation<Int32?, Never>?
    private var changingCollectionTask: Task<Void, Never>?
    private var shuttingDown = false
    @Published var state = "Starting"
    @Published var cpu = "—"
    @Published var ram = "—"
    @Published var memory = MemoryBreakdown()
    @Published var processes = "—"
    @Published var disk = "Calculating…"
    @Published var detail = ""
    @Published var startupLog = ""
    @Published var ready = false
    @Published var terminalConnected = false
    @Published var interfaces = ServerInterface.current()
    @Published var networkOptions = NetworkOptions.load()
    @Published var networkURLs: [URL] = []
    @Published var settingsVisible = true
    @Published private var connectionAPIKey: String?
    var qrAPIKey: String? { ready && hasAdmin && !changingCollection ? connectionAPIKey : nil }
    private lazy var networkAccess = NetworkAccess(runtime: runtime)
    private let bonjour = ArchiveBoxBonjour()
    @Published var serverDetails: ServerDetails? {
        didSet { advertiseNetwork() }
    }
    private var sharingTask: Task<Void, Never>?
    @Published var sharingPublic = false
    @Published var sharingBusy = false
    @Published var sharingMessage: String?
    @Published var sharingError: String?
    @Published var tailscaleApprovalURL: URL?
    @Published var managementBusy = false
    @Published var managementError: String?
    @Published var tailscaleURL: URL?
    @Published var tailscaleIP: String?
    @Published var tailscaleInstalled = TailscaleNetwork.executable != nil
    var needsTailscale: Bool {
        networkOptions.internet || (networkOptions.https && networkOptions.certificate == .tailscale)
    }
    var tailscaleConnectionURL: URL? {
        // A connected Mac can still be serving only on localhost. Pair with
        // an active listener, never an address inferred from the adapter.
        guard ready, let tailscaleIP else { return nil }
        return networkURLs.first { $0.scheme == "https" && $0.host()?.hasSuffix(".ts.net") == true }
            ?? networkURLs.first { $0.host() == tailscaleIP }
    }
    var connectionURLs: [URL] {
        // A verified custom domain can terminate HTTPS upstream of Caddy.
        // Only advertise local listeners over Bonjour, but share both in the QR.
        guard let details = serverDetails, !(details.configuredBaseURL ?? "").isEmpty,
              !networkURLs.contains(details.base) else { return networkURLs }
        return networkURLs + [details.base]
    }
    var primaryConnectionURL: URL? {
        if let details = serverDetails, !(details.configuredBaseURL ?? "").isEmpty { return details.base }
        return networkURLs.first(where: { $0.scheme == "https" }) ?? networkURLs.first ?? serverDetails?.base
    }
    @Published var tailscaleError: String?
    @Published var baseURLDraft = ""
    @Published var securityModeDraft = "auto"
    @Published var restarting = false
    @Published var httpMessage: String?
    @Published var httpError: String?
    var httpChanged: Bool { baseURLDraft != (serverDetails?.configuredBaseURL ?? serverDetails?.base.absoluteString) || securityModeDraft != serverDetails?.securityMode }
    var hasAdmin: Bool { serverDetails?.hasAdmin == true }
    var didUpdateDetails: ((ServerDetails) async throws -> Void)?
    @Published var connectionError: String?
    @Published var connecting = false
    var healthy: Bool { ready && !starting && !restarting && connectionError == nil }
    var openAdmin: ((URL) -> Void)?
    let runtime: Runtime
    let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 1000, height: 350))
    private var polling: Task<Void, Never>?
    private var sizing: Task<Void, Never>?
    private var loadingDetails: Task<Void, Never>?
    private var applyingHTTP: Task<Void, Never>?
    private var previous: ContainerSample?
    private var expectedRunning = false
    private var startupFinished = false
    var starting: Bool { !startupFinished || connecting }
    private(set) var startupError: String?
    var retryStartup: (() -> Void)?
    private var lastSizeRefresh = Date.distantPast
    var terminalDelegate: TerminalDelegate!

    func refreshStartupLog() async {
        let log = runtime.home.appendingPathComponent("desktop.log")
        startupLog = await Task.detached {
            guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
            defer { try? handle.close() }
            do {
                let size = try handle.seekToEnd()
                let offset = size > 16_384 ? size - 16_384 : 0
                try handle.seek(toOffset: offset)
                let data = try handle.readToEnd() ?? Data()
                var lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                if offset > 0, !lines.isEmpty { lines.removeFirst() }
                return lines.suffix(5).joined(separator: "\n")
            } catch { return "Could not read startup log: \(error.localizedDescription)" }
        }.value
    }

    init(runtime: Runtime) {
        self.runtime = runtime
        collectionDirectory = runtime.collectionDirectory
        terminal.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        terminal.nativeForegroundColor = .textColor
        terminal.nativeBackgroundColor = .textBackgroundColor
        terminalDelegate = TerminalDelegate(model: self)
        terminal.processDelegate = terminalDelegate
    }

    func finishStartup() async throws {
        detail = "Loading server configuration…"
        await refreshTailscale()
        let details = try await Task.detached { [runtime] in try runtime.management() }.value
        // First-run admin setup must remain on loopback. A missing optional
        // network or occupied port must not block local server startup.
        if details.hasAdmin { await refreshListeners() }
        await refreshManagedTailscaleHTTPS()
        serverDetails = details
        baseURLDraft = details.configuredBaseURL ?? details.base.absoluteString
        securityModeDraft = details.securityMode
        detail = details.hasAdmin ? "Signing in to the server…" : "Preparing first-time setup…"
        try await didUpdateDetails?(details)
        connectionAPIKey = details.hasAdmin ? try await Task.detached { [runtime] in try runtime.browserAPIKey() }.value : nil
        didStart()
        importBrowserProfiles()
    }

    func importBrowserProfiles() {
        guard ready, !importingProfiles, !shuttingDown else { return }
        importingProfiles = true
        profileImportError = nil
        profileImportMessage = "Checking browser profiles…"
        Task {
            defer { importingProfiles = false }
            do {
                try await Task.detached { [runtime] in
                    try runtime.seedBrowserPersonas { message in
                        Task { @MainActor in self.profileImportMessage = message }
                    }
                }.value
                profileImportMessage = "Browser profiles imported. Existing and deleted Personas are left unchanged."
            } catch {
                profileImportMessage = ""
                profileImportError = error.localizedDescription
                runtime.appendLog("Browser profile import: " + error.localizedDescription)
            }
        }
    }

    func retry() {
        // A failed first launch may have stopped before the runtime was
        // created. Resume the normal startup path, including account setup.
        guard startupError != nil, !starting, !restarting, !changingCollection, !shuttingDown else { return }
        pauseMonitoring()
        startupFinished = false
        startupError = nil
        connectionError = nil
        state = "Starting"
        detail = ""
        startupLog = ""
        retryStartup?()
        monitor()
    }

    private func failureMessage(_ error: String) -> String {
        if error.contains("No space left on device") || error.contains("Disk quota exceeded") {
            return "There isn’t enough space to open your archive. Free up disk space and try again."
        }
        if error.contains("Resource deadlock avoided"), FileManager.default.isUbiquitousItem(at: collectionDirectory) {
            return "Some archive files are in iCloud. In Finder, select your archive folder and choose Keep Downloaded, then try again."
        }
        // Single-line setup errors already include their recovery action.
        if !error.contains("\n"), error.count < 240 { return error }
        return "ArchiveBox couldn’t open your archive. Check that the folder is available and try again."
    }

    func didStart(error: String? = nil) {
        startupFinished = true
        startupError = error
        connectionError = error.map(failureMessage)
        expectedRunning = error == nil
        state = error == nil ? "Running" : "Failed to start"
        ready = error == nil
        detail = connectionError ?? ""
        if ready, polling != nil { refreshDetails() }
    }

    func monitor() {
        guard polling == nil else { return }
        refreshSize()
        refreshDetails()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Date().timeIntervalSince(lastSizeRefresh) >= 30 { refreshSize(); refreshDetails() }
                if startupFinished {
                    let value = await Task.detached { [runtime] in runtime.sample() }.value
                    if Task.isCancelled { return }
                    apply(value)
                    // Only the Settings screen requests this extra lightweight read;
                    // toolbar/menu summaries keep using the existing container total.
                    let breakdown = await Task.detached { [runtime] in runtime.memoryBreakdown() }.value
                    if Task.isCancelled { return }
                    memory = breakdown
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func pauseMonitoring() { polling?.cancel(); polling = nil; previous = nil }

    func apply(_ sample: ContainerSample) {
        guard !restarting else { return }
        ready = sample.state == "running" && startupError == nil
        if ready {
            state = connectionError == nil ? "Running" : "Connection failed"
            detail = connectionError ?? sample.error ?? ""
        } else if expectedRunning {
            state = "Crashed / stopped unexpectedly"
            detail = sample.error ?? "The container was running but is now \(sample.state). The runtime does not report an exit reason."
        } else {
            state = startupError == nil ? "Stopped" : "Failed to start"
            detail = startupError.map(failureMessage) ?? sample.error ?? ""
        }
        cpu = "—"
        if ready, let before = previous, before.state == "running",
           let old = before.cpuUsec, let now = sample.cpuUsec, now >= old, sample.time > before.time {
            cpu = String(format: "%.0f%%", (now - old) / 1_000_000 / (sample.time - before.time) * 100)
        }
        ram = sample.memory.map { String(format: "%.0f MB", Double($0) / 1_048_576) } ?? "—"
        processes = sample.processes.map(String.init) ?? "—"
        previous = sample
    }

    func refreshSize() {
        guard sizing == nil else { return }
        lastSizeRefresh = Date()
        sizing = Task {
            do { disk = try await Task.detached { [runtime] in try runtime.collectionSize() }.value }
            catch { disk = "Unavailable" }
            sizing = nil
        }
    }

    func refreshDetails() {
        guard ready, loadingDetails == nil, !managementBusy, !sharingBusy, !restarting else { return }
        loadingDetails = Task {
            let previous = interfaces
            _ = await updateUsers()
            await refreshTailscale()
            // Rebind the saved choices, never partially edited form values.
            if hasAdmin && previous != interfaces {
                await refreshListeners()
                await refreshManagedTailscaleHTTPS()
            }
            loadingDetails = nil
        }
    }

    func refreshTailscaleAvailability() {
        tailscaleInstalled = TailscaleNetwork.executable != nil
        if !tailscaleInstalled { tailscaleIP = nil; tailscaleURL = nil }
    }

    private func refreshTailscale() async {
        refreshTailscaleAvailability()
        interfaces = ServerInterface.current()
        do {
            let status = try await TailscaleNetwork.read()
            tailscaleIP = status.Self?.TailscaleIPs?.first(where: { !$0.contains(":") })
            tailscaleURL = tailscaleConnectionURL
            tailscaleError = nil
        } catch {
            tailscaleIP = nil; tailscaleURL = nil
            tailscaleError = error.localizedDescription
        }
    }

    func updateUsers(username: String? = nil, email: String = "", password: String = "") async -> Bool {
        guard ready, !managementBusy, !restarting else { return false }
        managementBusy = true; managementError = nil
        defer { managementBusy = false }
        do {
            let hadAdmin = hasAdmin
            let refreshDraft = serverDetails == nil || !httpChanged
            serverDetails = try await Task.detached { [runtime] in
                try runtime.management(username: username, email: email, password: password)
            }.value
            // Admin creation may happen in this window or another client.
            // Enable the saved listeners only once setup has finished.
            if hasAdmin && !hadAdmin { await refreshListeners() }
            if hadAdmin && !hasAdmin { await stopNetworkAccess() }
            if refreshDraft, let serverDetails {
                baseURLDraft = serverDetails.configuredBaseURL ?? serverDetails.base.absoluteString; securityModeDraft = serverDetails.securityMode
            }
            if let serverDetails {
                connecting = true
                defer { connecting = false }
                try await didUpdateDetails?(serverDetails)
                connectionAPIKey = serverDetails.hasAdmin ? try await Task.detached { [runtime] in try runtime.browserAPIKey() }.value : nil
            }
            connectionError = nil
            return true
        } catch {
            connectionError = error.localizedDescription
            state = "Connection failed"
            managementError = error.localizedDescription
            return false
        }
    }

    func restartContainer(savingHTTPSettings: Bool = false) {
        guard runtime.ownsService, !starting, !managementBusy, !restarting, !shuttingDown,
              !savingHTTPSettings || httpChanged else { return }
        restarting = true; httpError = nil
        httpMessage = savingHTTPSettings ? "Saving settings and restarting the container…" : "Restarting the container…"
        pauseMonitoring()
        let base = baseURLDraft, mode = securityModeDraft
        applyingHTTP = Task {
            defer { restarting = false; applyingHTTP = nil; monitor() }
            do {
                let updated = try await Task.detached { [runtime] in
                    if savingHTTPSettings {
                        return try await runtime.applyHTTPSettings(baseURL: base, securityMode: mode)
                    }
                    return try await runtime.restartContainer()
                }.value
                serverDetails = updated
                // A plain restart must not apply or discard unfinished HTTP edits.
                if savingHTTPSettings {
                    baseURLDraft = updated.configuredBaseURL ?? updated.base.absoluteString; securityModeDraft = updated.securityMode
                }
                try await didUpdateDetails?(updated)
                startupError = nil
                expectedRunning = true
                connectionError = nil
                ready = true; state = "Running"
                httpMessage = savingHTTPSettings ? "Settings saved. Container restarted." : "Container restarted."
            } catch {
                connectionError = error.localizedDescription
                state = "Connection failed"
                httpMessage = nil; httpError = error.localizedDescription
            }
        }
    }

    func finishHTTPChange() async { await applyingHTTP?.value }

    func chooseCollection() {
        guard runtime.ownsService, !managementBusy, !restarting, changingCollectionTask == nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false; picker.directoryURL = collectionDirectory
        picker.prompt = "Use this folder"
        guard picker.runModal() == .OK, let directory = picker.url else { return }
        restarting = true; changingCollection = true; collectionError = nil
        // The previous startup error is not the outcome of this new init.
        // Keep its log history, but don't display it as a current failure.
        detail = ""
        pauseMonitoring()
        changingCollectionTask = Task {
            defer { changingCollection = false; restarting = false; changingCollectionTask = nil }
            await loadingDetails?.value
            await sizing?.value
            guard !shuttingDown else { return }
            do {
                try await Task.detached { [runtime] in try runtime.prepareCollection(directory) }.value
                guard !shuttingDown else { return }
                // Stopping the container ends its shell. Drain that exit before
                // attaching init: SwiftTerm.terminate() cancels the exit monitor,
                // and signalling the CLI alone can leave interactive Bash running.
                if terminalConnected, terminal.process.shellPid > 0 {
                    _ = await withCheckedContinuation { terminalCompletion = $0 }
                }
                collectionDirectory = runtime.collectionDirectory
                ready = false; state = "Initializing collection"; serverDetails = nil
                disk = "Calculating…"; baseURLDraft = ""; securityModeDraft = "auto"; tailscaleURL = nil
                await showCollectionShell?()
                guard !shuttingDown else { return }
                terminalConnected = true
                let status = await withCheckedContinuation { terminalCompletion = $0
                    terminal.startProcess(executable: runtime.cli.path, args: runtime.initializeCollectionArguments,
                        environment: ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" })
                }
                guard !shuttingDown else { return }
                guard status == 0 else { throw ArchiveBoxError.message("archivebox init exited with status \(status.map(String.init) ?? "unknown"). Choose the folder again to retry; see Shell for details.") }
                state = "Starting server"
                try await Task.detached { [runtime] in try await runtime.startCollection() }.value
                restarting = false
                // Clear a previous failed startup too, or the next status sample
                // would mark this successfully started collection as failed.
                didStart()
                _ = await updateUsers()
                refreshSize()
                connectTerminal(focus: false)
                importBrowserProfiles()
            } catch {
                restarting = false
                let sample = await Task.detached { [runtime] in runtime.sample() }.value
                apply(sample)
                if !ready { state = "Collection setup failed" }
                collectionError = error.localizedDescription
                terminal.feed(text: "\r\n\(error.localizedDescription)\r\n")
            }
        }
    }

    func finishCollectionChange() async { await changingCollectionTask?.value }

    func connectTerminal(focus: Bool = true) {
        guard ready, !restarting, !terminalConnected else { return }
        terminalConnected = true
        // The existing image entrypoint selects its writable unprivileged user and
        // environment. A PTY on both sides preserves password prompts and signals.
        terminal.startProcess(executable: runtime.cli.path,
            args: ["exec", "--interactive", "--tty", "--env", "TERM=xterm-256color",
                   "--workdir", "/data", runtime.name, "/app/bin/docker_entrypoint.sh",
                   // Run help before replacing this process with the interactive
                   // shell, so startup output cannot race PTY input or get lost.
                   "/bin/bash", "--noprofile", "--norc", "-c",
                   "printf '$ archivebox help\\n'; archivebox help; exec /bin/bash --noprofile --norc -i"],
            environment: ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" })
        if focus { terminal.window?.makeFirstResponder(terminal) }
    }

    func shutdown() {
        shuttingDown = true; pauseMonitoring(); sizing?.cancel()
        terminalCompletion?.resume(returning: nil); terminalCompletion = nil
        terminal.terminate()
    }
}

@MainActor final class TerminalDelegate: LocalProcessTerminalViewDelegate {
    weak var model: SettingsModel?
    init(model: SettingsModel) { self.model = model }
    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor [weak self] in
            guard let model = self?.model else { return }
            model.terminalConnected = false
            if let completion = model.terminalCompletion {
                model.terminalCompletion = nil; completion.resume(returning: exitCode); return
            }
            model.terminal.feed(text: "\r\n[Shell exited\(exitCode.map { " (status \($0))" } ?? ""). Click Connect to open a new shell.]\r\n")
        }
    }
}

struct EmbeddedTerminal: NSViewRepresentable {
    let terminal: LocalProcessTerminalView
    func makeNSView(context: Context) -> LocalProcessTerminalView { terminal }
    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {}
}

extension SettingsModel {
    func setInternetAccess(_ enabled: Bool) {
        networkOptions.internet = enabled
        if enabled {
            networkOptions.https = true
            networkOptions.certificate = .tailscale
        } else if networkOptions.certificate == .tailscale && !networkOptions.tailnet && networkOptions.any != true {
            networkOptions.https = false
        }
        startSharing()
    }

    // Reconstruct the applied HTTPS address after relaunch without enabling or
    // exposing anything. A checkbox must not claim that an absent Funnel works.
    private func refreshManagedTailscaleHTTPS() async {
        let port = UserDefaults.standard.integer(forKey: "archiveboxManagedTailscaleHTTPSPort")
        guard networkOptions.https, networkOptions.certificate == .tailscale, port != 0,
              let cli = TailscaleNetwork.executable else { return }
        do {
            let result = try await ProcessCommand.runAsync(cli, ["serve", "status", "--json"], timeout: 8)
            guard result.status == 0,
                  let config = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any] else {
                throw ArchiveBoxError.message("Could not check Tailscale HTTPS. Apply access settings to verify it again.")
            }
            let web = config["Web"] as? [String: [String: Any]] ?? [:]
            let publicListeners = config["AllowFunnel"] as? [String: Bool] ?? [:]
            guard let entry = web.first(where: { key, value in
                let handlers = value["Handlers"] as? [String: [String: String]]
                return key.hasSuffix(":\(port)") && handlers?.count == 1 && handlers?["/"]?["Proxy"] == "http://127.0.0.1:5797"
            }), let url = URL(string: "https://" + entry.key) else {
                throw ArchiveBoxError.message("The saved Tailscale HTTPS listener is missing. Apply access settings to restore it.")
            }
            sharingPublic = publicListeners[entry.key] == true
            guard sharingPublic == networkOptions.internet else {
                throw ArchiveBoxError.message("Tailscale's internet access differs from these settings. Apply access settings to restore your choice.")
            }
            _ = try await ArchiveBoxClient().discoverServer(url.absoluteString)
            tailscaleURL = url
            networkURLs.append(url)
        } catch { sharingError = error.localizedDescription }
    }

    private func refreshListeners() async {
        guard runtime.ownsService, !shuttingDown else { return }
        do {
            networkURLs = try await networkAccess.start(options: NetworkOptions.load())
            advertiseNetwork()
        } catch {
            await stopNetworkAccess()
            sharingError = error.localizedDescription
        }
    }

    enum SharingMode { case direct, serve, funnel }
    func startSharing(mode: SharingMode = .direct) {
        guard sharingTask == nil else { return }
        refreshTailscaleAvailability()
        guard tailscaleInstalled || (mode == .direct && !needsTailscale) else {
            sharingError = "Install Tailscale to use Tailscale network access, Serve, or Funnel."
            return
        }
        UserDefaults.standard.set(String(describing: mode), forKey: "networkSetupChoice")
        sharingTask = Task { await enableSharing(mode: mode); sharingTask = nil }
    }
    func finishPrivateSharing() async { await sharingTask?.value }

    /// Configure only an unused HTTPS listener; never replace another app's proxy or Funnel.
    func enableSharing(mode: SharingMode) async {
        if mode == .direct { await enableDirectSharing(); return }
        let publicAccess = mode == .funnel
        guard ready, hasAdmin, runtime.ownsService, !managementBusy, !restarting, !starting,
              !sharingBusy, !httpChanged, let previous = serverDetails else { return }
        sharingBusy = true; sharingMessage = "Checking Tailscale…"; sharingError = nil; tailscaleApprovalURL = nil
        defer { sharingBusy = false; if !shuttingDown { monitor() } }
        pauseMonitoring()
        await loadingDetails?.value
        var changedListener: (port: Int, previousPublic: Bool?)?
        var settingsChanged = false
        var executable: URL?
        do {
            let network = try await TailscaleNetwork.read()
            guard let name = network.Self?.hostname, let cli = TailscaleNetwork.executable else {
                throw ArchiveBoxError.message("Open Tailscale and connect this Mac, then try again.")
            }
            executable = cli
            let existing = try await ProcessCommand.runAsync(cli, ["serve", "status", "--json"], timeout: 8)
            guard existing.status == 0, let config = try JSONSerialization.jsonObject(with: Data(existing.output.utf8)) as? [String: Any] else {
                throw ArchiveBoxError.message("Could not check existing Tailscale sharing. No settings were changed.")
            }
            let tcp = config["TCP"] as? [String: Any] ?? [:]
            let web = config["Web"] as? [String: [String: Any]] ?? [:]
            let funnel = config["AllowFunnel"] as? [String: Bool] ?? [:]
            let backend = "http://127.0.0.1:5797"
            let reusable = [443, 8443].first { port in
                let key = "\(name):\(port)"
                let handlers = web[key]?["Handlers"] as? [String: [String: String]]
                return handlers?.count == 1 && handlers?["/"]?["Proxy"] == backend
            }
            guard let port = reusable ?? [443, 8443].first(where: { tcp[String($0)] == nil && funnel["\(name):\($0)"] != true }) else {
                throw ArchiveBoxError.message("Tailscale ports 443 and 8443 already serve other apps. Use the advanced guide to choose another port; existing services were kept.")
            }
            let address = URL(string: "https://\(name)\(port == 443 ? "" : ":\(port)")")!
            let previousPublic = reusable.map { funnel["\(name):\($0)"] == true }
            if previousPublic != publicAccess {
                // Record before invoking the CLI: a timeout can happen after it changes config.
                changedListener = (port, previousPublic)
                sharingMessage = publicAccess ? "Creating a public HTTPS address…" : "Creating a private HTTPS address…"
                let result = try await ProcessCommand.runAsync(cli, [publicAccess ? "funnel" : "serve", "--yes", "--bg", "--https=\(port)", backend], timeout: 25) { [weak self] output in
                    // Tailscale can require the owner to enable HTTPS in their browser.
                    let urls = output.split(whereSeparator: \.isWhitespace).compactMap { URL(string: String($0)) }
                    if let link = urls.first(where: { $0.scheme == "https" && $0.host() == "login.tailscale.com" }) {
                        Task { @MainActor [weak self] in self?.tailscaleApprovalURL = link }
                    }
                }
                guard result.status == 0 else { throw ArchiveBoxError.message("Tailscale could not enable sharing. Open its approval link if shown, then try again.") }

            }
            sharingMessage = "Saving the address and restarting ArchiveBox…"
            restarting = true
            let updated: ServerDetails
            if (previous.configuredBaseURL ?? previous.base.absoluteString) == networkOptions.baseURL, previous.securityMode == networkOptions.effectiveSecurityMode {
                updated = previous
            } else {
                settingsChanged = true
                let options = networkOptions
                updated = try await Task.detached { [runtime] in
                    try await runtime.applyHTTPSettings(baseURL: options.baseURL, securityMode: options.effectiveSecurityMode)
                }.value
            }
            sharingMessage = "Verifying the HTTPS address and ArchiveBox API…"
            _ = try await ArchiveBoxClient().discoverServer(address.absoluteString)
            let check = try await ProcessCommand.runAsync(cli, ["serve", "status", "--json"], timeout: 8)
            let checked = try JSONSerialization.jsonObject(with: Data(check.output.utf8)) as? [String: Any]
            let publicListeners = checked?["AllowFunnel"] as? [String: Bool] ?? [:]
            guard check.status == 0, (publicListeners["\(name):\(port)"] == true) == publicAccess else {
                throw ArchiveBoxError.message("Tailscale’s access setting did not match the requested mode.")
            }
            try await didUpdateDetails?(updated)
            UserDefaults.standard.set(port, forKey: "archiveboxManagedTailscaleHTTPSPort")
            sharingPublic = publicAccess
            if !networkURLs.contains(address) { networkURLs.append(address) }
            serverDetails = updated; baseURLDraft = updated.configuredBaseURL ?? updated.base.absoluteString; securityModeDraft = updated.securityMode
            tailscaleURL = address; connectionError = nil; ready = true; state = "Running"
            sharingMessage = publicAccess
                ? "Funnel is enabled and the HTTPS API works from this Mac. Check from a phone with Wi-Fi and Tailscale off to confirm access from outside your network."
                : "On your other device, connect to Tailscale and choose Find ArchiveBox servers."
            restarting = false
            advertiseNetwork()
        } catch {
            let problem = error.localizedDescription
            var recovery = ""
            if settingsChanged {
                do {
                    let restored = try await Task.detached { [runtime] in
                        try await runtime.applyHTTPSettings(baseURL: previous.configuredBaseURL ?? previous.base.absoluteString, securityMode: previous.securityMode)
                    }.value
                    try await didUpdateDetails?(restored)
                    serverDetails = restored; baseURLDraft = restored.configuredBaseURL ?? restored.base.absoluteString; securityModeDraft = restored.securityMode
                    recovery = " Previous ArchiveBox settings restored."
                } catch { recovery = " Could not restore the previous address: \(error.localizedDescription). Check HTTP, TLS, and DNS settings." }
            }
            if let changedListener, let executable {
                do {
                    let args: [String]
                    if let wasPublic = changedListener.previousPublic {
                        args = [wasPublic ? "funnel" : "serve", "--yes", "--bg", "--https=\(changedListener.port)", "http://127.0.0.1:5797"]
                    } else { args = [publicAccess ? "funnel" : "serve", "--https=\(changedListener.port)", "off"] }
                    let result = try await ProcessCommand.runAsync(executable, args, timeout: 8)
                    if result.status != 0 { recovery += " Could not restore the Tailscale listener on \(changedListener.port)." }
                } catch { recovery += " Could not restore the Tailscale listener on \(changedListener.port)." }
            }
            restarting = false; sharingMessage = nil; sharingError = problem + recovery
        }
    }
}


extension SettingsModel {
    private func enableDirectSharing() async {
        await applyNetworkOptions()
    }
    func advertiseNetwork() {
        // Publish only Caddy's concrete addresses. Never advertise the
        // loopback backend, a configured public URL or a Funnel endpoint.
        bonjour.publish(networkAccess.urls, interfaces: interfaces)
    }
    func stopNetworkAccess() async {
        bonjour.publish([], interfaces: [])
        await networkAccess.stop()
        networkURLs = []
    }

    func applyNetworkOptions() async {
        guard ready, hasAdmin, runtime.ownsService, !managementBusy, !restarting, !starting,
              !sharingBusy, let previous = serverDetails else { return }
        let options = networkOptions
        let oldOptions = NetworkOptions.load()
        sharingBusy = true; sharingMessage = "Preparing network access…"; sharingError = nil
        pauseMonitoring(); await loadingDetails?.value
        defer { sharingBusy = false; restarting = false; if !shuttingDown { monitor() } }
        var changed = false
        do {
            if options.internet && (!options.https || options.certificate != .tailscale) {
                throw ArchiveBoxError.message("For automatic internet access choose HTTPS with Tailscale Serve / Funnel. Other providers need their domain, certificate and public routing configured in certificate setup first.")
            }
            if options.https && options.certificate != .tailscale && options.certificate != .own {
                throw ArchiveBoxError.message("Complete certificate setup, then select My own certificate to import the certificate and key, or use an existing HTTPS proxy address.")
            }
            if options.https && options.certificate == .tailscale && !options.tailnet && options.any != true && !options.internet {
                throw ArchiveBoxError.message("Enable Tailscale network access to use private Serve HTTPS, or choose a certificate for your LAN hostname.")
            }
            if options.https && options.certificate == .own && options.baseURL.isEmpty {
                throw ArchiveBoxError.message("Enter the HTTPS hostname covered by your certificate as BASE_URL.")
            }
            networkURLs = try await networkAccess.start(options: options)
            restarting = true; sharingMessage = "Applying ArchiveBox’s address and security mode…"
            let updated: ServerDetails
            if (previous.configuredBaseURL ?? previous.base.absoluteString) == options.baseURL && previous.securityMode == options.effectiveSecurityMode { updated = previous }
            else {
                changed = true
                updated = try await Task.detached { [runtime] in
                    try await runtime.applyHTTPSettings(baseURL: options.baseURL, securityMode: options.effectiveSecurityMode)
                }.value
            }
            let checkURLs = options.baseURL.isEmpty ? networkURLs : [try ServerAddress.normalize(options.baseURL)]
            // Caddy opens every socket before reporting ready. Check the API
            // once per adapter: a dual-stack VPN may not route its own IPv6.
            var verified = Set<UInt32>()
            for url in checkURLs {
                if let local = interfaces.first(where: { $0.address == url.host() || $0.host == url.host() }),
                   !verified.insert(local.index).inserted { continue }
                _ = try await ArchiveBoxClient().discoverServer(url.absoluteString)
            }
            try await didUpdateDetails?(updated)
            serverDetails = updated; baseURLDraft = updated.configuredBaseURL ?? updated.base.absoluteString; securityModeDraft = updated.securityMode
            ready = true; state = "Running"; connectionError = nil
            advertiseNetwork()
            sharingMessage = "Network addresses verified."
            if options.https && options.certificate == .tailscale {
                sharingBusy = false; restarting = false
                await enableSharing(mode: options.internet ? .funnel : .serve)
                if let error = sharingError { throw ArchiveBoxError.message(error) }
            } else {
                try await removeManagedTailscaleHTTPS()
            }
            options.save()
        } catch {
            var message = error.localizedDescription
            if changed {
                do {
                    let restored = try await Task.detached { [runtime] in
                        try await runtime.applyHTTPSettings(baseURL: previous.configuredBaseURL ?? previous.base.absoluteString, securityMode: previous.securityMode)
                    }.value
                    try await didUpdateDetails?(restored)
                    serverDetails = restored; baseURLDraft = restored.configuredBaseURL ?? restored.base.absoluteString; securityModeDraft = restored.securityMode
                    message += " Previous server settings restored."
                } catch { message += " Could not restore server settings: \(error.localizedDescription)" }
            }
            do {
                networkURLs = try await networkAccess.start(options: oldOptions)
            }
            catch { await stopNetworkAccess(); message += " Previous network listeners could not restart." }
            advertiseNetwork(); sharingMessage = nil; sharingError = message
            networkOptions.internet = oldOptions.internet
        }
    }

    private func removeManagedTailscaleHTTPS() async throws {
        let port = UserDefaults.standard.integer(forKey: "archiveboxManagedTailscaleHTTPSPort")
        guard port != 0 else { return }
        guard let cli = TailscaleNetwork.executable else { throw ArchiveBoxError.message("Open Tailscale to turn off the previous HTTPS listener.") }
        let status = try await ProcessCommand.runAsync(cli, ["serve", "status", "--json"], timeout: 8)
        guard status.status == 0 else { throw ArchiveBoxError.message("Could not check the previous Tailscale HTTPS listener.") }
        let config = try JSONSerialization.jsonObject(with: Data(status.output.utf8)) as? [String: Any] ?? [:]
        let web = config["Web"] as? [String: [String: Any]] ?? [:]
        let entries = web.filter { $0.key.hasSuffix(":\(port)") }
        if !entries.isEmpty {
            guard entries.values.allSatisfy({ entry in
                let handlers = entry["Handlers"] as? [String: [String: String]]
                return handlers?.count == 1 && handlers?["/"]?["Proxy"] == "http://127.0.0.1:5797"
            }) else { throw ArchiveBoxError.message("The previous Tailscale listener now serves another app. Review it in Tailscale before changing access here.") }
            let disabled = try await ProcessCommand.runAsync(cli, ["serve", "--https=\(port)", "off"], timeout: 8)
            guard disabled.status == 0 else { throw ArchiveBoxError.message("Could not turn off the previous Tailscale HTTPS listener.") }
            let check = try await ProcessCommand.runAsync(cli, ["serve", "status", "--json"], timeout: 8)
            let remaining = try JSONSerialization.jsonObject(with: Data(check.output.utf8)) as? [String: Any]
            let tcp = remaining?["TCP"] as? [String: Any] ?? [:]
            guard check.status == 0, tcp[String(port)] == nil else { throw ArchiveBoxError.message("The previous Tailscale HTTPS listener is still active.") }
        }
        UserDefaults.standard.removeObject(forKey: "archiveboxManagedTailscaleHTTPSPort")
        sharingPublic = false
    }
}
