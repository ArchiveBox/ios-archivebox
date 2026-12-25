import AppKit
import ArchiveBoxCore
import WebKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, NSMenuDelegate {
    enum Screen: String, CaseIterable { case users = "Clients", activity = "Activity", archive = "Admin", shell = "Shell", settings = "Settings" }
    let runtime = Runtime()
    let browserAuthentication = BrowserAuthentication()
    let browserNavigation = BrowserNavigation()
    var window: NSWindow!
    let browser = BrowserScrollView()
    var web: WKWebView!
    var activity: WKWebView!
    var settingsView: NSHostingView<SettingsView>!
    var shellView: NSHostingView<ShellView>!
    var usersView: NSHostingView<UsersView>!
    var settings: SettingsModel!
    var tabs: NSSegmentedControl!
    var startup: Task<Void, Never>?
    var menuBarItem: NSStatusItem!
    var displayedAdmin: URL?
    var searchNavigation: WKNavigation?
    var allowSetupShell = false
    var selectedScreen = Screen.settings
    var screens: [Screen] = [.settings]
    // Activity still requires an authenticated screen, but opens from
    // the live metrics. Keep its permissions separate from segment indexes.
    var tabScreens: [Screen] { screens.filter { $0 != .activity } }
    var menuStatus = NSMenuItem()
    var menuMetrics = NSMenuItem()
    var pauseItem = NSMenuItem()
    var menuRefresh: Task<Void, Never>?
    var lastMenuRefresh = Date.distantPast
    var crawlActivity: CrawlActivity?
    var menuError: String?
    var changingArchiving = false
    private var terminationSignal: DispatchSourceSignal?
    var renewingBrowserSession = false
    var lastRenewedLogin: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        settings = SettingsModel(runtime: runtime)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Leave the dispatch callback before AppKit enters its nested shutdown
        // runloop, so our asynchronous terminateLater cleanup can use the main queue.
        source.setEventHandler {
            MainActor.assumeIsolated {
                NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            }
        }
        source.resume(); terminationSignal = source
        menuBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menuBarItem.button?.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: "ArchiveBox Server")
        configureServerMenu()
        configureNativeMenus()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 850),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "ArchiveBox Server"
        window.titleVisibility = .hidden
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 820, height: 760)
        window.toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "Navigation")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [.init("tabs")]
        window.toolbar = toolbar
        window.center()
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.websiteDataStore = browserAuthentication.dataStore
        web = WKWebView(frame: window.contentView!.bounds, configuration: webConfiguration)
        web.setAccessibilityLabel("ArchiveBox administration")
        web.navigationDelegate = self
        web.uiDelegate = self
        web.autoresizingMask = [.width, .height]
        let activityConfiguration = WKWebViewConfiguration()
        activityConfiguration.websiteDataStore = web.configuration.websiteDataStore
        activityConfiguration.applicationNameForUserAgent = "ArchiveBoxNative/macOS"
        activity = WKWebView(frame: web.frame, configuration: activityConfiguration)
        activity.autoresizingMask = [.width, .height]
        activity.setAccessibilityLabel("Archiving activity")
        activity.navigationDelegate = self
        activity.uiDelegate = self
        settingsView = NSHostingView(rootView: SettingsView(model: settings))
        shellView = NSHostingView(rootView: ShellView(model: settings))
        usersView = NSHostingView(rootView: UsersView(model: settings))
        settings.openAdmin = { [weak self] url in self?.openArchive(url) }
        settings.showCollectionShell = { [weak self] in
            guard let self else { return }
            allowSetupShell = true
            // A different collection can reuse the same admin hostname and user IDs.
            // Clear the old collection's browser session before opening the new one.
            web.load(URLRequest(url: URL(string: "about:blank")!))
            activity.load(URLRequest(url: URL(string: "about:blank")!))
            await web.configuration.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            displayedAdmin = nil
            screens = [.shell, .settings]
            tabs.segmentCount = tabScreens.count
            for (index, screen) in tabScreens.enumerated() { tabs.setLabel(screen.rawValue, forSegment: index); tabs.setWidth(0, forSegment: index) }
            tabs.sizeToFit()
            showShell()
        }
        settings.didUpdateDetails = { [weak self] details in
            guard let self else { return }
            browserNavigation.baseURL = details.base
            browserNavigation.authenticatedOrigin = details.admin
            do {
                if details.hasAdmin {
                    guard let token = try await Task.detached(operation: { [runtime] in try runtime.browserAPIKey() }).value else {
                        throw ArchiveBoxError.message("No browser sign-in key is available for this collection.")
                    }
                    try await browserAuthentication.authenticate(server: details.api, token: token)
                }
                if settings.restarting || displayedAdmin != details.admin || web.url?.path.contains("/login") == true {
                    web.load(URLRequest(url: details.admin))
                    if activity.url != nil { activity.load(URLRequest(url: details.admin.appending(path: "activity/"))) }
                }
                displayedAdmin = details.admin
            } catch {
                throw ArchiveBoxError.message("Could not sign in to the server: \(error.localizedDescription)")
            }
            screens = details.hasAdmin ? Screen.allCases : allowSetupShell ? [.shell, .settings] : [.settings]
            tabs.segmentCount = tabScreens.count
            for (index, screen) in tabScreens.enumerated() {
                tabs.setLabel(screen.rawValue, forSegment: index)
                tabs.setWidth(0, forSegment: index)
            }
            updateTabBadges(details)
            if !screens.contains(selectedScreen) { selectedScreen = .settings }
            tabs.selectedSegment = tabScreens.firstIndex(of: selectedScreen) ?? -1
            if !details.hasAdmin { selectTab(selectedScreen) }
            if details.hasAdmin, web.url == nil { web.load(URLRequest(url: details.admin)) }
            NSApp.mainMenu?.item(withTitle: "View")?.submenu?.items.filter { ["Admin", "Shell", "Clients"].contains($0.title) }.forEach { $0.isHidden = !details.hasAdmin }
        }
        window.contentView = settingsView
        selectTab(.settings)
        // Background launches must not steal focus from someone using the Mac.
        // Keep the real window rendered for window-only screenshots.
        if CommandLine.arguments.contains("--background") {
            window.orderBack(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        settings.retryStartup = { [weak self] in self?.startArchiveBox() }
        startArchiveBox()
    }

    private func startArchiveBox() {
        startup = Task {
            do {
                try await Task.detached { [runtime] in
                    try await runtime.start { text in
                        Task { @MainActor in self.settings.detail = text }
                    }
                }.value
                try await settings.finishStartup()
            } catch {
                NSLog("ArchiveBox startup failed: %@", String(reflecting: error))
                settings.didStart(error: error.localizedDescription)
            }
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("brand"), .flexibleSpace, .init("tabs"), .init("status"), .init("baseURL"), .init("metrics")] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("brand"), .flexibleSpace, .init("tabs"), .flexibleSpace, .init("status"), .init("baseURL"), .init("metrics")] }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id.rawValue {
        case "brand":
            item.view = NSHostingView(rootView: ServerToolbarBrand())
            item.label = "ArchiveBox Server"
        case "status":
            item.view = NSHostingView(rootView: ServerToolbarStatus(model: settings))
            item.label = "Server status"
        case "baseURL":
            item.view = NSHostingView(rootView: ServerToolbarURL(model: settings))
            item.label = "Copy server URL"
        case "metrics":
            item.view = NSHostingView(rootView: ServerToolbarMetrics(model: settings) { [weak self] in self?.showActivity() })
            item.label = "Active snapshots, CPU and RAM"
        default: break
        }
        if item.view != nil {
            // AppKit adds shared glass even around custom views; only the URL draws its own pill.
            item.isBordered = false
            return item
        }
        guard id.rawValue == "tabs" else { return nil }
        tabs = NSSegmentedControl(labels: ["Settings"], trackingMode: .selectOne, target: self, action: #selector(changeTab))
        tabs.setAccessibilityLabel("Server screens")
        tabs.segmentStyle = .automatic
        tabs.selectedSegment = 0
        tabs.setWidth(0, forSegment: 0)
        item.view = tabs
        item.label = "Screen"
        return item
    }

    func selectTab(_ screen: Screen) {
        selectedScreen = screens.contains(screen) ? screen : .settings
        settings.settingsVisible = selectedScreen == .settings
        tabs.selectedSegment = tabScreens.firstIndex(of: selectedScreen) ?? -1
        let size = window.contentView!.frame.size
        let view: NSView
        switch selectedScreen {
        case .archive, .activity:
            browser.display(selectedScreen == .archive ? web : activity)
            view = browser
        case .shell: view = shellView
        case .users: view = usersView
        case .settings: view = settingsView
        }
        // Refreshing server details can select the current tab repeatedly.
        // Keep its hosting view attached so AppKit preserves accessibility parents.
        if window.contentView !== view {
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView = view
        }
        // Toolbar metrics remain visible on every tab; closing the window stops polling.
        settings.monitor()
        if selectedScreen == .users { settings.refreshDetails() }
        if selectedScreen == .activity, let url = settings.serverDetails?.admin {
            activity.load(URLRequest(url: url.appending(path: "activity/")))
        }
    }
    @objc func changeTab() {
        guard tabScreens.indices.contains(tabs.selectedSegment) else { return }
        selectTab(tabScreens[tabs.selectedSegment])
    }
    @objc func showArchive() { selectTab(.archive); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func showActivity() {
        selectTab(.activity)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc func showShell() { selectTab(.shell); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func showUsers() { selectTab(.users); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func showSettings() { selectTab(.settings); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func openArchive(_ url: URL) { guard settings.hasAdmin else { return }; showArchive(); web.load(URLRequest(url: url)) }
    @objc func addURLs() {
        guard let admin = settings.serverDetails?.admin,
              let url = URL(string: "/add/", relativeTo: admin)?.absoluteURL else { return }
        openArchive(url)
    }

    @objc func searchArchive() {
        guard let admin = settings.serverDetails?.admin else { return }
        showArchive()
        if let url = web.url, browserNavigation.canFocusArchiveSearch(url) {
            Task { await web.focusArchiveSearch() }
        } else {
            searchNavigation = web.load(URLRequest(url: admin.appending(path: "core/snapshot/")))
        }
    }

    @objc func goBack() { if selectedScreen == .archive { web.goBack() } }
    @objc func reload() { (selectedScreen == .activity ? activity : web)?.reload() }
    @objc func openData() { NSWorkspace.shared.open(runtime.collectionDirectory) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func windowWillClose(_ notification: Notification) { settings.pauseMonitoring() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(); return true
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url,
           browserNavigation.openExternallyIfNeeded(url, isLink: action.navigationType == .linkActivated,
                                                   targetIsMainFrame: action.targetFrame?.isMainFrame) {
            decisionHandler(.cancel); return
        }
        if action.shouldPerformDownload { decisionHandler(.download); return }
        if webView === activity, action.navigationType == .linkActivated, let url = action.request.url {
            openArchive(url); decisionHandler(.cancel)
        } else { decisionHandler(.allow) }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        browserNavigation.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        BrowserDownloads.shared.track(download)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        BrowserDownloads.shared.track(download)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // External windows were already handed to the default browser by the
        // navigation policy. Internal new-window links share the existing login.
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        if let searchNavigation, navigation === searchNavigation {
            self.searchNavigation = nil
            if webView === web, selectedScreen == .archive, browserNavigation.canFocusArchiveSearch(url) {
                Task { await web.focusArchiveSearch() }
            }
        }
        if !url.path.contains("/login/") { lastRenewedLogin = nil; return }
        guard !renewingBrowserSession, lastRenewedLogin != url,
              let details = settings.serverDetails, details.hasAdmin else { return }
        renewingBrowserSession = true
        lastRenewedLogin = url
        Task {
            defer { renewingBrowserSession = false }
            do {
                guard let token = try runtime.browserAPIKey() else { return }
                try await browserAuthentication.authenticate(server: details.api, token: token, force: true)
                // Retry the intended admin page once after a server-side session expiry.
                let next = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "next" }?.value
                let destination = next.flatMap { URL(string: $0, relativeTo: details.admin)?.absoluteURL }
                webView.load(URLRequest(url: destination?.host == details.admin.host ? destination! : details.admin))
            } catch { settings.detail = "Could not renew browser login: \(error.localizedDescription)" }
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        settings.shutdown()
        Task {
            await startup?.value
            await settings.finishPrivateSharing()
            await settings.stopNetworkAccess()
            await settings.finishHTTPChange()
            await settings.finishCollectionChange()
            await menuRefresh?.value
            await Task.detached { [runtime] in runtime.stop() }.value
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct ArchiveBoxMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
