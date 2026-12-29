import ArchiveBoxCore
import Foundation
import Observation
import UserNotifications
import UniformTypeIdentifiers

@MainActor @Observable
final class ShareModel {
    var servers: [ServerConfiguration] = []
    var current = ShareSubmission()
    private var submissions: [String: ShareSubmission] = [:]

    func load(items: [NSExtensionItem]) async {
        do {
            // Remove old extension-private suggestions; new ones are shared so
            // Connection Settings can erase them when a server is forgotten.
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("share.recentTags.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
            var links: [URL] = []
            for item in items {
                for provider in item.attachments ?? [] {
                    if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                        links += try await Self.loadLinks(provider, type: UTType.url.identifier)
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                        links += try await Self.loadLinks(provider, type: UTType.plainText.identifier)
                    }
                }
                if let text = item.attributedContentText?.string { links += SharedLinks.extract(from: text) }
            }
            try Task.checkCancellation()
            current.urls = SharedLinks.unique(links.filter(SharedLinks.isWebURL))
            guard !current.urls.isEmpty else { throw ArchiveBoxError.message("This item doesn’t contain a web link. Share a URL from your browser or another app.") }
            try await selectServer(nil)
        } catch {
            if !Task.isCancelled { current.state = .failed(error.localizedDescription) }
        }
    }

    func selectServer(_ selection: ServerConfiguration?) async throws {
        guard !current.busy else { return }
        if case .sent = current.state, !(await current.finish()) { return }
        let registry = try AppEnvironment.store.load()
        servers = registry.servers.filter(\.hasAPIKey)
        let id = selection?.id ?? registry.default_server_ids.first
        guard let saved = servers.first(where: { $0.id == id }), selection == nil || selection?.server == saved.server else {
            throw ArchiveBoxError.message("Open the ArchiveBox app first to test and save your server and API key, then share this link again.")
        }
        // Each destination owns its receipt, drafts, persona and AI session. Switching
        // back must never repeat the POST or send another server's credentials.
        if let existing = submissions[saved.id] {
            guard existing.configuration?.server == saved.server, existing.configuration?.token == saved.token else {
                throw ArchiveBoxError.message("The saved connection changed. Share this link again.")
            }
            current = existing
        } else {
            let next = ShareSubmission()
            next.urls = current.urls
            next.depth = current.depth
            next.configuration = saved
            next.recentTags = try AppEnvironment.store.recentTags(serverID: saved.id)
            next.state = .ready
            submissions[saved.id] = next
            current = next
            await next.submit()
        }
        guard case .sent = current.state, !current.isRemoving else { return }
        if selection != nil {
            // Re-read after the network request so edits in the app are preserved.
            var latest = try AppEnvironment.store.load()
            guard latest.servers.contains(saved) else {
                throw ArchiveBoxError.message("The saved connection changed. Choose a server again.")
            }
            latest.selectDefaultServer(saved.id)
            try AppEnvironment.store.save(latest)
        }
    }

    /// Convert provider values inside the callback, so non-Sendable NSItemProvider payloads
    /// never cross the concurrency boundary. Host apps use both URL and string representations.
    private static func loadLinks(_ provider: NSItemProvider, type: String) async throws -> [URL] {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let error { continuation.resume(throwing: error); return }
                if let url = item as? URL { continuation.resume(returning: [url]); return }
                if let text = item as? String { continuation.resume(returning: SharedLinks.extract(from: text)); return }
                if let data = item as? Data, let text = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: SharedLinks.extract(from: text)); return
                }
                continuation.resume(returning: [])
            }
        }
    }
}

@MainActor @Observable
final class ShareSubmission {
    enum State: Equatable { case loading, ready, sending, sent(Int), removed, failed(String) }
    var state: State = .loading
    var urls: [URL] = []
    var configuration: ServerConfiguration?
    var depth = 0
    var persona: String { configuration?.persona ?? "Default" }
    var personas: [ServerPersona] = []
    var choices: [String] { ["Default"] + personas.map(\.name).filter { $0 != "Default" } + (personas.contains { ServerPersona.anonymous($0.name) } ? [] : ["Anonymous"]) }
    private(set) var defaultAnonymous = "Anonymous"
    var personaError: String?
    var optionsError: String?
    var isUpdating = false
    var agentPrompt = ""
    var agentError: String?
    var agentSession: URL?
    var isSendingTask = false
    var changingCapture: Bool { isRemoving || isUpdating || isSendingTask || state == .sending }
    var busy: Bool { changingCapture || isSavingTags }
    var tags: [String] = []
    var tagDraft = ""
    var tagError: String?
    var isSavingTags = false
    var recentTags: [String] = []
    var isRemoving = false
    var removalError: String?
    private var savedTags: [String] = []
    private var receipt: SubmissionReceipt?
    @ObservationIgnored private var tagOperation: Task<Void, Never>?

