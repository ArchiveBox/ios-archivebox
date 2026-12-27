import SwiftUI
import ArchiveBoxCore
import UserNotifications
import AppIntents
import CoreSpotlight
#if os(iOS)
import UIKit
#endif
import WebKit

struct MainView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @FocusState private var tabletSearchFocused: Bool
    #endif
    @Bindable var settings: SettingsModel
    var settingsNavigationID: UUID? = nil
    var addNavigationID: UUID? = nil
    @State private var incomingServers: [URL] = []
    @State private var incomingAPIKey: String?
    @State private var confirmingServer = false
    @State private var didChooseLaunchScreen = false
    @State private var selection: Screen? = .settings
    @State private var pages = WebPages()
    @State private var openingAdd = false
    @State private var addPage: PageSession?
    @State private var reloadIDs: [Screen: UUID] = [:]
    // Use the preferred column for compact navigation. Forcing detailOnly
    // there also hides the sidebar when the window becomes wide again.
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    #if os(macOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    #else
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    #endif
    @State private var archiveNavigation = ArchiveNavigation.shared
    @State private var searchQuery = ""
    @Environment(\.colorScheme) private var colorScheme
    // Editing the field must not navigate the results page until Return.
    @State private var searchText = ""
    #if os(macOS)
    @State private var searchField = NSTextField()
    @State private var detailWidth: CGFloat = 0
    @State private var toolbarHeight: CGFloat = 0
    @State private var searchFocused = false
    #endif
    @State private var backHistory: [Screen] = []
    @State private var forwardHistory: [Screen] = []
    @State private var focusSearch: Screen?
    @State private var displayedPage: (screen: Screen, session: PageSession)?
    @State private var snapshotDestination: URL?
    @State private var routeError: String?

    private enum Screen: String, CaseIterable {
        case add, search, agent, activity, crawls, schedules, snapshots, results, tags, domains, importers, admin, users, personas, keys, webhooks
        case processes, machines, interfaces, binaries, plugins, workers, logs, github, docs, bugs, forum, extensionSource, settings

        var info: (title: String, icon: String, path: String) {
            switch self {
            case .add: ("Add URLs", "plus", "add/")
            case .search: ("Search Archive", "magnifyingglass", "admin/core/snapshot/")
            case .agent: ("AI Agent", "sparkles", "admin/agent/")
            case .activity: ("Activity", "arrow.down.circle", "admin/activity/")
            case .crawls: ("Crawl Jobs", "point.3.connected.trianglepath.dotted", "admin/crawls/crawl/")
            case .schedules: ("Scheduled Crawls", "calendar.badge.clock", "admin/crawls/crawlschedule/")
            case .snapshots: ("Library", "books.vertical", "admin/core/snapshot/grid/")
            case .results: ("Archive Results", "doc.richtext", "admin/core/archiveresult/")
            case .tags: ("Tags", "tag", "admin/core/tag/")
            case .domains: ("Domains", "globe", "admin/domains/")
            case .importers: ("Importers", "tray.and.arrow.down", "admin/importers/")
            case .admin: ("Admin", "person.crop.circle", "admin/")
            case .users: ("Users", "person.2", "admin/auth/user/")
            case .personas: ("Personas", "person.crop.rectangle.stack", "admin/personas/persona/")
            case .keys: ("API Keys", "key", "admin/api/apitoken/")
            case .webhooks: ("Rules Engine", "arrow.triangle.branch", "admin/rules/")
            case .processes: ("Processes", "cpu", "admin/machine/process/")
            case .machines: ("Machines", "desktopcomputer", "admin/machine/machine/")
            case .interfaces: ("Network Interfaces", "network", "admin/machine/networkinterface/")
            case .binaries: ("Binaries", "terminal", "admin/machine/binary/")
            case .plugins: ("Plugins", "puzzlepiece.extension", "admin/environment/plugins/")
            case .workers: ("Workers", "gearshape.2", "admin/environment/workers/")
            case .logs: ("Logs", "doc.text", "admin/environment/logs/")
            case .github: ("GitHub", "chevron.left.forwardslash.chevron.right", "https://github.com/ArchiveBox")
            case .docs: ("ArchiveBox Docs", "book", "https://github.com/ArchiveBox/ArchiveBox/wiki")
            case .bugs: ("Bug Reports", "ladybug", "https://github.com/ArchiveBox/ios-archivebox/issues")
            case .forum: ("Forum", "bubble.left.and.bubble.right", "https://zulip.archivebox.io")
            case .extensionSource: ("Browser Extension", "puzzlepiece.extension", "https://github.com/ArchiveBox/archivebox-browser-extension")
            case .settings: ("Settings", "gearshape", "")
            }
        }
        var isHelp: Bool { info.path.hasPrefix("https://") }
    }

    var body: some View {
        Group {
            if !didChooseLaunchScreen {
                ProgressView("Opening ArchiveBox…")
            } else if settings.showsSetupGuide {
                SetupGuide(connect: {
                    #if os(iOS)
                    settings.showLocalServer = false
                    #else
                    settings.selectConnection(.remote)
                    #endif
                    settings.dismissSetupGuide()
                    activate(.settings)
                }, chooseServer: { url in
                    settings.useDiscoveredServer(url); activate(.settings)
                }, useLocal: {
                    #if os(macOS)
                    settings.selectConnection(.local)
                    #else
                    settings.showLocalServer = true
                    #endif
                    settings.dismissSetupGuide()
                    activate(.settings)
                })
            } else {
                mainNavigation
            }
        }
        #if os(iOS)
        .background {
            if let page = settings.localServer.webView {
                LocalServerPage(page: page)
                    .id(ObjectIdentifier(page))
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        #endif
        .task {
            guard !didChooseLaunchScreen else { return }
            #if os(iOS)
            settings.browserAuthentication = pages.authentication
            #endif
            settings.load()
            ArchiveBoxShortcuts.updateAppShortcutParameters()
            ArchiveSystemIndex.connectionChanged()
            didChooseLaunchScreen = true
            #if os(iOS)
            // A saved connection should open normally even when offline.
            if !settings.serverText.isEmpty && !settings.tokenText.isEmpty {
                selection = .snapshots
                compactColumn = .sidebar
                columnVisibility = .all
            }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { settings.refreshShareServer() }
        }
        .task(id: settings.verifiedToken) {
            // Ask after setup gives this permission context, not over the welcome.
            guard settings.verifiedToken != nil else { return }
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
        .task(id: pollingServer) {
            guard pollingServer != nil else { return }
            while !Task.isCancelled {
                await settings.refreshReachability()
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
        }
        .onChange(of: settings.serverReachable) { _, reachable in
            if reachable { pages.reconnectFailedPages() }
        }
        .onChange(of: "\(settings.verifiedServer?.absoluteString ?? "")\n\(settings.verifiedToken ?? "")", initial: true) {
            pages.onWebLogin = { [weak settings, weak authentication = pages.authentication] page in
                guard let settings, let authentication else { return }
                settings.useWebLogin(page, authentication: authentication)
            }
            #if os(iOS)
            pages.onWebBack = { returnToSidebar() }
            #endif
            pages.configure(server: settings.verifiedServer, baseURL: settings.displayedBaseURL, token: settings.verifiedToken)
        }
        .task(id: "\(settings.verifiedServer?.absoluteString ?? "")\n\(settings.verifiedToken ?? "")") {
            guard let server = settings.verifiedServer, let token = settings.verifiedToken else { return }
            // A first embedded page otherwise pays for browser-session creation
            // after its tap. Begin it when the verified connection is available.
            pages.configure(server: server, baseURL: settings.displayedBaseURL, token: token)
            do {
                try await pages.authenticate()
                // Home isn't mounted while signing in on a phone. Populate
                // its first sample before Passwords can pause foreground polls.
                if usesPhoneHome, compactColumn == .detail, settings.sidebarStatus == nil {
                    try await settings.refreshSidebarProgress(server: server, token: token, authentication: pages.authentication)
                }
            } catch {
                // Startup preloading is optional. The visible page and sidebar
                // report errors through their usual request paths.
            }
        }
        .confirmationDialog("Connect to this ArchiveBox server?", isPresented: $confirmingServer) {
            Button("Use this server") {
                settings.useConnectionLink(incomingServers, apiKey: incomingAPIKey)
                incomingAPIKey = nil
                activate(.settings)
            }
            Button("Cancel", role: .cancel) { incomingAPIKey = nil; incomingServers = [] }
        } message: { Text(incomingServers.map(\.absoluteString).joined(separator: "\n")) }
        .onOpenURL { url in
            if let route = ArchiveRoute(url: url) { archiveNavigation.open(route); return }
            let servers = ConnectionLink.servers(from: url)
            if !servers.isEmpty {
                settings.load()
                incomingServers = servers
                incomingAPIKey = ConnectionLink.apiKey(from: url)
                if settings.serverText.isEmpty {
                    settings.useConnectionLink(servers, apiKey: incomingAPIKey); activate(.settings)
                    incomingAPIKey = nil
                } else { confirmingServer = true }
            }
            #if os(macOS)
            if url.scheme == "archivebox", url.host == "admin" { activate(.admin) }
            if url.scheme == "archivebox", url.host == "safari-extension-settings" {
                BrowserExtensionSetup.openSafariSettings { error in
                    if let error { settings.errorMessage = error.localizedDescription; activate(.add) }
                }
            }
            #endif
        }
        .onContinueUserActivity("io.archivebox.viewSnapshot") { activity in
            if let value = activity.userInfo?["route"] as? String,
               let url = URL(string: value), let route = ArchiveRoute(url: url) { archiveNavigation.open(route) }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let value = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
               let url = URL(string: EntityIdentifier(activityIdentifier: value)?.identifier ?? value),
               let route = ArchiveRoute(url: url) { archiveNavigation.open(route) }
        }
        .task(id: archiveNavigation.requestID) {
            guard let route = archiveNavigation.route else { return }
            switch route {
            case .search(let query):
                if query.isEmpty {
                    #if os(macOS)
                    focusArchiveSearch()
                    #else
                    openArchiveSearch()
                    #endif
                } else {
                    searchText = query
                    submitSearch()
                }
            case .add: openAdd()
            case .snapshot(let server, let id):
                do {
                    let configuration = try AppEnvironment.requireConfiguration()
                    guard configuration.addresses.contains(server) else {
                        throw ArchiveBoxError.message("This page belongs to a different ArchiveBox server. Connect to that server in Settings before opening the link.")
                    }
                    let snapshot = try await ArchiveBoxClient().snapshot(id: id, configuration: configuration)
                    try Task.checkCancellation()
                    guard try AppEnvironment.store.load().active_server == configuration else { return }
                    let page = ArchiveBoxSearchResult(snapshot: snapshot, server: configuration.server)
                    openSnapshot(page.archiveURL)
                    if #available(iOS 27.0, macOS 27.0, *) {
                        let intent = OpenArchivedPageWithSiriIntent()
                        intent.target = page
                        do { try await intent.donate() }
                        catch { NSLog("ArchiveBox action donation failed: %@", error.localizedDescription) }
                    }
                    do { try await ArchiveSystemIndex.update([page], configuration: configuration) }
                    catch { NSLog("ArchiveBox Spotlight indexing failed: %@", error.localizedDescription) }
                } catch { if !Task.isCancelled { routeError = error.localizedDescription } }
            }
        }
        .alert("Couldn’t open archived page", isPresented: Binding(get: { routeError != nil }, set: { if !$0 { routeError = nil } })) {
            Button("OK") { routeError = nil }
        } message: { Text(routeError ?? "") }
        #if os(iOS)
        .onChange(of: settings.verifiedToken) {
            if openingAdd { openAddPage() }
        }
        .onChange(of: settings.serverText) { cancelOpeningAdd() }
        .onChange(of: settings.serverError ?? settings.tokenError) {
            if openingAdd && settings.verifiedToken == nil { openAddPage() }
        }
        .onChange(of: addPageReady) {
            if addPageReady { activate(.add, reloadIfSelected: false) }
        }
        #endif
        .onChange(of: addNavigationID) { openAdd() }
        .onChange(of: settingsNavigationID) {
            settings.dismissSetupGuide()
            activate(.settings)
        }
        .onChange(of: settings.adminNavigationID) {
            cancelOpeningAdd()
            select(.admin)
            compactColumn = .detail
        }
        .onChange(of: selection) { _, screen in
            if focusSearch != screen { focusSearch = nil }
        }
        .onChange(of: settings.verifiedServer) { old, new in
            if old != nil && old != new {
                snapshotDestination = nil; searchQuery = ""
                searchText = ""
                backHistory.removeAll()
                forwardHistory.removeAll()
                focusSearch = nil
                displayedPage = nil
            }
        }
    }

    private var pollingServer: URL? {
        #if os(iOS)
        // WebKit's parallel requests for scripts and styles can occupy all
        // ordinary HTTP slots on a single-CPU guest. Resume probes after load.
        if settings.usingLocalServer && (openingAdd || displayedPage?.session.navigationLoading == true) { return nil }
        #endif
        return settings.verifiedServer
    }

    private var usesPhoneHome: Bool {
        #if os(iOS)
        // A narrow iPad window still uses the sidebar layout. The full-screen
        // iPhone menu alone puts its actions within thumb reach.
        UIDevice.current.userInterfaceIdiom == .phone && horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    private var connecting: some View {
        ProgressView("Connecting to server…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("server.switching")
    }

    private var mainNavigation: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            sidebarColumn
        } detail: {
            let screen = selection ?? .settings
            #if os(macOS)
            // Activity starts with interactive metrics, without the admin
            // breadcrumb bar. Keep them clear of the window's drag region.
            let needsTitle = screen == .settings || screen == .activity
            #endif
            Group {
                // A compact split view can instantiate the hidden Snapshots
                // grid while connecting. Its queries and previews would run
                // alongside the first page the user actually requested.
                if usesPhoneHome && compactColumn == .sidebar && screen == .snapshots && displayedPage == nil {
                    Color.clear
                }
                else if screen == .settings { SettingsView(model: settings) }
                // Keep Admin reachable after any connection failure so Get Key
                // can open the login and API Keys pages without a verified key.
                else if !screen.isHelp && screen != .admin && (settings.switchingServer || (settings.busy && !settings.tokenText.isEmpty && settings.verifiedToken == nil)) {
                    #if os(iOS)
                    if settings.usingLocalServer {
                        LocalServerProgress(local: settings.localServer)
                            .padding()
                            .accessibilityIdentifier("server.switching")
                    } else {
                        connecting
                    }
                    #else
                    connecting
                    #endif
                }
                else if !screen.isHelp && screen != .admin && !settings.tokenText.isEmpty && settings.verifiedToken == nil {
                    if let error = settings.tokenError ?? settings.serverError {
                        ContentUnavailableView {
                            Label("Couldn’t connect", systemImage: "network")
                        } description: {
                            Text(error)
                        } actions: {
                            if let saved = settings.rememberedServers.first(where: { $0.id == settings.server_id }) {
                                Button("Reconnect") { settings.useRememberedServer(saved) }
                                    .disabled(settings.busy)
                            }
                        }
                    } else {
                        // A saved connection waits for validation before busy becomes true.
                        connecting
                    }
                }
                else {
                    Group {
                        if screen == .add {
                            AddURLsView(model: settings, pages: pages, reloadID: reloadIDs[.add]) { session in
                                displayedPage = (screen, session)
                            }
                        }
                        else if let url = destination(screen) {
                            let session = pageSession(for: screen, url: url)
                            ServerWebView(url: url, title: screen.info.title, session: session,
                                          reloadID: screen == .admin ? settings.adminNavigationID : reloadIDs[screen])
                                .onChange(of: ObjectIdentifier(session), initial: true) {
                                    displayedPage = (screen, session)
                                    session.routing.openSnapshot = screen == .search ? { openSnapshot($0) } : nil
                                }
                                #if os(macOS)
                                .onChange(of: session.navigationLoading) { _, loading in
                                    // The server editor takes over after a successful search. Keep a
                                    // newer draft if the user typed again while results were loading.
                                    guard screen == .search, !loading, session.errorMessage == nil,
                                          let page = session.page.url, session.routing.canFocusArchiveSearch(page),
                                          let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems,
                                          items.first(where: { $0.name == "q" })?.value == searchQuery,
                                          searchText.trimmingCharacters(in: .whitespacesAndNewlines) == searchQuery else { return }
                                    searchText = ""
                                }
                                #else
                                .task(id: focusSearch == screen && session.canFocusSearch) {
                                    guard focusSearch == screen, session.canFocusSearch else { return }
                                    guard session.page.window != nil, let url = session.page.url,
                                          session.routing.canFocusArchiveSearch(url) else { return }
                                    // Whether focus succeeds or the field is unavailable, consume this
                                    // tap. A later tap must be able to try again on a recovered page.
                                    defer { if !Task.isCancelled { focusSearch = nil } }
                                    guard session.errorMessage == nil else { return }
                                    await session.page.focusArchiveSearch()
                                }
                                #endif
                        } else {
                            ContentUnavailableView("Connect your server", systemImage: "network", description: Text("Choose Settings to get started."))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(macOS)
                    // With the window controls in the sidebar, the server's own
                    // header can occupy the entire top edge of the detail column.
                    .ignoresSafeArea(.container, edges: needsTitle || columnVisibility == .detailOnly ? .bottom : .vertical)
                    #else
                    .ignoresSafeArea(.container, edges: .bottom)
                    #endif
                }
            }
            #if os(macOS)
            .onGeometryChange(for: CGSize.self) { geometry in
                CGSize(width: geometry.size.width, height: geometry.safeAreaInsets.top)
            } action: { size in
                detailWidth = size.width
                toolbarHeight = size.height
            }
            // The grouped Settings form paints its own background under the
            // transparent toolbar. Draw above that surface, below the controls.
            .overlay {
                if needsTitle || columnVisibility == .detailOnly {
                    GeometryReader { geometry in
                        detailHeaderColor
                            .frame(height: geometry.safeAreaInsets.top)
                            .offset(y: -geometry.safeAreaInsets.top)
                    }
                    .allowsHitTesting(false)
                }
            }
            .toolbar(removing: .title)
            .toolbar {
                if needsTitle {
                    ToolbarItem(placement: .navigation) {
                        Text(screen.info.title)
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 8)
                            .foregroundStyle(.white)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                if columnVisibility != .detailOnly {
                    // Retain the window controls' toolbar alignment on web pages
                    // without drawing any native controls over the web header.
                    ToolbarSpacer(.flexible, placement: .navigation)
                }
                // A collapsed sidebar still needs a way back. Only then does
                // the traffic-light group need space above the web content.
                if columnVisibility == .detailOnly {
                    ToolbarItem(placement: .navigation) {
                        HStack(spacing: 2) {
                            sidebarToggle
                            historyButtons
                        }
                        .foregroundStyle(Self.cream)
                    }
                    .sharedBackgroundVisibility(.hidden)
                    ToolbarItem(placement: .principal) {
                        // Leave room for navigation and Settings’ Save button.
                        archiveSearch
                            .frame(width: min(560, max(160, min(detailWidth / 2, detailWidth - 390))))
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            #else
            .navigationTitle(screen.info.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                if screen == .settings {
                    // A large navigation title scrolls out of view when the
                    // keyboard opens. Keep Settings beside the Back control.
                    ToolbarItem(placement: .topBarLeading) {
                        Text(screen.info.title)
                            .font(.headline)
                            .fixedSize()
                            .foregroundStyle(.white)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .toolbarBackground(detailHeaderColor, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar(screen == .settings ? .visible : .hidden, for: .navigationBar)
            .background {
                if screen != .settings {
                    // Tint only the status bar. Connection and loading states
                    // can be visible before the web page covers the detail pane.
                    Color(uiColor: .systemBackground)
                        .background(detailHeaderColor.ignoresSafeArea(.container, edges: .top))
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                // Pages without an embedded Back control still need navigation.
                // Reserve space so the button cannot cover the page's own controls.
                if screen != .settings && horizontalSizeClass == .regular && columnVisibility == .detailOnly {
                    tabletHeader
                } else if screen != .settings && showsDetailBack &&
                    !(displayedPage?.screen == screen && displayedPage?.session.nativeHeaderReady == true) {
                    HStack(spacing: 0) {
                        detailBackButton
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 44)
                    .background(detailHeaderColor)
                }
            }
            #endif
        }
        #if os(iOS)
        // A live size-class change otherwise restores the system navigation
        // bar over the web header. Keep selection and cached pages in MainView
        // while SwiftUI reconstructs just the split view for the new width.
        .id(horizontalSizeClass)
        // Record the split view's actual response to a tap when UI automation cannot reach the sidebar.
        .onChange(of: compactColumn) { _, value in
            NSLog("ArchiveBox sidebar compact changed: %@", String(describing: value))
        }
        .onChange(of: columnVisibility) { _, value in
            NSLog("ArchiveBox sidebar visibility changed: %@", String(describing: value))
        }
        #else
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // On macOS 26 the sidebar starts below the toolbar. Keep the
        // buttons inside the full split view so AppKit can hit-test them.
        .overlay {
            GeometryReader { window in
                if detailWidth > 0 && columnVisibility != .detailOnly {
                    sidebarHeader
                        .frame(width: max(0, window.size.width - detailWidth), height: toolbarHeight)
                        .background(Self.bookcloth, ignoresSafeAreaEdges: [])
                        .background(detailHeaderColor)
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        // AppKit can inset and round the sidebar independently of the window.
        // Continue the header and paper behind that inset, including on resize.
        .containerBackground(for: .window) {
            GeometryReader { window in
                if detailWidth > 0 && columnVisibility != .detailOnly {
                    VStack(spacing: 0) {
                        detailHeaderColor.frame(height: toolbarHeight)
                        Color("SidebarStatusBackground")
                    }
                    .frame(width: max(0, window.size.width - detailWidth))
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .ignoresSafeArea()
        }
        #endif
    }

    #if os(macOS)
    private var sidebarHeader: some View {
        HStack(spacing: 2) {
            sidebarToggle
            historyButtons
            Button {
                // The admin list is the unfiltered search destination.
                // Always leave a cached replay or filtered page behind.
                if let server = settings.verifiedServer {
                    openSnapshot(server.appending(path: Screen.search.info.path))
                }
            } label: {
                Text("ArchiveBox")
                    .font(.body.weight(.semibold))
                    .shadow(color: .black.opacity(0.3), radius: 0.5, y: -0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar.title")
            .help("Snapshots")
            .disabled(settings.verifiedServer == nil)
        }
        .foregroundStyle(Self.cream)
        .padding(.leading, 80)
        .padding(.trailing, 8)
    }
    #endif

    private var sidebarRailInsets: EdgeInsets? {
        #if os(iOS)
        EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 16)
        #else
        nil
        #endif
    }

    private var sidebarColumn: some View {
        Group {
            #if os(iOS)
            if usesPhoneHome {
                // Keep the list viewport between the fixed controls. With
                // safeAreaInset a partly visible Settings row could receive
                // focus under Search and send a tap to the wrong button.
                VStack(spacing: 0) {
                    phoneHomeHeader
                    sidebarList
                        .listStyle(.plain)
                        .listRowSpacing(2)
                        .contentMargins(.top, 0, for: .scrollContent)
                        .contentMargins(.horizontal, 16, for: .scrollContent)
                    phoneHomeActions
                }
            } else {
                // The rail owns its footer; the scrolling viewport ends above it.
                VStack(spacing: 0) {
                    sidebarList
                        .listStyle(.sidebar)
                        .contentMargins(.horizontal, 10, for: .scrollContent)
                    sidebarSummary()
                }
            }
            #else
            VStack(spacing: 0) {
                // Keep a single field editor when AppKit moves search to the toolbar.
                if columnVisibility != .detailOnly {
                    archiveSearch
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                }
                Button(action: openAdd) {
                    Label(Screen.add.info.title, systemImage: Screen.add.info.icon)
                        .fontWeight(.semibold)
                        .foregroundStyle(Self.maroon)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background {
                            Self.controlShape.fill(Self.manila.gradient)
                                .strokeBorder(.brown.opacity(0.35), lineWidth: 1)
                        }
                        .contentShape(Self.controlShape)
                }
                .buttonStyle(.plain)
                .help("Add URLs (⌘N)")
                .accessibilityAddTraits(selection == .add ? .isSelected : [])
                .accessibilityIdentifier("sidebar.add")
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                sidebarList.listStyle(.sidebar)
                sidebarSummary()
            }
            #endif
        }
        .background(Color("SidebarStatusBackground").opacity(0.94))
        #if os(iOS)
        .navigationTitle(usesPhoneHome ? "ArchiveBox" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(usesPhoneHome || alignsTabletWebHeader ? .hidden : .automatic, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            if alignsTabletWebHeader {
                tabletHeader
            }
        }
        .toolbar {
            if !usesPhoneHome && !alignsTabletWebHeader {
                ToolbarItem(placement: .principal) {
                    sidebarTitle
                        .accessibilityIdentifier("sidebar.title")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        #endif
        #if os(macOS)
        .navigationTitle("ArchiveBox")
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 240, ideal: 252)
        #else
        .navigationSplitViewColumnWidth(min: 210, ideal: 240)
        #endif
    }

    private var sidebarList: some View {
        List {
            if usesPhoneHome {
                sidebarSummary(compactHome: true)
                    .listRowInsets(EdgeInsets(top: 12, leading: 8, bottom: 10, trailing: 8))
                    .listRowBackground(Color.clear)
            } else {
                serverSwitcher.listRowInsets(sidebarRailInsets)
                #if os(iOS)
                if !alignsTabletWebHeader {
                    sidebarSearch.listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 4, trailing: 0))
                }
                rows([.add])
                #endif
            }
            rows([.agent])
            Section("Collection") { rows([.snapshots, .importers, .domains, .personas, .schedules, .crawls, .tags]) }
            Section {
                rows([.users, .keys, .webhooks, .processes, .machines, .interfaces, .binaries, .plugins, .workers, .results, .logs])
            } header: {
                Button { activate(.admin) } label: {
                    HStack { Text("Admin"); Image(systemName: "arrow.up.right").imageScale(.small) }
                }
                .buttonStyle(.plain).disabled(settings.verifiedServer == nil)
                .accessibilityLabel("Admin home").accessibilityIdentifier("sidebar.admin")
            }
            Section("Help") { rows([.docs, .extensionSource, .github, .bugs, .forum]) }
            Section { rows([.settings]) }
        }
        #if os(iOS)
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 44)
        #endif
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("sidebar")
    }

    private func sidebarSummary(compactHome: Bool = false) -> some View {
        // Compact navigation can leave the split view in detailOnly after
        // Back. On iPhone the Home row's own appearance tracks visibility.
        let visible = compactHome || columnVisibility != .detailOnly
        let summary = SidebarSummary(settings: settings, authentication: pages.authentication,
                       sidebarVisible: pollingServer != nil && visible, compactHome: compactHome) { activate(.activity) }
        #if os(iOS)
        // Keep the sidebar footprint stable while restoring a saved local server.
        let starting = settings.usingLocalServer && settings.localServer.status != nil
        return summary.opacity(starting ? 0 : 1).accessibilityHidden(starting)
            .overlay {
                if starting {
                    LocalServerProgress(local: settings.localServer)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                }
            }
        #else
        return summary
        #endif
    }

    @ViewBuilder private var serverSwitcher: some View {
        if settings.quickSwitchServers.count > 1 {
            Menu {
                ForEach(settings.quickSwitchServers) { server in
                    Button {
                        guard server.id != settings.server_id else { return }
                        settings.useRememberedServer(server)
                        if !server.hasAPIKey { activate(.settings) }
                    } label: {
                        Label(server.menuLabel(in: settings.quickSwitchServers),
                              systemImage: server.id == settings.server_id ? "checkmark.circle.fill" : "server.rack")
                    }
                    .accessibilityIdentifier("sidebar.switchServer.\(server.id)")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "server.rack")
                    let current = settings.quickSwitchServers.first { $0.id == settings.server_id }
                    Text(current?.displayName ?? settings.displayedBaseURL?.host() ?? "Choose server")
                        .lineLimit(1).truncationMode(.middle)
                    #if os(iOS)
                    Image(systemName: "chevron.down").imageScale(.small)
                    #else
                    Spacer()
                    #endif
                }
            }
            .accessibilityIdentifier("sidebar.serverSwitcher")
        }
    }

    private func pageSession(for screen: Screen, url: URL) -> PageSession {
        var key = "\(screen.rawValue)-\(url)"
        // Each submission gets a reload ID, so reuse one WebView for all toolbar queries.
        if screen == .search { key = screen.rawValue }
        return pages.page(for: key, baseURL: settings.displayedBaseURL,
                          server: settings.verifiedServer, token: settings.verifiedToken)
    }

    // Match the web admin header so both columns share one continuous band.
    private var detailHeaderColor: Color {
        Color(red: 165.0 / 255, green: 28.0 / 255, blue: 80.0 / 255)
    }

    private static let maroon = Color(red: 0.40, green: 0.08, blue: 0.13)
    private static let manila = Color(red: 0.96, green: 0.81, blue: 0.53)
    private static let cream = Color(red: 1, green: 0.97, blue: 0.88)
    private static let ivory = Color(red: 1, green: 244.0 / 255, blue: 220.0 / 255)
    private static let controlShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

    @ViewBuilder private func sidebarRowBackground(_ screen: Screen) -> some View {
        if selection == screen {
            Self.controlShape.fill(Self.maroon)
        } else if screen == .snapshots {
            // Keep Library distinct even when another section is selected.
            Self.controlShape.fill(Self.manila.opacity(0.22))
                .strokeBorder(.brown.opacity(0.35), lineWidth: 1)
        }
    }

    // Tile fine crosswise threads at a fixed scale so resizing the sidebar
    // never stretches the fabric or changes its grain.
    private static let bookcloth = ImagePaint(image: Image(size: CGSize(width: 32, height: 32)) { context in
        for index in 0..<32 {
            let light = 0.018 + Double(index * 7 % 11) * 0.004
            let warp = CGRect(x: CGFloat(index), y: 0, width: 0.5, height: 32)
            let weft = CGRect(x: 0, y: CGFloat(index), width: 32, height: 0.5)
            context.fill(Path(warp), with: .color(.white.opacity(light)))
            context.fill(Path(weft), with: .color(.black.opacity(light)))
        }
    })

    private var sidebarToggle: some View {
        let hidden = columnVisibility == .detailOnly
        return Button {
            withAnimation { columnVisibility = hidden ? .all : .detailOnly }
        } label: {
            Image(systemName: "sidebar.left")
                #if os(macOS)
                .font(.title3)
                .frame(width: 30, height: 30)
                #else
                .frame(width: 44, height: 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hidden ? "Show Sidebar" : "Hide Sidebar")
        .help(hidden ? "Show Sidebar" : "Hide Sidebar")
    }

    private var historyButtons: some View {
        HStack(spacing: 0) {
            historyButton(back: true)
            historyButton(back: false)
        }
        .buttonStyle(.plain)
    }

    private func historyButton(back: Bool) -> some View {
        Button { navigate(back: back) } label: {
            Image(systemName: back ? "chevron.backward" : "chevron.forward")
                #if os(macOS)
                .frame(width: 24, height: 32)
                #else
                .frame(width: 44, height: 44)
                #endif
                .contentShape(Rectangle())
        }
        .disabled(back ? backHistory.isEmpty && currentPage?.canGoBack != true
                       : forwardHistory.isEmpty && currentPage?.canGoForward != true)
        .accessibilityLabel(back ? "Back" : "Forward")
        .keyboardShortcut(back ? "[" : "]")
        .help(back ? "Back (⌘[)" : "Forward (⌘])")
    }

    private var currentPage: PageSession? {
        displayedPage?.screen == selection ? displayedPage?.session : nil
    }

    private func navigate(back: Bool) {
        guard let selection else { return }
        // Each section owns its own WKWebView. Let it traverse links first,
        // then switch sections without reloading the cached form or scroll position.
        if let session = currentPage, back ? session.canGoBack : session.canGoForward {
            session.errorMessage = nil
            if back { session.page.goBack() } else { session.page.goForward() }
            return
        }
        guard let target = back ? backHistory.popLast() : forwardHistory.popLast() else { return }
        if back { forwardHistory.append(selection) } else { backHistory.append(selection) }
        settings.preserveExplicitNavigation()
        self.selection = target
    }

    #if os(macOS)
    private var archiveSearch: some View {
        HStack(spacing: 8) {
            Button(action: focusArchiveSearch) {
                Image(systemName: "magnifyingglass")
            }
            .keyboardShortcut("k")
            .accessibilityLabel("Search Archive")
            ArchiveSearch(field: searchField, text: $searchText, focused: $searchFocused, submit: submitSearch)
                .accessibilityIdentifier("sidebar.search")
            if searchText.isEmpty {
                Text("⌘S").font(.body).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Button {
                    searchText = ""
                    focusArchiveSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .accessibilityLabel("Clear search")
            }
        }
        .buttonStyle(.plain)
        .disabled(settings.verifiedServer == nil)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 32)
        .background(Color("SidebarStatusBackground").opacity(columnVisibility == .detailOnly ? 1 : 0), in: Self.controlShape)
        .background(.background.opacity(0.8), in: Self.controlShape)
        .overlay(Self.controlShape.strokeBorder(.primary.opacity(0.14)))
        .overlay {
            if searchFocused {
                Self.controlShape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private func focusArchiveSearch() {
        // Find in Page owns the first responder until its AppKit bar is dismissed.
        if let browser = displayedPage?.session.page.enclosingScrollView as? BrowserScrollView,
           browser.isFindBarVisible {
            browser.finder.performAction(.hideFindInterface)
        }
        // AppKit can transfer focus directly from the web page to the field editor.
        if searchField.isEnabled { searchField.selectText(nil) }
    }
    #endif

    private func submitSearch() {
        #if os(iOS)
        tabletSearchFocused = false
        #endif
        focusSearch = nil
        searchQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        reloadIDs[.search] = UUID()
        activate(.search, reloadIfSelected: false)
    }

    #if os(iOS)
    private func openArchiveSearch() {
        // Keep the server's current form and its folder, tag, domain, and
        // filter-panel selections when the user returns to the sidebar.
        let screen: Screen
        if let displayedPage, displayedPage.screen == selection, displayedPage.screen != .add,
           let url = displayedPage.session.page.url, displayedPage.session.routing.canFocusArchiveSearch(url) {
            screen = displayedPage.screen
        } else {
            screen = .search
            // A link can take the cached Search tab away from the list.
            // Restore it before requesting focus, leaving valid queries alone.
            if let url = destination(screen) {
                let session = pageSession(for: screen, url: url)
                if let current = session.page.url, !session.routing.canFocusArchiveSearch(current) {
                    session.load(url, requestID: reloadIDs[screen], force: true)
                }
            }
        }
        focusSearch = screen
        activate(screen, reloadIfSelected: false)
    }

    private var sidebarSearch: some View {
        Button {
            openArchiveSearch()
        } label: {
            Label("Search archive", systemImage: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(Color.primary.opacity(0.07), in: Self.controlShape)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar.search")
        .disabled(settings.verifiedServer == nil)
    }

    private var tabletHeader: some View {
        // One-line embedded admin headers use a 44px border box.
        HStack(spacing: 0) {
            sidebarToggle
            // Give the editor room for the query on narrow iPad rails.
            if !tabletSearchFocused { historyButtons }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("Search archive", text: $searchText,
                          prompt: Text("Search").foregroundStyle(Self.cream.opacity(0.9)))
                    .focused($tabletSearchFocused)
                    .textFieldStyle(.plain)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(submitSearch)
                    .accessibilityIdentifier("sidebar.search")
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .font(.subheadline)
            .tint(Self.cream)
            .disabled(settings.verifiedServer == nil)
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(.black.opacity(0.18), in: Self.controlShape)
            .padding(.trailing, 10)
        }
        .foregroundStyle(Self.cream)
        .frame(height: 44)
        .background(Self.bookcloth)
        .background(detailHeaderColor.ignoresSafeArea(edges: .top))
    }

    private var alignsTabletWebHeader: Bool {
        // Only a persistent sidebar sits beside the embedded admin header.
        horizontalSizeClass == .regular && columnVisibility != .detailOnly && selection != nil
    }

    private var sidebarTitle: some View {
        Text("ArchiveBox")
            .font(.headline)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityAddTraits(.isHeader)
    }

    private var showsDetailBack: Bool {
        horizontalSizeClass == .compact || columnVisibility == .detailOnly
    }

    private func returnToSidebar() {
        settings.preserveExplicitNavigation()
        focusSearch = nil
        withAnimation {
            compactColumn = .sidebar
            columnVisibility = .all
        }
    }

    private var detailBackButton: some View {
        SidebarBackButton(action: returnToSidebar)
            .frame(width: 44, height: 44)
    }

    private var phoneHomeHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "archivebox.fill")
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)
            sidebarTitle.layoutPriority(1)
            if settings.quickSwitchServers.count > 1 {
                Spacer(minLength: 8)
                serverSwitcher.font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: settings.quickSwitchServers.count > 1 ? .leading : .center)
        .foregroundStyle(Self.cream)
        .tint(Self.cream)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Self.bookcloth)
        .background(Self.maroon.ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private var phoneHomeActions: some View {
        HStack(spacing: 10) {
            sidebarSearch
            Button { openingAdd ? cancelOpeningAdd() : openAdd() } label: {
                HStack(spacing: 5) {
                    Image(systemName: openingAdd ? "xmark" : "plus")
                    Text(openingAdd ? "Opening…" : "Add")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Self.maroon)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .background(Self.manila.gradient, in: Self.controlShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(openingAdd ? "Cancel" : "Add URLs")
            .accessibilityIdentifier("sidebar.add")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(.regularMaterial)
    }
    #endif

    @ViewBuilder private func rows(_ screens: [Screen]) -> some View {
        ForEach(screens, id: \.self) { screen in
            let title = screen.info.title
            let cancelling = screen == .add && openingAdd
            let iconColor = colorScheme == .dark ? Self.manila : Self.maroon
            Button {
                if cancelling { cancelOpeningAdd() }
                else if screen == .add { openAdd() }
                else { activate(screen) }
            } label: {
                Label {
                    Text(cancelling ? "Opening Add URLs…" : title)
                        .bold(screen == .snapshots || screen == .add)
                        .foregroundStyle(selection == screen ? Color.white : screen == .add ? iconColor : Color.primary)
                } icon: {
                    Image(systemName: cancelling ? "xmark" : screen == .add ? "plus.circle.fill" : screen.info.icon)
                        .foregroundStyle(selection == screen ? Self.ivory : iconColor)
                }
                #if os(macOS)
                .font(.body)
                .frame(minHeight: screen == .snapshots ? 32 : 28)
                #else
                .frame(minHeight: 44)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .listRowInsets(sidebarRailInsets)
                #if os(iOS)
                .listRowSeparator(.hidden)
                #endif
                .listRowBackground(
                    sidebarRowBackground(screen)
                        #if os(macOS)
                        .padding(.horizontal, 10)
                        #endif
                        .padding(.vertical, 2)
                )
                .accessibilityAddTraits(selection == screen ? .isSelected : [])
                .accessibilityIdentifier("sidebar.\(screen.rawValue)")
                .accessibilityHint(cancelling ? "Cancel" : screen.isHelp ? "Opens in your browser" : "Shows \(title)")
                .disabled(screen != .add && screen != .settings && !screen.isHelp && settings.verifiedServer == nil)
        }
    }

    private func cancelOpeningAdd() {
        openingAdd = false
        addPage = nil
    }

    private func openAdd() {
        #if os(iOS)
        // A cold guest can still be booting when Add is tapped. Keep the
        // sidebar usable until the actual streamed form starts rendering.
        if settings.usingLocalServer {
            guard !openingAdd else { return }
            settings.preserveExplicitNavigation()
            openingAdd = true
            openAddPage()
            return
        }
        #else
        if settings.verifiedServer != nil && settings.verifiedToken != nil {
            openAddPage()
            activate(.add, reloadIfSelected: false)
            return
        }
        #endif
        activate(.add)
    }

    #if os(iOS)
    private var addPageReady: Bool {
        guard openingAdd, let page = addPage else { return false }
        // PageSession clears isLoading when WebKit commits the document or
        // reports an error. Mount the form then so a cold, offscreen WebView
        // doesn't have to finish every subresource before it can be displayed.
        return !page.isLoading
    }
    #endif

    private func openAddPage() {
        guard let server = settings.verifiedServer, let token = settings.verifiedToken else {
            if settings.serverError != nil || settings.tokenError != nil { activate(.settings) }
            return
        }
        let page = pages.page(for: "add-\(server)", baseURL: settings.displayedBaseURL, server: server, token: token)
        // Back to the menu leaves the same screen selected. Keep any edits
        // there, but a completed submission has navigated away from /add/.
        if !page.isLoading && (page.page.url?.path != "/add" || page.errorMessage != nil) {
            reloadIDs[.add] = UUID()
        }
        page.load(server.appending(path: "add/"), requestID: reloadIDs[.add])
        addPage = page
    }

    private func select(_ screen: Screen) {
        if !usesPhoneHome {
            forwardHistory.removeAll()
            if let selection, selection != screen { backHistory.append(selection) }
        }
        selection = screen
    }

    private func activate(_ screen: Screen, reloadIfSelected: Bool = true) {
        cancelOpeningAdd()
        settings.preserveExplicitNavigation()
        if screen.isHelp, let url = URL(string: screen.info.path) { openURL(url); return }
        // Only an explicit repeat click resets the page. Switching away and back
        // retains the cached page, including its current URL and form contents.
        if selection == screen && reloadIfSelected {
            if screen == .admin { settings.openAdmin(settings.adminURL) }
            else {
                if screen == .snapshots { snapshotDestination = nil }
                reloadIDs[screen] = UUID()
            }
        }
        select(screen)
        compactColumn = .detail
    }

    private func openSnapshot(_ url: URL) {
        cancelOpeningAdd()
        settings.preserveExplicitNavigation()
        snapshotDestination = url
        reloadIDs[.snapshots] = UUID()
        select(.snapshots)
        compactColumn = .detail
    }

    private func destination(_ screen: Screen) -> URL? {
        if screen == .snapshots, let snapshotDestination { return snapshotDestination }
        if screen == .search, let server = settings.verifiedServer {
            let items = searchQuery.isEmpty ? [] : [URLQueryItem(name: "q", value: searchQuery)]
            return server.appending(path: screen.info.path).appending(queryItems: items)
        }
        if screen.isHelp { return nil }
        if screen == .admin, let target = settings.adminDestination { return target }
        return settings.verifiedServer?.appending(path: screen.info.path)
    }
}

#if os(macOS)
private struct ArchiveSearch: NSViewRepresentable {
    let field: NSTextField
    @Binding var text: String
    @Binding var focused: Bool
    let submit: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        field.placeholderString = "Search Archive"
        // Draw focus around the entire search field, including its buttons.
        field.focusRingType = .none
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.isEnabled = context.environment.isEnabled
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let search: ArchiveSearch
        init(_ search: ArchiveSearch) { self.search = search }

        func controlTextDidBeginEditing(_ notification: Notification) {
            search.focused = true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            search.focused = false
        }

        func controlTextDidChange(_ notification: Notification) {
            search.text = search.field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            // Moving focus to the sidebar must never submit an unfinished search.
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            control.window?.makeFirstResponder(nil)
            search.submit()
            return true
        }
    }
}
#else
// A plain SwiftUI overlay hit-tests to the WKWebView below it. Its scroll
// gestures can consume Back taps even when accessibility says the button is
// hittable. A native control owns this 44-point target independently of WebKit.
private struct SidebarBackButton: UIViewRepresentable {
    var action: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "chevron.left", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        button.tintColor = .white
        button.accessibilityLabel = "Back to menu"
        button.accessibilityIdentifier = "navigation.sidebar"
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.6
        button.layer.shadowRadius = 1
        button.layer.shadowOffset = .zero
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let identifier = UIAction.Identifier("showSidebar")
        button.removeAction(identifiedBy: identifier, for: .touchUpInside)
        button.addAction(UIAction(identifier: identifier) { _ in action() }, for: .touchUpInside)
    }
}
#endif
