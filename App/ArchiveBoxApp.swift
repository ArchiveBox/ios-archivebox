import SwiftUI
import UserNotifications
import ArchiveBoxCore

@main
struct ArchiveBoxApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(ArchiveBoxServices.self) private var services
    #endif
    @State private var settings = SettingsModel()
    @State private var settingsNavigationID = UUID()
    @State private var addNavigationID = UUID()

    var body: some Scene {
        #if os(macOS)
        // A Window scene has one identity; openWindow focuses it instead of creating another.
        Window("ArchiveBox", id: "main") {
            MainView(settings: settings, settingsNavigationID: settingsNavigationID, addNavigationID: addNavigationID)
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 800, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .newItem) {
                OpenAddURLs(navigationID: $addNavigationID)
            }
            CommandGroup(after: .textEditing) {
                FindInPage()
                OpenArchiveSearch()
            }
            CommandGroup(after: .toolbar) {
                RefreshVisibleWebPage()
            }
            CommandGroup(replacing: .appInfo) {
                Button("About ArchiveBox") { AppInformation.showAbout() }
            }
            CommandGroup(replacing: .help) {
                ForEach(AppInformation.links, id: \.url) { link in
                    Link(link.title, destination: link.url)
                }
            }
            CommandGroup(replacing: .appSettings) {
                OpenConnectionSettings(navigationID: $settingsNavigationID)
            }
        }
        #else
        WindowGroup {
            MainView(settings: settings)
        }
        #endif
    }
}

#if os(macOS)
private struct RefreshVisibleWebPage: View {
    @FocusedValue(\.visibleWebPage) private var page

    var body: some View {
        Button("Reload Page") { page?.refresh() }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(page == nil)
    }
}

private struct FindInPage: View {
    @FocusedValue(\.visibleWebPage) private var page

    private func find(_ action: NSTextFinder.Action) {
        // SwiftUI can build the menu before it mounts the current WebView.
        (page?.page.enclosingScrollView as? BrowserScrollView)?.finder.performAction(action)
    }

    var body: some View {
        Group {
            Button("Find…") { find(.showFindInterface) }
                .keyboardShortcut("f")
            Button("Find Next") { find(.nextMatch) }
                .keyboardShortcut("g")
            Button("Find Previous") { find(.previousMatch) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
        }
        .disabled(page == nil)
    }
}

private struct OpenArchiveSearch: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Search Archive…", systemImage: "magnifyingglass") {
            ArchiveNavigation.shared.open(.search(""))
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }.keyboardShortcut("s", modifiers: .command)
    }
}

private struct OpenConnectionSettings: View {
    @Environment(\.openWindow) private var openWindow
    @Binding var navigationID: UUID

    var body: some View {
        Button("Settings…") {
            navigationID = UUID()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}
#endif

#if os(macOS)
@MainActor
final class ArchiveBoxServices: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    @objc func addURLToArchiveBox(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        var urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [:]) as? [URL]) ?? []
        if let text = pasteboard.string(forType: .string) { urls += SharedLinks.extract(from: text) }
        // Selected rich-text links may expose only a label as plain text.
        if let data = pasteboard.data(forType: .rtf),
           let text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) {
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let url = value as? URL { urls.append(url) }
                else if let value = value as? String { urls += SharedLinks.extract(from: value) }
            }
        }
        let links = SharedLinks.unique(urls.filter(SharedLinks.isWebURL))
        guard !links.isEmpty else {
            error.pointee = "Select an http:// or https:// URL, then choose Add URL to ArchiveBox."
            return
        }
        // Return to the host immediately; neither networking nor feedback should
        // activate ArchiveBox or interrupt the app where the URL was selected.
        Task {
            let center = UNUserNotificationCenter.current()
            let allowed = (try? await center.requestAuthorization(options: [.alert])) ?? false
            let content = UNMutableNotificationContent()
            do {
                guard let configuration = try AppEnvironment.store.load().default_servers.first else {
                    throw ArchiveBoxError.message("Open ArchiveBox Settings and configure a server and API key first.")
                }
                _ = try await ArchiveBoxClient().submit(urls: links, configuration: configuration)
                content.title = "Added to ArchiveBox"
                content.body = links.count == 1 ? links[0].absoluteString : "Submitted \(links.count) URLs."
            } catch {
                content.title = "Couldn’t confirm submission"
                content.body = error.localizedDescription + " Check your server before retrying."
            }
            // Respect disabled notifications; never fall back to a modal dialog.
            if allowed {
                do {
                    try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                } catch {
                    NSLog("ArchiveBox Service notification failed: %@", error.localizedDescription)
                }
            }
        }
    }
}
#endif

#if os(macOS)
private struct OpenAddURLs: View {
    @Environment(\.openWindow) private var openWindow
    @Binding var navigationID: UUID
    var body: some View {
        Button("Add New URLs…", systemImage: "plus") {
            navigationID = UUID()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}
#endif
