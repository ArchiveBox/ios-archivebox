import SwiftUI
import ArchiveBoxCore

struct SidebarSummary: View {
    let settings: SettingsModel
    let authentication: BrowserAuthentication
    let sidebarVisible: Bool
    var compactHome = false
    let openActivity: () -> Void
    @State private var hoveringActivity = false
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    #endif
    @State private var appeared = false
    private var progress: SidebarProgress? { settings.sidebarStatus?.progress }
    private var latency: Int? { settings.sidebarStatus?.latency }
    private var connected: Bool? { failure != nil || !settings.serverReachable ? false : settings.sidebarStatus != nil ? true : initialConnection }
    @State private var initialConnection: Bool?
    @State private var failure: String?
    @State private var loginKey = ""
    @State private var lastRequest = Date.distantPast

    #if os(macOS)
    // Anchor each rule to its row so the lines follow the optional crawl
    // and stay between the labels when the text size changes.
    private var rule: some View {
        Color.blue.opacity(0.22)
            .frame(height: 0.5)
            .padding(.horizontal, -12)
            .offset(y: 3)
    }
    #endif

    private var credentials: String {
        "\(settings.verifiedServer?.absoluteString ?? "")\n\(settings.verifiedToken ?? "")"
    }
    private var polling: Bool {
        #if os(macOS)
        appeared && sidebarVisible && scenePhase == .active && controlActiveState != .inactive
        #else
        appeared && sidebarVisible && scenePhase == .active
        #endif
    }

