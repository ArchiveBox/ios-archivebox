import ArchiveBoxCore
import Foundation
import SafariServices

// Safari constructs the handler on its extension queue. Marking this class
// @MainActor traps in the Objective-C initializer before beginRequest runs.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        // Foundation doesn't mark NSExtensionContext Sendable. Hand this one
        // request to a single task, which alone reads it and completes it.
        nonisolated(unsafe) let request = context
        Task { await Self.respond(to: request) }
    }

    private static func respond(to context: NSExtensionContext) async {
        let response = NSExtensionItem()
        do {
            guard let item = context.inputItems.first as? NSExtensionItem,
                  let message = item.userInfo?[SFExtensionMessageKey] as? [String: Any],
                  message["action"] as? String == "get_server_registry",
                  message["schema_version"] as? Int == 1 else {
                throw ArchiveBoxError.message("Unsupported native message.")
            }
            var registry = try AppEnvironment.store.load()
            let client = ArchiveBoxClient()
            // Safari uses the native registry but issues its own requests.
            // Never hand it a credential for an unverified or stale origin.
            for saved in registry.servers where saved.addresses.count > 1 {
                if let destination = try? await client.resolve(saved) { registry.upsert(destination) }
                else { registry.remove(saved.id) }
            }
            // Only this bundled extension can call its native handler.
            let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registry))
            response.userInfo = [SFExtensionMessageKey: ["server_registry": value]]
        } catch {
            response.userInfo = [SFExtensionMessageKey: ["error": error.localizedDescription]]
        }
        context.completeRequest(returningItems: [response])
    }
}
