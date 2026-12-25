import SwiftUI
import WebKit
import ArchiveBoxCore
#if os(iOS)
import UIKit
#endif

// Embedded pages share an in-memory cookie store; the Keychain API key restores
// the session after relaunch without persisting browser credentials.
@MainActor @Observable final class PageSession {
    let page: WKWebView
    let routing: BrowserNavigation
    var errorMessage: String?
    var isLoading = true
    var navigationLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    var nativeHeaderReady = false
    @ObservationIgnored private var receivedHeader = false
    var loadingProgress = 0.0
    @ObservationIgnored private var loadingObservations: [NSKeyValueObservation] = []
    private var started = false
    private var requestID: UUID?
    private var navigation: Task<Void, Never>?
    private unowned let owner: WebPages
    private var destination: URL?
    private var renewedLogin: URL?
    private var didFallbackActivity = false
    #if os(iOS)
    private var searchEditorReady = false
    private var webViewMounted = false
    // Focus must wait for the editor and its window, not unrelated subresources.
    var canFocusSearch: Bool { webViewMounted && searchEditorReady }
    #else
    var canFocusSearch: Bool { !isLoading && !navigationLoading }
    #endif
    private let diagnosticID = String(UUID().uuidString.prefix(8))
    init(_ page: WKWebView, routing: BrowserNavigation, owner: WebPages) {
        self.page = page; self.routing = routing; self.owner = owner
        // Observe WebKit itself so links, back/forward, and redirects count too.
        loadingObservations = [
            page.observe(\.isLoading, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    navigationLoading = self.page.isLoading
                }
            },
            page.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    loadingProgress = self.page.estimatedProgress
                }
            }
        ]
        // Same-document navigations can change history without a loading event.
        loadingObservations.append(page.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.canGoBack = self?.page.canGoBack == true }
        })
        loadingObservations.append(page.observe(\.canGoForward, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.canGoForward = self?.page.canGoForward == true }
        })
        // Present the document as soon as WebKit starts rendering it. Archived
        // subframes may keep loading long after the main page is usable.
        routing.didStartProvisional = { [weak self] _ in
            guard let self else { return }
            #if os(iOS)
            searchEditorReady = false
            #endif
            NSLog("ArchiveBox page navigation %@: provisional navigation started", diagnosticID)
        }
        routing.didCommit = { [weak self] page in
            guard let self, page.url?.scheme != "about" else { return }
            // WebKit may keep the previous document onscreen while parsing
            // its replacement. Keep its Back button until the new header
            // arrives or the document finishes without one.
            receivedHeader = false
            NSLog("ArchiveBox page navigation %@: committed", diagnosticID)
            isLoading = false
        }
        routing.didFail = { [weak self] error in
            guard let self else { return }
            nativeHeaderReady = false
            let details = error as NSError
            NSLog("ArchiveBox page navigation %@: failed domain=%@ code=%ld",
                  diagnosticID, details.domain, details.code)
            isLoading = false
            errorMessage = error.localizedDescription
        }
        routing.nativeHeaderReady = { [weak self] in
            self?.receivedHeader = true
            self?.nativeHeaderReady = true
        }
        #if os(iOS)
        (page as? MountedWebView)?.onMountChange = { [weak self] mounted in
            // A UIKit update can run inside SwiftUI's view update. Publish
            // after that update so the focus task runs on the mounted view.
            Task { @MainActor [weak self] in
                guard let self, mounted == (self.page.window != nil) else { return }
                self.webViewMounted = mounted
            }
        }
        routing.nativeSearchReady = { [weak self] in self?.searchEditorReady = true }
        #endif
        routing.legacyActivityFallback = { [weak self] response in
            // Older Core versions put the monitor in the normal admin page.
            // Only the missing standalone route falls back, not login or errors.
            guard let self, owner.hasCredentials, !didFallbackActivity, let destination,
                  let legacyURL = BrowserNavigation.legacyActivityURL(
                    for: response, expected: owner.authentication.authenticatedPageURL(destination)
                  ) else { return nil }
            didFallbackActivity = true
            return legacyURL
        }
        routing.didFinish = { [weak self] page in
            guard let self, page.url?.scheme != "about" else { return }
            NSLog("ArchiveBox page navigation %@: finished", diagnosticID)
            nativeHeaderReady = receivedHeader
            isLoading = false
            #if os(iOS)
            // Older servers have no editor-ready bridge. They can still use
            // the same focus request once the main document has loaded.
            if let url = page.url, routing.canFocusArchiveSearch(url) { searchEditorReady = true }
            #endif
            if !owner.hasCredentials { owner.onWebLogin?(page) }
            guard page.url?.path.contains("/login") == true else { renewedLogin = nil; return }
            // Renew an expired session once per login URL, including navigations
            // initiated inside a page rather than only the initial sidebar load.
            guard self.owner.hasCredentials, renewedLogin != page.url, let destination else { return }
            renewedLogin = page.url
            isLoading = true
            navigation = Task {
                do {
                    try await self.owner.authenticate(force: true)
                    try Task.checkCancellation()
                    routing.authenticatedOrigin = owner.authentication.adminURL
                    page.load(URLRequest(url: owner.authentication.authenticatedPageURL(destination)))
                } catch { if !Task.isCancelled { self.isLoading = false; self.errorMessage = error.localizedDescription } }
            }
        }
    }

    func refresh() {
        guard let current = page.url, ["http", "https"].contains(current.scheme) else {
            reconnect()
            return
        }
        destination = current
        errorMessage = nil
        page.reload()
    }

    func reconnect() {
        if let destination { load(destination, requestID: requestID, force: true) }
    }

    func disconnect() {
        navigation?.cancel()
        navigation = nil
        page.stopLoading()
        nativeHeaderReady = false
        isLoading = true
        #if os(iOS)
        searchEditorReady = false
        #endif
        // Stop timers and redirects in cached pages while credentials are absent.
        // Keep the destination so the same connection can authenticate and reload it.
        page.loadHTMLString("", baseURL: nil)
        renewedLogin = nil
    }

    func load(_ url: URL, requestID: UUID?, force: Bool = false) {
        guard force || !started || self.requestID != requestID else { return }
        NSLog("ArchiveBox page navigation %@: requested", diagnosticID)
        destination = url
        didFallbackActivity = false
        #if os(iOS)
        searchEditorReady = false
        #endif
        loadingProgress = 0
        started = true
        self.requestID = requestID
        navigation?.cancel()
        errorMessage = nil
        isLoading = true
        // Navigation belongs to the cached page, not a transient SwiftUI view.
        // Sidebar transitions must not cancel a load and leave a blank cached page.
        navigation = Task {
            do {
                try await owner.authenticate()
                NSLog("ArchiveBox page navigation %@: authenticated", diagnosticID)
                // A superseded load may still finish awaiting the shared login.
                // Stop it before it can cancel the newer navigation on this page.
                try Task.checkCancellation()
                routing.authenticatedOrigin = owner.authentication.adminURL
                NSLog("ArchiveBox page navigation %@: invoking WebKit mounted=%d width=%.0f height=%.0f",
                      diagnosticID, page.window == nil ? 0 : 1, Double(page.frame.width), Double(page.frame.height))
                var request = URLRequest(url: owner.authentication.authenticatedPageURL(url))
                #if os(iOS)
                // WebKit can reissue a GET several times after a network path
                // change. A deliberate reload always gets a new request ID.
                if LocalServer.installed, request.url?.absoluteString.hasPrefix(LocalServer.address + "/") == true {
                    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
                }
                #endif
                let webNavigation = page.load(request)
                NSLog("ArchiveBox page navigation %@: WebKit returned handleCreated=%d isLoading=%d",
                      diagnosticID, webNavigation == nil ? 0 : 1, page.isLoading ? 1 : 0)
            }
            catch {
                let details = error as NSError
                #if os(iOS)
                let appState = String(UIApplication.shared.applicationState.rawValue)
                #else
                let appState = "not-applicable"
                #endif
                NSLog("ArchiveBox page navigation %@: preparation failed type=%@ domain=%@ code=%ld cancelled=%d appState=%@",
                      diagnosticID, String(reflecting: type(of: error)), details.domain, details.code,
                      Task.isCancelled ? 1 : 0, appState)
                if !Task.isCancelled { isLoading = false; errorMessage = error.localizedDescription }
            }
        }
    }
}