    func loadPersonas() async {
        guard let configuration else { return }
        do {
            let client = ArchiveBoxClient()
            let destination = try await client.resolve(configuration)
            let site = urls.count == 1 ? ArchiveTags.siteDomain(for: urls[0]) ?? urls[0].host() : nil
            personas = try await client.personas(server: destination.server, token: destination.token, site: site)
            personaError = nil
        } catch {
            personaError = error.localizedDescription
        }
    }

    func submit() async {
        guard let configuration, state == .ready else { return }
        state = .sending
        do {
            await loadPersonas()
            let preferred = personas.first { $0.name == configuration.persona }
            defaultAnonymous = preferred.flatMap { ServerPersona.anonymous($0.name) ? $0.name : nil }
                ?? personas.first { ServerPersona.anonymous($0.name) }?.name ?? "Anonymous"
            let name = preferred.flatMap { ServerPersona.anonymous($0.name) || ($0.site_cookie_count ?? 0) > 0 ? $0.name : nil } ?? defaultAnonymous
            let initial = ServerConfiguration(id: configuration.id, name: configuration.name, server: configuration.server,
                                              token: configuration.token, persona: name, addresses: configuration.addresses,
                                              collectionID: configuration.collectionID)
            self.configuration = initial
            receipt = try await ArchiveBoxClient().submit(urls: urls, configuration: initial, depth: depth, available: personas)
            state = .sent(urls.count)
            if isRemoving { await removeSubmission(); return }
            saveTags()
            // Disabled: the share sheet already confirms that the server queued the URLs.
            /*
            // Notify only after server acceptance. A notification failure must not
            // turn a successful POST into a retryable submission error.
            let center = UNUserNotificationCenter.current()
            let permission = await center.notificationSettings().authorizationStatus
            if (permission == .authorized || permission == .provisional), case .sent = state, !isRemoving {
                let content = UNMutableNotificationContent()
                content.title = "Added to ArchiveBox"
                content.body = urls.count == 1 ? "Your server queued \(urls[0].absoluteString)" : "Your server queued \(urls.count) URLs for archiving."
                do {
                    try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                } catch {
                    NSLog("ArchiveBox share notification failed: %@", error.localizedDescription)
                }
            }
            */
        } catch {
            // Deliberately no automatic retry: a timed-out POST might already have been accepted.
            isRemoving = false
            state = .failed("\(error.localizedDescription)\n\nSubmission could not be confirmed. Check your server before sharing again.")
        }
    }

    func update(depth: Int, persona: String, reselect: Bool = false) async {
        guard let configuration, let receipt, !changingCapture, reselect || depth != self.depth || persona != self.persona else { return }
        isUpdating = true
        defer { isUpdating = false }
        optionsError = nil
        let selected = ServerConfiguration(id: configuration.id, name: configuration.name, server: configuration.server,
                                           token: configuration.token, persona: persona == "Default" ? nil : persona,
                                           addresses: configuration.addresses, collectionID: configuration.collectionID)
        do {
            // A failed tag edit must never keep a wrong-persona capture public.
            // Serialize with an in-flight PATCH so it cannot resume the old crawl.
            let anonymous = ServerPersona.anonymous(persona) && (reselect || persona != self.persona)
            if !anonymous { addTags() }
            await tagOperation?.value
            guard anonymous || tagError == nil else { return }
            if receipt.supports_crawl_edits != true {
                // 0.9.77 and rc113–rc115 return 200 but ignore depth/persona.
                // Delete first so a wrong-persona capture cannot survive a failed POST.
                // Remove after ArchiveBox >=1.0.0 has been released for more than one year.
                try await ArchiveBoxClient().removeSubmission(receipt, configuration: configuration)
                self.receipt = nil
                agentSession = nil
                agentError = nil
                self.configuration = selected
                self.depth = depth
                replacementPending = true
                await submitReplacement()
                return
            }
            let changed = reselect || persona != self.persona
            let replaced = try await ArchiveBoxClient().restartCrawl(receipt, configuration: selected, depth: depth, persona: changed ? persona : nil)
            if replaced { agentSession = nil }
            self.configuration = selected
            self.depth = depth
            agentError = nil
        } catch {
            optionsError = "Couldn’t confirm the new settings. \(error.localizedDescription)"
        }
    }