    var body: some View {
        Button(action: openActivity) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle").frame(width: 16, alignment: .leading)
                    Text(progress.map { "\($0.crawls_active) active crawls" } ?? "Activity unavailable")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .foregroundStyle(hoveringActivity ? Color.accentColor : Color.primary)
                #if os(macOS)
                .background(alignment: .bottom) { rule }
                #endif
                if let crawl = progress?.active_crawls.sorted(by: {
                    if ($0.status == "started") != ($1.status == "started") { return $0.status == "started" }
                    return ($0.started ?? "") > ($1.started ?? "")
                }).first {
                    Text(crawl.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).padding(.leading, 22)
                        #if os(macOS)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(alignment: .bottom) { rule }
                        #endif
                }
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive").frame(width: 16, alignment: .leading)
                    Text(progress?.collection.map {
                        "\($0.snapshots) snapshots · \(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file))"
                    } ?? " ")
                }
                // Keep the line's measured height while the first sample loads.
                .opacity(progress?.collection == nil ? 0 : 1)
                .accessibilityHidden(progress?.collection == nil)
                #if os(macOS)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .bottom) { rule }
                #endif
                #if os(iOS)
                phoneConnection
                #else
                HStack(spacing: 6) {
                    Circle().fill(connected == nil ? Color.secondary : connected == true ? .green : .red).frame(width: 7, height: 7).padding(.leading, 3).frame(width: 16, alignment: .leading)
                    Text(connected == nil ? "Not checked" : connected == true ? "Connected" : "Unavailable")
                    Spacer(minLength: 0)
                    if let latency { Text("\(latency) ms").foregroundStyle(.secondary) }
                }
                #endif
            }
            .font(.caption).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, compactHome ? 8 : 12)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine).accessibilityIdentifier("sidebar.summary")
        }
        .buttonStyle(.plain)
        .disabled(settings.verifiedServer == nil)
        #if os(iOS)
        // Keep the backdrop opaque when the button's disabled style dims its label.
        .background {
            if compactHome {
                RoundedRectangle(cornerRadius: 12).fill(Color("SidebarStatusBackground"))
            }
        }
        #else
        // Draw the fold into the paper so it stays clear of the latency label
        // and the entire note remains one accessible Activity button.
        .background {
            Canvas { context, size in
                let edge = CGPoint(x: size.width, y: size.height - 10)
                let bottom = CGPoint(x: size.width - 10, y: size.height)
                var paper = Path()
                paper.addLines([.zero, CGPoint(x: size.width, y: 0), edge, bottom, CGPoint(x: 0, y: size.height)])
                context.fill(paper, with: .linearGradient(
                    Gradient(colors: [Color(red: 1, green: 0.95, blue: 0.74), Color(red: 1, green: 0.98, blue: 0.87)]),
                    startPoint: .zero, endPoint: bottom))
                context.fill(Path(CGRect(x: 28, y: 0, width: 1, height: size.height)),
                             with: .color(.red.opacity(0.25)))
                var fold = Path()
                fold.addLines([edge, CGPoint(x: bottom.x, y: edge.y), bottom])
                context.fill(fold, with: .color(Color(red: 0.9, green: 0.8, blue: 0.54)))
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .shadow(color: .brown.opacity(0.2), radius: 2, y: 1)
        }
        .environment(\.colorScheme, .light)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        #endif
        .onHover { hoveringActivity = $0 }
        .help(failure ?? "Open live progress. Updates every five seconds while this sidebar is active. Collection size is based on stored archive files.")
        .accessibilityHint("Open live progress")
        .accessibilityIdentifier("sidebar.openActivity")
        .onAppear { appeared = true }.onDisappear { appeared = false }
        .task(id: "\(polling)-\(credentials)") {
            if loginKey != credentials {
                initialConnection = nil; failure = nil
                loginKey = credentials
                lastRequest = .distantPast
            }
            guard polling, let server = settings.verifiedServer,
                  let token = settings.verifiedToken else { return }
            let requestedCredentials = credentials
            // A single cancellable loop avoids overlapping requests. Keep the last
            // request time across focus changes so toggling windows cannot burst-poll.
            while !Task.isCancelled {
                do {
                    let delay = max(0, 5 - Date().timeIntervalSince(lastRequest))
                    if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                    try Task.checkCancellation()
                    guard credentials == requestedCredentials else { return }
                    lastRequest = Date()
                    // Use the same in-memory session as the embedded pages, bound
                    // to this verified server/key pair. Credentials never follow redirects.
                    let start = ContinuousClock.now
                    let value = try await authentication.sidebarProgress(server: server, token: token)
                    try Task.checkCancellation()
                    guard credentials == requestedCredentials else { return }
                    let elapsed = start.duration(to: .now).components
                    settings.recordSidebarProgress(
                        value, latency: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000),
                        server: server, token: token
                    )
                    initialConnection = true; failure = nil
                } catch {
                    // Losing focus can suspend networking before task cancellation
                    // arrives. Keep the last valid sample until an active refresh succeeds.
                    guard !Task.isCancelled, polling, credentials == requestedCredentials else { return }
                    initialConnection = false
                    failure = settings.sidebarStatus == nil ? error.localizedDescription
                        : "Showing the last successful status. Refresh failed: \(error.localizedDescription)"
                    // Back off after an error. Successful polls are already spaced
                    // from lastRequest, including time spent waiting for the server.
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
        }
    }

    #if os(iOS)
    private var phoneConnection: some View {
        let configured = !settings.serverText.isEmpty
        let checking = configured && settings.busy && settings.sidebarStatus == nil
        let online = connected == true
        // A reachable server can deny collection status (e.g. non-staff keys).
        // Keep this separate from losing the connection itself.
        let offline = !checking && !settings.serverReachable && (settings.verifiedServer != nil || settings.serverError != nil)
        let unavailable = settings.serverReachable && connected == false
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                phoneConnectionLabel(online: online, offline: offline, checking: checking, unavailable: unavailable)
                Spacer(minLength: 4)
                phoneConnectionDetail(offline: offline, online: online)
            }
            VStack(alignment: .leading, spacing: 4) {
                phoneConnectionLabel(online: online, offline: offline, checking: checking, unavailable: unavailable)
                phoneConnectionDetail(offline: offline, online: online)
                    .padding(.leading, 22)
            }
        }
    }

    private func phoneConnectionLabel(online: Bool, offline: Bool, checking: Bool, unavailable: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(online ? Color.green : offline ? .red : .secondary)
                .frame(width: 7, height: 7)
                .padding(.leading, 3).frame(width: 16, alignment: .leading)
            Text(online ? "Connected" : offline ? "Offline" : checking ? "Connecting…" : unavailable ? "Status unavailable" : "Not checked")
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder private func phoneConnectionDetail(offline: Bool, online: Bool) -> some View {
        if offline {
            if let refreshedAt = settings.sidebarStatus?.refreshedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int(context.date.timeIntervalSince(refreshedAt)))
                    Text("Last refreshed \(seconds)s ago")
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("sidebar.lastRefreshed")
            } else {
                Text("Not refreshed yet").foregroundStyle(.secondary)
            }
        } else if online, let latency {
            Text("\(latency) ms").foregroundStyle(.secondary)
        }
    }
    #endif

}