@MainActor final class WebPages {
    private var pages: [String: PageSession] = [:]
    let authentication = BrowserAuthentication()
    private var server: URL?
    private var token: String?
    private var baseURL: URL?
    private var clearingSession: Task<Void, Never>?
    var hasCredentials: Bool { server != nil && token != nil }
    var onWebLogin: ((WKWebView) -> Void)?
    var onWebBack: (() -> Void)?

    func reconnectFailedPages() {
        for page in pages.values where page.errorMessage != nil { page.reconnect() }
    }

    func configure(server: URL?, baseURL: URL?, token: String?) {
        guard self.server != server || self.token != token || self.baseURL != baseURL else { return }
        let changedServer = self.server != server
        // A cached page belongs to the server it was created for. Changing its
        // routing boundary would send its old navigations to the external browser.
        for key in pages.keys.filter({ changedServer || pages[$0]?.routing.baseURL != baseURL }) {
            pages.removeValue(forKey: key)?.disconnect()
        }
        self.server = server; self.token = token
        self.baseURL = baseURL
        if changedServer || server == nil || token == nil {
            for page in pages.values { page.disconnect() }
            let previous = clearingSession
            clearingSession = Task {
                await previous?.value
                await authentication.clear()
            }
            if server == nil || token == nil { return }
        }
        for page in pages.values { page.reconnect() }
    }