    func submitReplacement() async {
        guard replacementPending, let configuration, receipt == nil, state != .sending else { return }
        state = .sending
        let pending = tags
        do {
            receipt = try await ArchiveBoxClient().submit(urls: urls, configuration: configuration, depth: depth,
                                                         tags: pending, onlyNew: false, available: personas)
            replacementPending = false
            tagError = nil
            savedTags = pending
            state = .sent(urls.count)
            if isRemoving { await removeSubmission(); return }
            saveTags()
        } catch {
            isRemoving = false
            state = .failed("Previous crawl removed. Couldn’t confirm the new capture. \(error.localizedDescription)")
        }
    }

    private(set) var replacementPending = false

    func sendTask(for url: URL) async {
        guard let configuration, let receipt, !busy, agentSession == nil else { return }
        isSendingTask = true
        defer { isSendingTask = false }
        agentError = nil
        // The task endpoint assembles context from the server's saved tags.
        addTags()
        await tagOperation?.value
        guard tagError == nil else { return }
        do {
            agentSession = try await ArchiveBoxClient(discoveryTimeout: 120)
                .submitAgentTask(agentPrompt, url: url, for: receipt, configuration: configuration)
            agentPrompt = ""
        } catch {
            agentError = error.localizedDescription
        }
    }

    func addTags(suggestion: String? = nil) {
        let input = suggestion.map { Array(tagDraft.components(separatedBy: CharacterSet(charactersIn: ",\n")).dropLast()) + [$0] } ?? [tagDraft]
        tags = ArchiveTags.normalize(tags + input)
        tagDraft = ""
        saveTags()
    }

    func removeTag(_ tag: String) {
        tags.removeAll { $0 == tag }
        saveTags()
    }

    func saveTags() {
        guard let receipt, let configuration, tagOperation == nil, !isRemoving else { return }
        tagError = nil
        guard tags != savedTags else { return }
        isSavingTags = true
        // One writer coalesces edits and serializes PATCHes. Cancelling an older
        // request cannot undo its server-side write and could overwrite newer tags.
        tagOperation = Task {
            try? await Task.sleep(for: .milliseconds(350))
            while tags != savedTags && !isRemoving {
                let pending = tags
                do {
                    try await ArchiveBoxClient().updateTags(pending, for: receipt, configuration: configuration)
                    let added = pending.filter { tag in !savedTags.contains { $0.localizedCaseInsensitiveCompare(tag) == .orderedSame } }
                    recentTags = try AppEnvironment.store.recentTags(serverID: configuration.id, adding: added)
                    savedTags = pending
                } catch {
                    tagError = error.localizedDescription
                    break
                }
            }
            isSavingTags = false
            tagOperation = nil
        }
    }

    func finish() async -> Bool {
        guard case .sent = state, !busy else { return false }
        addTags()
        await tagOperation?.value
        return tagError == nil && tags == savedTags
    }

    var suggestedTags: [String] {
        let query = tagDraft.components(separatedBy: CharacterSet(charactersIn: ",\n")).last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let domain = urls.first.flatMap(ArchiveTags.domainTag).map { [$0] } ?? []
        return ArchiveTags.normalize(recentTags + domain + ["⭐️"]).filter { candidate in
            !tags.contains { $0.localizedCaseInsensitiveCompare(candidate) == .orderedSame }
                && (query.isEmpty || candidate.localizedCaseInsensitiveContains(query))
        }
    }

    func saveAgain() async {
        guard state == .removed, !busy else { return }
        receipt = nil
        savedTags = []
        tagError = nil
        agentSession = nil
        state = .ready
        await submit()
    }

    func removeSubmission() async {
        isRemoving = true
        removalError = nil
        // A cancelled HTTP request can still create a crawl. Wait for its receipt
        // and then explicitly remove that crawl instead of pretending it was undone.
        guard let receipt, let configuration else { return }
        await tagOperation?.value
        do {
            let client = ArchiveBoxClient()
            try await client.removeSubmission(receipt, configuration: configuration)
            state = .removed
        } catch {
            removalError = error.localizedDescription
        }
        isRemoving = false
    }
}
