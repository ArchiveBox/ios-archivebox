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
        if current.personas.isEmpty { await current.loadPersonas() }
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
    var personas: [String] = []
    var personaError: String?
    var optionsError: String?
    var isUpdating = false
    var agentPrompt = ""
    var agentError: String?
    var agentSession: URL?
    var isSendingTask = false
    var busy: Bool { isRemoving || isUpdating || isSendingTask || isSavingTags || state == .sending }
    var tags: [String] = []
    var tagDraft = ""
    var tagError: String?
    var isSavingTags = false
    var recentTags: [String] = []
    var isRemoving = false
    var removalError: String?
    private var savedTags: [String] = []
    private var receipt: SubmissionReceipt?
    private var submittedAt = ContinuousClock.now
    private var previousReceipts: [SubmissionReceipt] = []
    @ObservationIgnored private var tagOperation: Task<Void, Never>?

    func loadPersonas() async {
        guard let configuration else { return }
        do {
            let client = ArchiveBoxClient()
            let destination = try await client.resolve(configuration)
            let available = try await client.personas(server: destination.server, token: destination.token)
            personas = ["Default"] + available.map(\.name).filter { $0 != "Default" }
            personaError = nil
        } catch {
            personaError = error.localizedDescription
        }
    }

    func submit() async {
        guard let configuration, state == .ready else { return }
        state = .sending
        do {
            receipt = try await ArchiveBoxClient().submit(urls: urls, configuration: configuration, depth: depth)
            submittedAt = .now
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

    func update(depth: Int, persona: String) async {
        guard let configuration, let receipt, !busy, depth != self.depth || persona != self.persona else { return }
        isUpdating = true
        defer { isUpdating = false }
        optionsError = nil
        let selected = ServerConfiguration(id: configuration.id, name: configuration.name, server: configuration.server,
                                           token: configuration.token, persona: persona == "Default" ? nil : persona,
                                           addresses: configuration.addresses, collectionID: configuration.collectionID)
        do {
            // A queued crawl cannot change persona or depth. Force a new capture
            // so ONLY_NEW cannot silently reuse the original settings. Keep the
            // previous receipt until the replacement has been accepted.
            let client = ArchiveBoxClient()
            let next = try await client.submit(urls: urls, configuration: selected, depth: depth, tags: tags, onlyNew: false)
            let fresh = submittedAt.duration(to: .now) < .seconds(120)
            self.configuration = selected
            self.receipt = next
            self.depth = depth
            submittedAt = .now
            savedTags = tags
            tagError = nil
            agentError = nil
            guard next.crawl_id != receipt.crawl_id else { return }
            // Only retire a fresh crawl created by this sheet. Never delete a
            // reused snapshot's owner or the context of an existing AI task.
            previousReceipts.append(receipt)
            if fresh && agentSession == nil {
                try await client.removeSubmission(receipt, configuration: configuration)
                previousReceipts.removeLast()
            }
            agentSession = nil
        } catch {
            optionsError = self.receipt?.crawl_id == receipt.crawl_id
                ? "Couldn’t confirm the new settings. \(error.localizedDescription)"
                : "Previous crawl removal wasn’t confirmed. \(error.localizedDescription)"
        }
    }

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

    func removeSubmission() async {
        isRemoving = true
        removalError = nil
        // A cancelled HTTP request can still create a crawl. Wait for its receipt
        // and then explicitly remove that crawl instead of pretending it was undone.
        guard let receipt, let configuration else { return }
        await tagOperation?.value
        do {
            let client = ArchiveBoxClient()
            while let previous = previousReceipts.last {
                try await client.removeSubmission(previous, configuration: configuration)
                previousReceipts.removeLast()
            }
            try await client.removeSubmission(receipt, configuration: configuration)
            state = .removed
        } catch {
            removalError = error.localizedDescription
        }
        isRemoving = false
    }
}
