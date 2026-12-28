import ArchiveBoxCore
import SwiftUI
import WebKit

@MainActor @Observable
final class SettingsModel {
    // Correlate async validation phases without recording server URLs or keys.
    // A populated SecureField alone does not prove that token validation ran.
    private let validationDiagnosticID = String(UUID().uuidString.prefix(8))
    var rememberedServers: [ServerConfiguration] = []
    var quickSwitchServers: [ServerConfiguration] {
        rememberedServers
    }
    var switchingServer = false

    func refreshShareServer() {
        // A foregrounded app may still have a different server's pages open.
        // Leave an unfinished connection draft alone on ordinary app switches.
        guard let server_id, let registry = try? AppEnvironment.store.load(),
              let saved = registry.active_server, saved.id != server_id,
              saved.id == registry.default_server_ids.first, saved.hasAPIKey else { return }
        useRememberedServer(saved)
    }

    func useRememberedServer(_ configuration: ServerConfiguration) {
        do {
            var registry = try AppEnvironment.store.load()
            guard let saved = registry.servers.first(where: { $0.id == configuration.id }) else { return }
            if registry.active_server_id != saved.id {
                registry.active_server_id = saved.id
                try AppEnvironment.store.save(registry)
            }
            serverChanged()
            #if os(macOS)
            connectionMode = [ServerAddress.localAPI, ServerAddress.localServer].contains(saved.server) ? .local : .remote
            UserDefaults.standard.set(connectionMode.rawValue, forKey: "connectionMode")
            #else
            showLocalServer = LocalServer.installed && saved.server.absoluteString == LocalServer.address
            #endif
            server_id = saved.id
            serverText = saved.server.absoluteString
            tokenText = saved.token
            persona = saved.persona ?? ""
            dismissSetupGuide()
            ArchiveSystemIndex.connectionChanged()
            switchingServer = true
            busy = true
            validation = Task {
                defer { if !Task.isCancelled { switchingServer = false } }
                await testServer()
                guard !Task.isCancelled, verifiedServer != nil, !tokenText.isEmpty else { return }
                await testToken()
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func forgetServer(_ configuration: ServerConfiguration) {
        do {
            var registry = try AppEnvironment.store.load()
            let forgotten = registry.servers.filter { $0.server == configuration.server }
            let current = server_id == configuration.id || (try? ServerAddress.normalize(serverText)) == configuration.server
            for saved in forgotten { registry.remove(saved.id) }
            if current { registry.active_server_id = nil }
            try AppEnvironment.store.save(registry)
            for saved in forgotten {
                UserDefaults.standard.removeObject(forKey: "share.recentTags." + saved.id)
            }
            rememberedServers = registry.servers
            if current { serverChanged(); serverText = "" }
            #if os(iOS)
            if configuration.server.absoluteString == LocalServer.address { localServer.stop() }
            #endif
            ArchiveSystemIndex.connectionChanged()
        } catch { errorMessage = error.localizedDescription }
    }
    var showsSetupGuide = !UserDefaults.standard.bool(forKey: "setupGuideDismissed")

    func dismissSetupGuide() {
        UserDefaults.standard.set(true, forKey: "setupGuideDismissed")
        showsSetupGuide = false
    }

    func resetSetup() {
        do {
            try AppEnvironment.store.clear()
            rememberedServers = []
            ArchiveSystemIndex.connectionChanged()
            #if os(macOS)
            localServer.cancel()
            connectionMode = .remote
            UserDefaults.standard.removeObject(forKey: "connectionMode")
            #else
            localServer.stop()
            #endif
            serverChanged()
            serverText = ""
            UserDefaults.standard.removeObject(forKey: "setupGuideDismissed")
            showsSetupGuide = true
        } catch { errorMessage = error.localizedDescription }
    }

    func useDiscoveredServer(_ url: URL) {
        #if os(macOS)
        selectConnection(.remote)
        #endif
        serverChanged()
        serverText = url.absoluteString
        dismissSetupGuide()
        scheduleValidation()
    }

    func useConnectionLink(_ addresses: [URL], apiKey: String? = nil) {
        guard let url = addresses.first else { return }
        if addresses.count == 1 { useConnectionLink(url, apiKey: apiKey); return }
        // A scan is an address suggestion. Never splice an unfamiliar route
        // into an existing set of credentials based on one shared address.
        if let saved = rememberedServers.first(where: { Set($0.addresses) == Set(addresses) }) {
            useRememberedServer(saved)
            return
        }
        #if os(macOS)
        selectConnection(.remote)
        #endif
        serverChanged()
        pendingConnection = ServerConfiguration(server: url, token: "", addresses: addresses)
        serverText = url.absoluteString
        dismissSetupGuide()
        scheduleValidation(debounce: false)
    }

    func useConnectionLink(_ url: URL, apiKey: String?) {
        guard let apiKey, !apiKey.isEmpty else { useDiscoveredServer(url); return }
        #if os(macOS)
        selectConnection([ServerAddress.localAPI, ServerAddress.localServer].contains(url) ? .local : .remote)
        #endif
        serverChanged()
        serverText = url.absoluteString
        dismissSetupGuide()
        validation = Task {
            await testServer()
            guard !Task.isCancelled, verifiedServer != nil else { return }
            tokenText = apiKey
            await testToken() // Validates and persists to Keychain before loading personas.
            if !Task.isCancelled, verifiedToken != nil { save() }
        }
    }

    private var recoveryAttempted = false
    private var allowsAutomaticRecoveryNavigation = true
    private var rejectedSavedKey: String?
    private var recoveryServer: URL?
    var recoveringSavedKey: Bool { rejectedSavedKey != nil && recoveryServer == verifiedServer }

    private var canImportLoginKey: Bool {
        tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            (recoveringSavedKey && tokenText == rejectedSavedKey)
    }

    func useWebLogin(_ page: WKWebView, authentication: BrowserAuthentication) {
        guard let server = verifiedServer, verifiedToken == nil,
              canImportLoginKey, !busy,
              let url = page.url, BrowserAuthentication.isTrustedAdminPage(url, server: server) else { return }
        validation?.cancel()
        busy = true
        validation = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                guard let token = try await authentication.apiKey(from: page, server: server) else { return }
                try Task.checkCancellation()
                guard verifiedServer == server, verifiedToken == nil,
                      canImportLoginKey, token != rejectedSavedKey else { return }
                tokenText = token
                // Use the normal verification + Keychain path. A page-provided
                // value is never saved before the configured server validates it.
                await testToken()
                if !Task.isCancelled, verifiedToken == token, errorMessage == nil {
                    savedMessage = "Signed in. Your API key was configured automatically."
                }
            } catch {
                if !Task.isCancelled { tokenError = "Couldn’t configure your API key automatically. You can still copy and paste it from the server’s API Keys page." }
            }
        }
    }

    var adminDestination: URL?
    var adminNavigationID = UUID()
    func preserveExplicitNavigation() {
        allowsAutomaticRecoveryNavigation = false
    }

    func openAdmin(_ url: URL?, forAutomaticRecovery: Bool = false) {
        guard let url else { return }
        if forAutomaticRecovery {
            // A slow saved-key check must not pull users off a screen they chose.
            guard allowsAutomaticRecoveryNavigation else { return }
        } else {
            preserveExplicitNavigation()
        }
        adminDestination = url; adminNavigationID = UUID()
    }

    private var pendingConnection: ServerConfiguration?
    var server_id: String?
    var serverText = ""
    var tokenText = ""
    var verifiedServer: URL?
    var verifiedToken: String?
    var serverMessage: String?
    var tokenMessage: String?
    var errorMessage: String?
    var savedMessage: String?
    var personas: [ServerPersona] = []
    var persona = ""
    var personaError: String?
    var personasLoaded = false
    var busy = false
    // Keep the last successful sample beyond the sidebar view's lifetime. Sleep,
    // background cancellation and temporary network failures do not erase it.
    private struct SidebarSample {
        let progress: SidebarProgress
        let latency: Int
        let refreshedAt: Date
        let server: URL
        let token: String
    }

    private var sidebarSample: SidebarSample?
    var sidebarStatus: (progress: SidebarProgress, latency: Int, refreshedAt: Date)? {
        guard let sample = sidebarSample, sample.server == verifiedServer, sample.token == verifiedToken else { return nil }
        return (sample.progress, sample.latency, sample.refreshedAt)
    }

    func refreshSidebarProgress(server: URL, token: String, authentication: BrowserAuthentication) async throws {
        // Use the embedded pages' in-memory session. A result can outlive
        // the screen or the selected account while Passwords is open.
        let start = ContinuousClock.now
        let progress = try await authentication.sidebarProgress(server: server, token: token)
        try Task.checkCancellation()
        guard server == verifiedServer, token == verifiedToken else { return }
        let elapsed = start.duration(to: .now).components
        let latency = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        sidebarSample = SidebarSample(
            progress: progress.retainingCollection(from: sidebarStatus?.progress),
            latency: latency, refreshedAt: Date(), server: server, token: token
        )
    }
    private let client = ArchiveBoxClient()
    private var didLoad = false
    private var validation: Task<Void, Never>?
    var serverError: String?
    var serverReachable = false
    var tokenError: String?

    var adminURL: URL? { verifiedServer?.appending(path: "admin/") }
    var apiKeysURL: URL? { adminURL?.appending(path: "api/apitoken/") }
    var displayedBaseURL: URL? {
        guard let normalized = try? ServerAddress.normalize(serverText),
              var parts = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else { return nil }
        if let host = parts.host, let prefix = ["api.", "admin.", "web."].first(where: { host.hasPrefix($0) }) {
            parts.host = String(host.dropFirst(prefix.count))
        }
        return parts.url
    }

    func scheduleValidation(debounce: Bool = true) {
        // Editing the key must not cancel a server check already in progress.
        // That check will validate the current key after it verifies the server.
        if busy && verifiedServer == nil {
            NSLog("ArchiveBox connection validation %@: schedule deferred serverCheck=1 tokenPresent=%d",
                  validationDiagnosticID, tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
            return
        }
        let replacingValidation = validation != nil
        validation?.cancel()
        NSLog("ArchiveBox connection validation %@: scheduled serverVerified=%d tokenPresent=%d replacing=%d",
              validationDiagnosticID, verifiedServer == nil ? 0 : 1,
              tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1,
              replacingValidation ? 1 : 0)
        busy = false
        validation = Task {
            do { if debounce { try await Task.sleep(for: .milliseconds(600)) } }
            catch {
                NSLog("ArchiveBox connection validation %@: debounce cancelled", validationDiagnosticID)
                return
            }
            NSLog("ArchiveBox connection validation %@: debounce complete serverVerified=%d tokenPresent=%d",
                  validationDiagnosticID, verifiedServer == nil ? 0 : 1,
                  tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
            if verifiedServer == nil && !serverText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { await testServer() }
            guard !Task.isCancelled else {
                NSLog("ArchiveBox connection validation %@: cancelled after serverCheck", validationDiagnosticID)
                return
            }
            if verifiedServer != nil && !tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                NSLog("ArchiveBox connection validation %@: starting tokenCheck", validationDiagnosticID)
                await testToken()
            } else {
                NSLog("ArchiveBox connection validation %@: tokenCheck skipped serverVerified=%d tokenPresent=%d",
                      validationDiagnosticID, verifiedServer == nil ? 0 : 1,
                      tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
            }
        }
    }
    #if os(macOS)
    enum ConnectionMode: String { case remote, local }
    var connectionMode = ConnectionMode(rawValue: UserDefaults.standard.string(forKey: "connectionMode") ?? "remote") ?? .remote
    let localServer = LocalServer()

    private func savedConfiguration(for mode: ConnectionMode) throws -> ServerConfiguration? {
        let registry = try AppEnvironment.store.load()
        return registry.servers.first { configuration in
            let local = [ServerAddress.localAPI, ServerAddress.localServer].contains(configuration.server)
            return mode == .local ? local : !local
        }
    }

    func selectConnection(_ mode: ConnectionMode) {
        guard mode != connectionMode else { return }
        do {
            let config = try savedConfiguration(for: mode)
            serverChanged()
            connectionMode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: "connectionMode")
            serverText = config?.server.absoluteString ?? (mode == .local ? LocalServer.address : "")
            tokenText = config?.token ?? ""; persona = config?.persona ?? ""
            server_id = config?.id
            var registry = try AppEnvironment.store.load()
            registry.active_server_id = config?.id
            try AppEnvironment.store.save(registry)
            ArchiveSystemIndex.connectionChanged()
        } catch { errorMessage = error.localizedDescription }
        scheduleValidation()
    }

    func localServerReady(_ server: URL) async throws {
        serverText = server.absoluteString; verifiedServer = server
        serverReachable = true
        UserDefaults.standard.set(true, forKey: "setupGuideDismissed")
        serverError = nil
        serverMessage = "Connected to ArchiveBox Server on this Mac."
        if !tokenText.isEmpty {
            await testToken()
            if canSave { save() }
        }
    }
    #endif

    #if os(iOS)
    let localServer = LocalServer()
    @ObservationIgnored weak var browserAuthentication: BrowserAuthentication?
    var showLocalServer = false
    var usingLocalServer: Bool { LocalServer.installed && serverText == LocalServer.address }

    func startLocalServer(password: String) {
        // After a failed discovery the new key may still be awaiting its
        // first verification. Keep it only when retrying this same server.
        let currentKey = usingLocalServer ? tokenText : ""
        let saved = rememberedServers.first { $0.server.absoluteString == LocalServer.address }
        serverChanged()
        showLocalServer = true
        serverText = LocalServer.installed ? LocalServer.address : ""
        server_id = saved?.id
        tokenText = saved?.token ?? currentKey
        persona = saved?.persona ?? ""
        busy = true
        validation = Task {
            await testServer(localPassword: password)
            guard !Task.isCancelled, verifiedServer != nil, !tokenText.isEmpty else { return }
            await testToken()
            if !Task.isCancelled, canSave { save() }
        }
    }
    #endif

    var canSave: Bool {
        verifiedServer != nil && verifiedToken == tokenText && !tokenText.isEmpty && !busy && (persona.isEmpty || (personasLoaded && personas.contains { $0.name == persona }))
    }

    func load() {
        // Revisiting Settings must preserve the current draft and connection checks.
        guard !didLoad else { return }
        didLoad = true
        do {
            let registry = try AppEnvironment.store.load()
            rememberedServers = registry.servers
            let config = registry.active_server
            #if os(macOS)
            if let config {
                connectionMode = [ServerAddress.localAPI, ServerAddress.localServer].contains(config.server) ? .local : .remote
            }
            #endif
            if let config {
                dismissSetupGuide()
                server_id = config.id
                serverText = config.server.absoluteString
                tokenText = config.token
                persona = config.persona ?? ""
                savedMessage = "Your saved connection is ready for the share sheet."
            }
            #if os(macOS)
            if config == nil && connectionMode == .local { serverText = LocalServer.address }
            #endif
            if try AppEnvironment.store.load().active_server != nil { dismissSetupGuide() }
        } catch { errorMessage = error.localizedDescription }
        // The saved local address is complete. Only editing needs the
        // delay that coalesces keystrokes before starting a connection.
        #if os(iOS)
        scheduleValidation(debounce: !usingLocalServer)
        #else
        scheduleValidation()
        #endif
    }

    func serverChanged() {
        #if os(iOS)
        showLocalServer = false
        #endif
        switchingServer = false
        recoveryAttempted = false; rejectedSavedKey = nil; recoveryServer = nil
        allowsAutomaticRecoveryNavigation = true
        serverReachable = false
        sidebarSample = nil
        validation?.cancel(); busy = false; serverError = nil; tokenError = nil
        // A changed destination must not silently receive the previous server’s key.
        server_id = nil
        pendingConnection = nil
        tokenText = ""
        verifiedServer = nil; verifiedToken = nil; adminDestination = nil
        personas = []; persona = ""; personaError = nil; personasLoaded = false
        serverMessage = nil; tokenMessage = nil; savedMessage = nil; errorMessage = nil
    }
    func tokenChanged() {
        sidebarSample = nil
        let preserveServerCheck = busy && verifiedServer == nil
        if !preserveServerCheck {
            validation?.cancel()
            busy = false
        }
        NSLog("ArchiveBox connection validation %@: token edited preserveServerCheck=%d serverVerified=%d",
              validationDiagnosticID, preserveServerCheck ? 1 : 0, verifiedServer == nil ? 0 : 1)
        tokenError = nil
        personas = []; personaError = nil; personasLoaded = false
        verifiedToken = nil; tokenMessage = nil; savedMessage = nil; errorMessage = nil
    }

    private func discoverConnection() async throws -> URL {
        let known = pendingConnection ?? rememberedServers.first { $0.id == server_id }
        guard let known, known.addresses.count > 1 else { return try await client.discoverServer(serverText) }
        let destination = try await client.resolve(known)
        let address = try await client.discoverServer(destination.server.absoluteString)
        try Task.checkCancellation()
        guard address == destination.server else { throw ArchiveBoxError.message("The server returned a different address.") }
        pendingConnection = destination
        return address
    }

    func testServer(localPassword: String? = nil) async {
        NSLog("ArchiveBox connection validation %@: serverCheck started", validationDiagnosticID)
        serverReachable = false
        busy = true; errorMessage = nil; savedMessage = nil; serverError = nil
        verifiedServer = nil; verifiedToken = nil; tokenMessage = nil
        personasLoaded = false; personaError = nil
        defer { if !Task.isCancelled { busy = false } }
        do {
            let server: URL
            #if os(iOS)
            if localPassword != nil || usingLocalServer {
                showLocalServer = true
                localServer.onExit = { [weak self] message in
                    guard let self, self.usingLocalServer else { return }
                    self.serverReachable = false
                    self.verifiedServer = nil
                    self.verifiedToken = nil
                    self.serverError = message
                }
                let key = try await localServer.start(password: localPassword ?? "")
                server = try ServerAddress.normalize(LocalServer.address)
                // A switch during first boot cancels validation, not the VM.
                // Retain its newly issued key without taking over the active
                // connection or the user's share destinations.
                if Task.isCancelled, !key.isEmpty {
                    var registry = try AppEnvironment.store.load()
                    registry.upsert(ServerConfiguration(server: server, token: key))
                    try AppEnvironment.store.save(registry)
                    rememberedServers = registry.servers
                    return
                }
                try Task.checkCancellation()
                serverText = LocalServer.address
                if !key.isEmpty { tokenText = key }
            } else {
                server = try await discoverConnection()
            }
            #else
            server = try await discoverConnection()
            #endif
            try Task.checkCancellation()
            let changed = server.absoluteString != serverText
            serverText = server.absoluteString
            verifiedServer = server
            serverReachable = true
            NSLog("ArchiveBox connection validation %@: serverCheck succeeded tokenPresent=%d",
                  validationDiagnosticID, tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
            // Remember success without closing a guide reopened during this check.
            UserDefaults.standard.set(true, forKey: "setupGuideDismissed")
            serverMessage = changed ? "Connected. Using \(server.absoluteString)." : "Connected to ArchiveBox."
            try persistConnection()

        } catch {
            let details = error as NSError
            NSLog("ArchiveBox connection validation %@: serverCheck failed domain=%@ code=%ld cancelled=%d",
                  validationDiagnosticID, details.domain, details.code, Task.isCancelled ? 1 : 0)
            if !Task.isCancelled { serverError = error.localizedDescription }
        }
    }

    func testToken() async {
        guard let server = verifiedServer else {
            NSLog("ArchiveBox connection validation %@: tokenCheck skipped serverUnverified=1", validationDiagnosticID)
            return
        }
        NSLog("ArchiveBox connection validation %@: tokenCheck started", validationDiagnosticID)
        busy = true; errorMessage = nil; savedMessage = nil; verifiedToken = nil; tokenError = nil
        defer { if !Task.isCancelled { busy = false } }
        do {
            let token = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            tokenText = token
            // The user may have left the form open while the network changed.
            // Check again before sending a key, without retargeting the form.
            let saved = rememberedServers.first { $0.id == server_id }
            var collectionID: String?
            if let saved, saved.addresses.count > 1 {
                // Very old servers also lack the health marker itself. A missing
                // probe cannot authorize aliases or displace a verified pin.
                collectionID = try? await client.collectionID(at: server)
                guard saved.collectionID == nil || saved.collectionID == collectionID else {
                    throw ArchiveBoxError.message("The archive at this address has changed.")
                }
                try Task.checkCancellation()
                guard verifiedServer == server else { return }
            }
            try await client.testToken(server: server, token: token)
            try Task.checkCancellation()
            NSLog("ArchiveBox connection validation %@: tokenCheck accepted", validationDiagnosticID)
            // Publish a usable connection only after its key is durable. Otherwise
            // this session works but a cold launch restores the previous saved key.
            do { try persistConnection(acceptedToken: token, collectionID: collectionID) }
            catch {
                tokenError = "The server accepted this API key, but it could not be saved securely. Try again."
                errorMessage = error.localizedDescription
                return
            }
            rejectedSavedKey = nil; recoveryServer = nil
            // Key validation alone does not prove that embedded pages can sign in.
            // Check the session endpoint before publishing a usable connection.
            #if os(iOS)
            // Home needs this same session for live activity. Keep the verified
            // login in the shared ephemeral store before returning to Home.
            if let browserAuthentication {
                try await browserAuthentication.authenticate(server: server, token: token, force: true)
            } else {
                _ = try await client.browserSession(server: server, token: token)
            }
            #else
            _ = try await client.browserSession(server: server, token: token)
            #endif
            try Task.checkCancellation()
            verifiedToken = token
            tokenMessage = "API key verified."
            await fetchPersonas(server: server, token: token)
        } catch {
            let details = error as NSError
            NSLog("ArchiveBox connection validation %@: tokenCheck failed domain=%@ code=%ld cancelled=%d",
                  validationDiagnosticID, details.domain, details.code, Task.isCancelled ? 1 : 0)
            if !Task.isCancelled {
                tokenError = "\(error.localizedDescription) Choose Get Key, then copy a key from Admin → API Keys and paste it here."
                // Only a semantic rejection of this saved key starts one login
                // recovery. Transport/status/decoding errors never navigate.
                if error is APIKeyValidationError, !recoveryAttempted,
                   verifiedServer == server,
                   let saved = rememberedServers.first(where: { $0.id == server_id }),
                   saved.server == server, saved.token == tokenText {
                    recoveryAttempted = true
                    rejectedSavedKey = tokenText; recoveryServer = server
                    var login = URLComponents(url: server.appending(path: "admin/login/"), resolvingAgainstBaseURL: false)
                    login?.queryItems = [URLQueryItem(name: "next", value: "/admin/api/apitoken/")]
                    openAdmin(login?.url, forAutomaticRecovery: true)
                }
            }
        }
    }

    func refreshReachability() async {
        guard let server = verifiedServer else { return }
        do {
            // Initial discovery already verified ArchiveBox's API identity and capabilities.
            // Rebuilding and decoding the full OpenAPI schema on every five-second heartbeat
            // adds avoidable work to the server while it handles normal app requests.
            if let saved = rememberedServers.first(where: { $0.id == server_id }), saved.addresses.count > 1 {
                // A key being edited belongs to the address shown in this
                // form, even before the archive has provided a fingerprint.
                guard saved.collectionID != nil || tokenText.isEmpty || saved.hasAPIKey else { return }
                let destination = try await client.resolve(saved, preferCurrent: true)
                guard !Task.isCancelled, verifiedServer == server, !busy else { return }
                if destination.server != server {
                    // The normal server-change observer resets the cookie
                    // store before opening a session on the new origin.
                    serverText = destination.server.absoluteString
                    verifiedServer = destination.server
                    serverMessage = "Connected to ArchiveBox."
                    try persistConnection()
                }
            } else {
                try await client.healthCheck(server: server)
                try Task.checkCancellation()
                guard verifiedServer == server else { return }
            }
            serverReachable = true
            serverError = nil
        } catch {
            guard !Task.isCancelled, verifiedServer == server else { return }
            serverReachable = false
            serverError = error.localizedDescription
        }
    }

    private func fetchPersonas(server: URL, token: String) async {
        personaError = nil; personasLoaded = false; savedMessage = nil
        do {
            let fetched = try await client.personas(server: server, token: token)
            try Task.checkCancellation()
            guard verifiedServer == server, verifiedToken == token else { return }
            personas = fetched
            personasLoaded = true
        } catch {
            // A failed request says nothing about whether the saved persona exists.
            // Keep the last displayed list, but require a successful refresh before saving it.
            if !Task.isCancelled { personaError = error.localizedDescription }
        }
    }

    func refreshPersonas() async {
        guard let server = verifiedServer, let token = verifiedToken else { return }
        busy = true
        defer { if !Task.isCancelled { busy = false } }
        await fetchPersonas(server: server, token: token)
    }

    func save() {
        guard canSave else { return }
        do {
            try persistConnection()
            savedMessage = "Ready to share. Open a link in any app, tap Share, then choose ArchiveBox."
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    private func persistConnection(acceptedToken: String? = nil, collectionID: String? = nil) throws {
        guard let server = verifiedServer else { return }
        var registry = try AppEnvironment.store.load()
        let selects_destination = server_id == nil
        let existing = pendingConnection ?? registry.servers.first { $0.id == server_id }
            ?? registry.servers.first { $0.server == server && $0.addresses.count == 1 }
        let configuration = ServerConfiguration(id: existing?.id ?? UUID().uuidString.lowercased(),
            name: existing?.name ?? "", server: server, token: acceptedToken ?? verifiedToken ?? existing?.token ?? "", persona: persona.isEmpty ? nil : persona,
            addresses: existing?.addresses ?? [], collectionID: collectionID ?? existing?.collectionID)
        registry.upsert(configuration)
        registry.servers.removeAll { $0.id == configuration.id }
        registry.servers.insert(configuration, at: 0)
        // Starting the phone's server switches the collection being browsed.
        // Keep the user's share destinations. upsert selects the first server
        // automatically when this is a brand new installation.
        #if os(iOS)
        if usingLocalServer {
            registry.active_server_id = configuration.id
        } else if selects_destination {
            registry.selectDefaultServer(configuration.id)
        }
        #else
        if selects_destination { registry.selectDefaultServer(configuration.id) }
        #endif
        try AppEnvironment.store.save(registry)
        rememberedServers = registry.servers
        server_id = configuration.id
        pendingConnection = nil
        ArchiveSystemIndex.connectionChanged()
    }

}

struct SettingsView: View {
    @Bindable var model: SettingsModel
    @State private var networkGuide = false
    @State private var scanning = false
    @State private var discovery = false
    @State private var nearby = ServerDiscovery()
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmingReset = false
    #if os(macOS)
    @State private var showAdvanced = false
    #endif
    @FocusState private var focusedField: Field?
    private enum Field { case server, token }

    var body: some View {
        Form {
                #if os(macOS)
                Section {
                    Picker("Archive location", selection: Binding(get: { model.connectionMode }, set: { model.selectConnection($0) })) {
                        Text("This Mac").tag(SettingsModel.ConnectionMode.local)
                        Text("Another device").tag(SettingsModel.ConnectionMode.remote)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.localServer.busy)
                }
                if !showRemoteFields {
                    LocalServerSection(model: model)
                    Section {
                        Button("Setup Guide", systemImage: "book") { model.showsSetupGuide = true }
                            .accessibilityIdentifier("setup.reopen")
                        Button("Advanced", systemImage: showAdvanced ? "chevron.down" : "chevron.right") {
                            showAdvanced.toggle()
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(showAdvanced ? "Expanded" : "Collapsed")
                        if showAdvanced {
                            serverDetails
                            if let error = model.serverError { Text(error).foregroundStyle(.secondary) }
                            if model.verifiedServer != nil { apiKeyFields }
                            resetButton
                        }
                    }
                }
                #endif

                if showServerOptions && (!model.busy || model.displayedBaseURL != nil) {
                    Section { serverDetails }
                }
                #if os(iOS)
                if #available(iOS 27, *) { LocalServerSection(model: model) }
                #endif

                Section {
                    Button("Scan QR code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("network.scan")
                    if showRemoteFields || !model.rememberedServers.isEmpty { nearbyServers }
                }
                if showRemoteFields {
                    Section {
                        TextField("Server URL", text: Binding(get: { model.serverText }, set: {
                            model.serverChanged(); model.serverText = $0; model.scheduleValidation()
                        }), prompt: Text("https://archivebox.example.com"), axis: .vertical)
                        #if os(iOS)
                        .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                        #endif
                        .lineLimit(1...3)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled().focused($focusedField, equals: .server)
                        .accessibilityIdentifier("serverURL")
                        HStack(alignment: .firstTextBaseline) {
                            if let message = model.serverMessage { status(message).font(.subheadline) }
                            else if model.busy {
                                VStack(alignment: .leading) {
                                    Text("Checking server…")
                                    StartupProgressView()
                                }
                            }
                            Spacer(minLength: 12)
                            Button("Admin") { model.openAdmin(model.adminURL) }
                                .buttonStyle(.borderless)
                                .disabled(model.adminURL == nil).accessibilityIdentifier("openAdmin")
                        }
                        if let error = model.serverError { Text(error).foregroundStyle(.red) }
                    } header: { Text("Server") } footer: {
                        Text("Copy the address from Network access on the device that stores your archive. ArchiveBox checks it automatically.")
                    }
                }
                if showAPIKey {
                    Section {
                        apiKeyFields
                    } header: { Text("API key") } footer: {
                        Text("Choose Get Key and sign in so this device can save pages to your archive.")
                    }
                }

                if let message = model.errorMessage {
                    Section { Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red).accessibilityIdentifier("settingsError") }
                }
                if showServerOptions, let message = model.savedMessage {
                    Section { status(message).accessibilityIdentifier("savedConnection") }
                }

                if showServerOptions {
                    Section {
                        Button("Setup guide & server options", systemImage: "book") { model.showsSetupGuide = true }
                            .accessibilityIdentifier("setup.reopen")
                        Button("Find ArchiveBox servers", systemImage: "network") { discovery = true }
                            .accessibilityIdentifier("network.discover")
                        Button("Tailscale & network guide", systemImage: "network.badge.shield.half.filled") { networkGuide = true }
                            .accessibilityIdentifier("network.guide")
                    }
                    Section {
                        resetButton
                    } footer: {
                        Text("Remove saved connections from this device and start again. Archived pages and server accounts are kept.")
                    }
                }

            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.immediately)
            .onSubmit { focusedField = nil }
            .navigationTitle("Settings")
            .sheet(isPresented: $scanning) {
                ConnectionScanner { model.useConnectionLink($0) }
            }
            .sheet(isPresented: $networkGuide) { TailscaleGuide(role: .client, connect: model.useDiscoveredServer) }
            .sheet(isPresented: $discovery) { ServerDiscoveryView(select: model.useDiscoveredServer) }
            .confirmationDialog("Reset this app’s setup?", isPresented: $confirmingReset) {
                Button("Reset setup", role: .destructive) { model.resetSetup() }
            } message: {
                Text("Saved server addresses and API keys will be removed from this device, including its sharing extensions. Your archive files and server accounts will stay intact.")
            }
            .toolbar {
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                        .accessibilityIdentifier("connection.keyboardDone")
                }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { focusedField = nil; model.save() }
                        #if os(macOS)
                        .buttonStyle(.borderless)
                        .tint(.white)
                        #else
                        .buttonStyle(.glassProminent)
                        #endif
                        .disabled(!model.canSave)
                        .accessibilityIdentifier("saveConnection")
                }
                #if os(macOS)
                .sharedBackgroundVisibility(.hidden)
                #endif
                ToolbarItem(placement: .status) {
                    if model.busy && showAPIKey {
                        VStack(alignment: .leading) {
                            Text("Testing connection…")
                            StartupProgressView()
                        }
                    }
                }
            }
            .task { model.load(); startDiscovery() }
            .onDisappear { nearby.stop() }
            .onChange(of: showRemoteFields) { startDiscovery() }
            .onChange(of: discovery) { startDiscovery() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { startDiscovery() }
                else if phase == .background { nearby.stop() }
            }
        #if os(macOS)
        .onChange(of: showRemoteFields) { showAdvanced = false }
        .onChange(of: model.tokenError, initial: true) { _, error in
            if !showRemoteFields && error != nil { showAdvanced = true }
        }
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    // On Mac the local helper handles discovery and sign-in. Keep manual
    // connection tools in Advanced without changing the iOS setup flow.
    private var showServerOptions: Bool {
        #if os(macOS)
        showRemoteFields
        #else
        true
        #endif
    }

    private var serverDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label {
                    Text(model.serverReachable ? "Connected" : "Not connected")
                } icon: {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(model.serverReachable ? .green : .red)
                }
                .font(.caption.weight(.semibold))
                .accessibilityLabel(model.serverReachable ? "Server connected" : "Server not connected")
                Spacer(minLength: 8)
                if let url = model.displayedBaseURL {
                    Button("Copy URL", systemImage: "doc.on.doc") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        #else
                        UIPasteboard.general.string = url.absoluteString
                        #endif
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    Button("Open server", systemImage: "arrow.up.right.square") { model.openAdmin(url) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            // Give addresses the full row: action buttons must not squeeze
            // a hostname into fragments on phones or at larger text sizes.
            if let url = model.displayedBaseURL {
                Text(url.absoluteString)
                    .font(.subheadline.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("configuredBaseURL")
            } else {
                Text("No server configured").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var apiKeyFields: some View {
        SecureField("API key", text: Binding(get: { model.tokenText }, set: {
            // SecureField can commit the same key again on blur. Invalidating it
            // here would discard the live browser session as Home opens.
            guard $0 != model.tokenText else { return }
            model.tokenChanged(); model.tokenText = $0; model.scheduleValidation()
        }), prompt: Text("Paste your API key"))
        #if os(iOS)
        .textInputAutocapitalization(.never)
        #endif
        .textFieldStyle(.plain)
        .autocorrectionDisabled().focused($focusedField, equals: .token)
        .accessibilityIdentifier("apiKey")
        HStack(alignment: .firstTextBaseline) {
            if let message = model.tokenMessage { status(message).font(.subheadline) }
            Spacer(minLength: 12)
            Button("Get Key") { model.openAdmin(model.apiKeysURL) }
                .buttonStyle(.borderless)
                .disabled(model.apiKeysURL == nil).accessibilityIdentifier("getAPIKey")
        }
        if let error = model.tokenError {
            Text(error).foregroundStyle(.red)
            Button("Retry verification and save") { model.scheduleValidation() }
                .disabled(model.busy || model.verifiedServer == nil || model.tokenText.isEmpty)
                .accessibilityIdentifier("retryAPIKey")
        }
    }

    private var resetButton: some View {
        Button("Reset app setup…", role: .destructive) { confirmingReset = true }
            .accessibilityIdentifier("setup.reset")
    }

    private var showAPIKey: Bool {
        #if os(iOS)
        showRemoteFields || (model.usingLocalServer && model.verifiedServer != nil)
        #else
        showRemoteFields
        #endif
    }

    private var showRemoteFields: Bool {
        #if os(macOS)
        model.connectionMode == .remote
        #else
        !model.showLocalServer
        #endif
    }

    private func startDiscovery() {
        if showRemoteFields && !discovery { nearby.start() }
        else { nearby.stop() }
    }

    private var nearbyServers: some View {
        let rememberedURLs = Set(model.rememberedServers.flatMap { $0.addresses.map(\.absoluteString) })
        let discovered = nearby.results.filter { !rememberedURLs.contains($0.url.absoluteString) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Available servers", systemImage: "network")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("discovery.inline.heading")
                Spacer()
                if showRemoteFields {
                    if nearby.running { ProgressView().controlSize(.small) }
                    Button("Search again", systemImage: "arrow.clockwise") { nearby.start() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .accessibilityIdentifier("discovery.inline.refresh")
                }
            }
            ForEach(model.rememberedServers) { saved in
                HStack(spacing: 10) {
                    Button {
                        focusedField = nil
                        model.useRememberedServer(saved)
                    } label: {
                        HStack {
                            Label {
                                Text(saved.isLocalhost ? "Localhost · \(saved.server.absoluteString)" : saved.shortestAddress.absoluteString)
                                    .font(.subheadline.monospaced()).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } icon: { Image(systemName: "clock.arrow.circlepath") }
                            if saved.hasAPIKey {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title3).foregroundStyle(.green)
                                    .accessibilityLabel("Saved API key; ready to switch")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("history.server.\(saved.id)")
                    Button("Forget server", systemImage: "minus.circle", role: .destructive) {
                        model.forgetServer(saved)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Forget this server and its saved API key")
                    .accessibilityIdentifier("history.forget.\(saved.id)")
                }
            }
            if nearby.results.isEmpty && model.rememberedServers.isEmpty {
                Text(nearby.running ? "Looking for ArchiveBox servers…" : "No servers found yet. Check that your server is running and Local Network access is allowed.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if showRemoteFields && !discovered.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(discovered) { found in
                            Button {
                                focusedField = nil
                                if (try? ServerAddress.normalize(model.serverText)) != found.url {
                                    model.useDiscoveredServer(found.url)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "externaldrive.connected.to.line.below")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(found.source).font(.subheadline).lineLimit(1)
                                            .help(found.source)
                                        Text(found.url.absoluteString).font(.caption.monospaced())
                                            .foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: (try? ServerAddress.normalize(model.serverText)) == found.url ? "checkmark.circle.fill" : "chevron.right")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("discovery.inline.result")
                        }
                    }
                }
                .frame(height: min(CGFloat(discovered.count) * 62, 186))
            }
            Text(showRemoteFields ? "Choose the device that stores your archive, or enter its address below." : "Choose an archive to open it on this device.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func status(_ message: String) -> some View {
        Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    }
}