    func authenticate(force: Bool = false) async throws {
        await clearingSession?.value
        try Task.checkCancellation()
        guard let server, let token else { return }
        try await authentication.authenticate(server: server, token: token, force: force)
    }

    // Retain each screen's page independently, but allocate it only when visited.
    // All pages share the same authenticated in-memory cookie store.
    func page(for key: String, baseURL: URL?, server: URL?, token: String?) -> PageSession {
        // Bind credentials before creating or loading a page. A separate SwiftUI
        // task can run after the first navigation or be cancelled during setup.
        configure(server: server, baseURL: baseURL, token: token)
        if let page = pages[key] { return page }
        let configuration = WKWebViewConfiguration()
        // Match the companion's standalone monitor without stripping the admin
        // chrome from other screens or altering its server-owned polling code.
        configuration.websiteDataStore = authentication.dataStore
        // Use the same system family as the sidebar only on the server's
        // native chrome. Saved pages keep their original typography.
        configuration.userContentController.addUserScript(WKUserScript(source: """
            const root = document.documentElement;
            if (root.classList.contains('archivebox-native-app')) {
                root.style.setProperty('--font-family-primary', '-apple-system, system-ui, sans-serif');
            }
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // Each page keeps the routing boundary of its configured connection.
        let routing = BrowserNavigation(baseURL: baseURL)
        // WKWebView exposes authenticated download and blob completion callbacks;
        // SwiftUI's WebPage currently does not. Keep the surrounding UI in SwiftUI.
        #if os(iOS)
        // Video Grid starts several muted previews together. iPhone otherwise
        // presents a fullscreen player for each one, even with playsinline.
        configuration.allowsInlineMediaPlayback = true
        configuration.applicationNameForUserAgent = "ArchiveBoxNative/iOS"
        routing.configuredOrigin = server
        routing.openNativeBack = { [weak self] in self?.onWebBack?() }
        configuration.userContentController.add(routing, name: "archiveBoxNativeHeader")
        configuration.userContentController.add(routing, name: "archiveBoxNativeSearch")
        // The same Add form can open from the sidebar or from an admin link.
        // Set input traits before focus and handle schemes pasted in mixed case
        // before the server's URL counter reads the textarea.
        configuration.userContentController.addUserScript(WKUserScript(source: #"""
            if (/^\/add\/?$/.test(location.pathname)) {
                // The form is streamed ahead of the plugin settings. Apply the
                // traits as soon as the field arrives, before the first tap.
                const observer = new MutationObserver(() => {
                    const urls = document.querySelector('#add-form textarea[name="url"]');
                    if (!urls) return;
                    observer.disconnect();
                    urls.autocapitalize = 'off';
                    urls.setAttribute('autocorrect', 'off');
                    urls.spellcheck = false;
                    urls.inputMode = 'url';
                    urls.addEventListener('input', event => {
                        if (event.isComposing) return;
                        const normalized = urls.value.replace(/(^|[\s,])https?:\/\//gi, prefix => prefix.toLowerCase());
                        if (normalized === urls.value) return;
                        const {selectionStart, selectionEnd} = urls;
                        urls.value = normalized;
                        urls.setSelectionRange(selectionStart, selectionEnd);
                    }, true);
                });
                // The server switches to a full-screen progress panel after
                // validation. Keep the real form scrollable and show its status
                // on the submit button while WebKit performs the normal POST.
                window.addEventListener('submit', event => {
                    const form = event.target;
                    if (event.defaultPrevented || form.id !== 'add-form') return;
                    const progress = document.getElementById('in-progress');
                    const button = form.querySelector('button#submit');
                    if (!button || !progress || form.style.display !== 'none') return;
                    const label = button.textContent;
                    button.textContent = progress.textContent.trim();
                    button.disabled = true;
                    progress.style.display = 'none';
                    form.style.removeProperty('display');
                    window.addEventListener('pageshow', () => {
                        button.disabled = false;
                        button.textContent = label;
                    }, {once: true});
                });
                observer.observe(document, {childList: true, subtree: true});
                document.addEventListener('DOMContentLoaded', () => observer.disconnect(), {once: true});
            }
            """#, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let webPage = MountedWebView(frame: .zero, configuration: configuration)
        #else
        configuration.applicationNameForUserAgent = "ArchiveBoxNative/macOS"
        // WebKit scrolls the document independently of the AppKit Find bar.
        // Clamp only the top-level viewport so nested lists and replay frames
        // keep their own scrolling and horizontal navigation still works.
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
                document.documentElement.style.overscrollBehaviorY = 'none';
                // Match the Mac compact toolbar's 40pt height. Leave the
                // server's colors, breadcrumbs and wrapping behavior intact.
                if (document.documentElement.classList.contains('archivebox-macos-app')) {
                    const style = document.createElement('style');
                    style.textContent = 'html.archivebox-macos-app #header.archivebox-app-header { min-height: 40px; padding-block: 7px !important; }';
                    document.head.append(style);
                }
                """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        let webPage = WKWebView(frame: .zero, configuration: configuration)
        #endif
        #if os(iOS)
        // The previous screen stays visible until this page commits. UIKit
        // exposes this identity so checks can distinguish shared admin text
        // on that old screen from content on the requested cached page.
        webPage.accessibilityIdentifier = "server-page.\(key)"
        #endif
        webPage.navigationDelegate = routing
        webPage.uiDelegate = routing
        webPage.allowsBackForwardNavigationGestures = true
        #if os(iOS)
        // The native header owns the top inset. Keep the page neutral while
        // WebKit waits for the first document to paint.
        webPage.isOpaque = false
        webPage.backgroundColor = .systemBackground
        webPage.underPageBackgroundColor = .systemBackground
        webPage.scrollView.backgroundColor = .systemBackground
        webPage.scrollView.bounces = false
        webPage.scrollView.contentInsetAdjustmentBehavior = .never
        #endif
        let page = PageSession(webPage, routing: routing, owner: self)
        pages[key] = page
        return page
    }
}

struct ServerWebView: View {
    let url: URL
    let title: String
    let session: PageSession
    var reloadID: UUID? = nil
    @State private var displayedSession: PageSession?

    private struct LoadRequest: Equatable {
        let session: ObjectIdentifier
        let url: URL
        let reloadID: UUID?
    }

    var body: some View {
        EmbeddedWebView(page: (displayedSession ?? session).page)
            .allowsHitTesting(displayedSession == nil || displayedSession === session)
            .overlay {
                if let errorMessage = session.errorMessage {
                    ContentUnavailableView {
                        Label("Couldn’t open \(title)", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Try again") { session.load(url, requestID: reloadID, force: true) }.buttonStyle(.glass)
                    }.background(.background)
                }
            }
            .overlay(alignment: .top) {
                if (session.isLoading || session.navigationLoading) && session.errorMessage == nil {
                    GeometryReader { geometry in
                        Color.red
                            .frame(width: geometry.size.width * max(0.04, session.loadingProgress))
                            .animation(.easeOut(duration: 0.15), value: session.loadingProgress)
                    }
                    .frame(height: 3)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Loading page")
                    .accessibilityIdentifier("webview.loadingProgress")
                }
            }
            #if os(iOS)
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationTitle(title)
            #endif
            #if os(macOS)
            .focusedSceneValue(\.visibleWebPage, displayedSession ?? session)
            #endif
            .onChange(of: session.isLoading ? nil : ObjectIdentifier(session), initial: true) {
                if !session.isLoading && session.errorMessage == nil { displayedSession = session }
            }
            .task(id: LoadRequest(session: ObjectIdentifier(session), url: url, reloadID: reloadID)) {
                session.load(url, requestID: reloadID)
            }
    }

}

// Retain one webview per sidebar destination while SwiftUI manages its layout.
#if os(macOS)
private struct EmbeddedWebView: NSViewRepresentable {
    let page: WKWebView
    func makeNSView(context: Context) -> BrowserScrollView {
        let scrollView = BrowserScrollView()
        // SwiftUI already accounts for the window controls when the sidebar
        // is collapsed. A second AppKit inset leaves a strip above the page.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .none
        return scrollView
    }
    func updateNSView(_ view: BrowserScrollView, context: Context) { view.display(page) }
}
#else
private final class MountedWebView: WKWebView {
    var onMountChange: ((Bool) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onMountChange?(window != nil)
    }
}

private struct EmbeddedWebView: UIViewRepresentable {
    let page: WKWebView
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {
        guard view.subviews.first !== page else { return }
        view.subviews.forEach { $0.removeFromSuperview() }
        page.frame = view.bounds
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page)
    }
}
#endif

#if os(macOS)
private struct VisibleWebPageKey: FocusedValueKey {
    typealias Value = PageSession
}

extension FocusedValues {
    var visibleWebPage: PageSession? {
        get { self[VisibleWebPageKey.self] }
        set { self[VisibleWebPageKey.self] = newValue }
    }
}
#endif
