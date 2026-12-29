import ArchiveBoxCore
import SwiftUI
import WebKit

struct ShareView: View {
    let share: ShareModel
    let finish: () -> Void
    @State private var confirmingRemoval = false
    @FocusState private var editingTags: Bool

    var body: some View {
        @Bindable var model = share.current
        NavigationStack {
            Group {
                switch model.state {
                case .loading:
                    ProgressView("Reading shared link…")
                case .removed:
                    ContentUnavailableView {
                        Label("Removed from server", systemImage: "trash.circle")
                    } description: {
                        Text("This share was cancelled and removed. Previous captures were kept.")
                    } actions: {
                        if share.servers.count > 1 { serverPicker }
                        Button("Save again") { Task { await model.saveAgain() } }
                        Button("Done", action: finish).buttonStyle(.glassProminent)
                    }
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Couldn’t save link", systemImage: "exclamationmark.circle")
                    } description: { Text(message) } actions: {
                        if !share.servers.isEmpty { serverPicker }
                        if model.replacementPending { Button("Try again") { Task { await model.submitReplacement() } } }
                        Button("Close", action: finish).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                    }
                case .ready, .sending, .sent:
                    // A Form turns a single chip into a full-row accessibility target,
                    // leaving its reported hit area outside the chip. Cards keep each
                    // tag's visible and accessible button bounds together.
                    GeometryReader { geometry in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                VStack(alignment: .leading, spacing: 12) {
                                    if model.isRemoving {
                                        ProgressView("Cancelling and removing from server…")
                                    } else if case .sent = model.state {
                                        Label("Submitted to ArchiveBox Server", systemImage: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                            .accessibilityIdentifier("shareAccepted")
                                    } else {
                                        ProgressView("Submitting to ArchiveBox Server…")
                                    }
                                    ForEach(model.urls, id: \.absoluteString) { url in
                                        HStack(alignment: .top) {
                                            Image(systemName: "globe")
                                                .frame(width: 20, height: 20).accessibilityHidden(true)
                                            Text("URL: \(url.absoluteString)").lineLimit(3).textSelection(.enabled)
                                        }
                                    }
                                    serverPicker
                                }
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                ShareOptions(model: model).id(model.configuration?.id)
                                if let error = model.removalError {
                                    Label("Removal wasn’t confirmed", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                    Text(error).font(.caption)
                                    Button("Retry removal", role: .destructive) { confirmingRemoval = true }
                                }
                                Spacer(minLength: 0)
                                    .frame(maxWidth: .infinity)
                                    .overlay {
                                        GeometryReader { space in
                                            Image("BrandLogo")
                                                .resizable().scaledToFit()
                                                .frame(width: min(space.size.width, 180), height: min(space.size.height, 180))
                                                .clipShape(RoundedRectangle(cornerRadius: 24))
                                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                Divider()
                                GroupBox {
                                    VStack(alignment: .leading, spacing: 12) {
                                        // Wrap between badges, keeping each tag at its natural
                                        // width unless it exceeds the whole available row.
                                        if !model.tags.isEmpty {
                                            TagFlow {
                                                ForEach(model.tags, id: \.self) { tag in
                                                    Button { model.removeTag(tag) } label: {
                                                        HStack {
                                                            Text(tag).lineLimit(1).truncationMode(.tail)
                                                            Image(systemName: "xmark").font(.caption)
                                                        }
                                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel("Remove tag \(tag)")
                                                }
                                            }
                                        }
                                        HStack {
                                            TextField("Add tags, separated by commas", text: $model.tagDraft)
                                                .focused($editingTags)
                                                .onSubmit { model.addTags(); editingTags = false }
                                                .accessibilityIdentifier("shareTagInput")
                                            #if os(iOS)
                                                .textInputAutocapitalization(.never)
                                            #endif
                                                .autocorrectionDisabled()
                                            Button { model.addTags(); editingTags = false } label: {
                                                Image(systemName: "plus")
                                            }
                                            .buttonStyle(.glass)
                                            .accessibilityLabel("Add tags")
                                            .disabled(ArchiveTags.normalize([model.tagDraft]).isEmpty)
                                        }
                                        let suggested = model.suggestedTags
                                        if !suggested.isEmpty {
                                            TagFlow {
                                                ForEach(suggested, id: \.self) { tag in
                                                    Button { model.addTags(suggestion: tag); editingTags = false } label: {
                                                        Label(tag, systemImage: "plus").lineLimit(1).truncationMode(.tail)
                                                            .padding(.horizontal, 10).padding(.vertical, 8)
                                                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel("Add suggested tag \(tag)")
                                                }
                                            }
                                        }
                                        if model.isSavingTags {
                                            ProgressView("Saving tags…")
                                        } else if let error = model.tagError {
                                            Label("Link saved; tags weren’t saved.", systemImage: "exclamationmark.triangle")
                                                .foregroundStyle(.orange)
                                            Text(error).font(.caption)
                                            Button("Retry tags") { model.saveTags() }
                                            Button("Close without saving tags", action: finish)
                                        } else if case .sent = model.state, !model.tags.isEmpty {
                                            Label("Tags saved", systemImage: "checkmark")
                                                .font(.caption).foregroundStyle(.secondary)
                                                .accessibilityIdentifier("shareTagsSaved")
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                } label: {
                                    Label("Add Tags", systemImage: "tag")
                                }
                                .disabled(model.isRemoving || model.isUpdating || model.isSendingTask)
                            }
                            .padding()
                            // Fill short sheets so tagging stays near the thumb; longer
                            // content and the keyboard still get a normal scroll view.
                            .frame(minHeight: geometry.size.height, alignment: .top)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                }
            }
            .navigationTitle("ArchiveBox")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                switch model.state {
                case .loading:
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: finish) }
                case .ready, .sending, .sent:
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .destructive) { confirmingRemoval = true } label: {
                            Label("Remove", systemImage: "trash")
                        }
                        .accessibilityLabel("Remove from server")
                        .disabled(model.isRemoving || model.isUpdating || model.isSendingTask)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { Task { if await model.finish() { finish() } } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.busy)
                    }
                default: ToolbarItem(placement: .confirmationAction) { EmptyView() }
                }
            }
            .confirmationDialog("Remove this share from your server?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("Remove from server", role: .destructive) { Task { await model.removeSubmission() } }
                // Popovers omit role.cancel actions; keep an explicit choice on iPad
                // and in extension hosts that present this dialog as a popover.
                Button("Keep it") { confirmingRemoval = false }
            } message: {
                Text("Stops this crawl and removes the links submitted by this share. Previous captures of the same URLs are kept.")
            }
            .interactiveDismissDisabled(model.busy || !model.agentPrompt.isEmpty || !model.tagDraft.isEmpty || model.tagError != nil)
        }
        .tint(Color("AccentColor"))
    }

    private var serverPicker: some View {
        let model = share.current
        let label = model.configuration.map { "Server: \($0.menuLabel(in: share.servers))" } ?? "Choose server"
        // Keep the port visible on narrow menus. Include the scheme when it
        // distinguishes HTTP and HTTPS connections.
        let showScheme = Set(share.servers.map { $0.server.scheme }).count > 1
        return Menu {
            ForEach(share.servers) { server in
                Button {
                    Task {
                        do { try await share.selectServer(server) }
                        catch { share.current.optionsError = error.localizedDescription }
                    }
                } label: {
                    Label(server.isLocalhost || showScheme ? server.menuLabel(in: share.servers) : server.shortestAddress.formatted(.url.scheme(.never).host(.always).port(.always)),
                          systemImage: server.id == model.configuration?.id ? "checkmark.circle.fill" : "server.rack")
                }
                .accessibilityLabel(server.menuLabel(in: share.servers))
            }
        } label: {
            HStack(spacing: 6) {
                Label(label, systemImage: "server.rack").lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption)
            }
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(label)
        .accessibilityIdentifier("shareServer")
        .disabled(model.busy)
    }
}

private struct ShareOptions: View {
    @Bindable var model: ShareSubmission
    @State private var showPrompt = false
    @State private var personaMenu = false
    @State private var pendingMode: Bool?

    private var selected: String? { pendingMode == nil ? model.persona : nil }
    private var privateMode: Bool { pendingMode ?? !ServerPersona.anonymous(model.persona) }
    private var profile: ServerPersona? { model.personas.first { $0.name == selected } }
    private var status: Color {
        guard !model.isUpdating, privateMode, let count = profile?.site_cookie_count else { return .clear }
        if count == 0 { return .red }
        return profile?.syncAge == nil ? .clear : .green
    }

    private var personaPicker: some View {
        Button { personaMenu = true } label: {
            HStack(spacing: 5) {
                if model.isUpdating { ProgressView().controlSize(.small) }
                else { Image(systemName: "person.crop.circle") }
                Text(selected ?? "Choose persona").lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.caption)
            }
            .frame(maxWidth: .infinity)
        }
        .background(status.opacity(0.12), in: Capsule())
        .overlay(Capsule().stroke(status.opacity(0.6)))
        .accessibilityLabel("Persona: \(selected ?? "Choose persona")")
        .accessibilityIdentifier("sharePersona")
        .popover(isPresented: $personaMenu) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button {
                        // Turning off login must stop the private capture immediately.
                        // Turning it on cannot choose which account the user intends.
                        if privateMode {
                            pendingMode = nil
                            Task { await model.update(depth: model.depth, persona: model.defaultAnonymous, reselect: true) }
                        } else {
                            pendingMode = true
                        }
                    } label: {
                        Label("Sync site cookies", systemImage: privateMode ? "checkmark.square.fill" : "square")
                    }
                    .accessibilityValue(privateMode ? "Checked" : "Unchecked")
                    Spacer()
                    if let age = profile?.syncAge {
                        Text(age).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 44)
                Divider()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.choices.filter { ServerPersona.anonymous($0) != privateMode }, id: \.self) { name in
                            Button {
                                personaMenu = false
                                let reselect = pendingMode != nil
                                pendingMode = nil
                                Task { await model.update(depth: model.depth, persona: name, reselect: reselect) }
                            } label: {
                                HStack {
                                    Text(name).fontWeight(name == selected ? .semibold : .regular)
                                    if name == model.defaultAnonymous {
                                        Text("(Default)").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let count = model.personas.first(where: { $0.name == name })?.site_cookie_count, count > 0 {
                                        Text(count == 1 ? "1 cookie" : "\(count) cookies").font(.caption.monospacedDigit())
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                                    }
                                    Image(systemName: "checkmark").opacity(name == selected ? 1 : 0)
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(name)
                            .accessibilityAddTraits(name == selected ? .isSelected : [])
                        }
                    }
                }.frame(height: CGFloat(min(5, model.choices.filter { ServerPersona.anonymous($0) != privateMode }.count)) * 44)
            }
            .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6).frame(width: 300)
            .disabled(model.changingCapture)
            .presentationCompactAdaptation(.popover)
        }
    }
    @State private var selectedURL: URL?
    @State private var pageURL: URL?
    @FocusState private var editingPrompt: Bool

    private let depths = [
        "Depth 0: just this page", "Depth 1: linked pages within", "Depth 2: links two hops out",
        "Depth 3: links three hops out", "Depth 4: maximum allowed",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Crawl", selection: Binding(get: { model.depth }, set: { value in
                        Task { await model.update(depth: value, persona: model.persona) }
                    })) {
                        ForEach(depths.indices, id: \.self) { depth in Text(depths[depth]).tag(depth) }
                    }
                    Divider()
                    // Safari can supply both a canonical URL and the shared link.
                    // Offer each origin only once, even when their paths differ.
                    let sites = SharedLinks.unique(model.urls.compactMap {
                        URL(string: "/", relativeTo: $0)?.absoluteURL
                    })
                    if sites.count == 1, let url = sites.first {
                        Button("Crawl entire domain", systemImage: "globe") { openDomain(url) }
                    } else {
                        Menu("Crawl entire domain", systemImage: "globe") {
                            ForEach(sites, id: \.self) { url in
                                Button(url.absoluteString) { openDomain(url) }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("Crawl: \(model.depth)")
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .accessibilityIdentifier("shareCrawl")
                .fixedSize()
                personaPicker
                Button {
                    if let session = model.agentSession { pageURL = session }
                    else { showPrompt.toggle(); editingPrompt = showPrompt }
                } label: {
                    if model.isSendingTask {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: model.agentSession == nil ? "sparkles" : "checkmark")
                    }
                }
                .accessibilityLabel(model.agentSession == nil ? "Ask AI about this capture" : "AI task submitted — open session")
                .accessibilityIdentifier("shareAgent")
                .fixedSize()
            }
            .buttonStyle(.glass)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .disabled(model.changingCapture)
            if let error = model.optionsError { Text(error).foregroundStyle(.red) }
            if let error = model.personaError { Text("Unable to load personas: \(error)").foregroundStyle(.red) }
            if showPrompt {
                Text("What should AI do with this capture?").fontWeight(.medium)
                if model.urls.count > 1 {
                    Picker("URL", selection: $selectedURL) {
                        ForEach(model.urls, id: \.self) { url in Text(url.absoluteString).tag(Optional(url)) }
                    }
                    .disabled(model.busy)
                    .onAppear { selectedURL = selectedURL ?? model.urls.first }
                }
                HStack {
                    TextField("Archive this whole site...", text: $model.agentPrompt)
                        .textFieldStyle(.roundedBorder)
                        .focused($editingPrompt)
                        .submitLabel(.send)
                        .onSubmit(sendTask)
                        .accessibilityIdentifier("shareAgentPrompt")
                    Button("Send", action: sendTask)
                        .buttonStyle(.glassProminent)
                        .disabled(model.agentPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(model.busy)
                if let error = model.agentError { Text(error).foregroundStyle(.red) }
            }
        }
        .font(.callout)
        .sheet(isPresented: Binding(get: { pageURL != nil }, set: { if !$0 { pageURL = nil } })) {
            if let pageURL, let configuration = model.configuration {
                SharePage(url: pageURL, configuration: configuration)
            }
        }
    }

    private func openDomain(_ url: URL) {
        guard let server = model.configuration?.server else { return }
        pageURL = ServerAddress.domainCrawlURL(server: server, page: url, persona: model.persona)
    }

    private func sendTask() {
        guard let url = selectedURL ?? model.urls.first,
              !model.agentPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            await model.sendTask(for: url)
            if model.agentSession != nil { showPrompt = false }
        }
    }
}

// A share extension has no browser tabs. Keep the server form and the
// submitted session available here using the app's in-memory authentication.
private struct SharePage: View {
    let url: URL
    let configuration: ServerConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var page: WebPage?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let errorMessage { Text(errorMessage) }
                else if let page { WebView(page) }
                else { ProgressView() }
            }
            .navigationTitle(url.path == "/add" ? "Add URLs" : "AI Agent")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 460)
        #endif
        .task {
            do {
                let auth = BrowserAuthentication()
                let destination = try await ArchiveBoxClient().resolve(configuration)
                try await auth.authenticate(server: destination.server, token: destination.token)
                var settings = WebPage.Configuration()
                settings.websiteDataStore = auth.dataStore
                let browser = WebPage(configuration: settings)
                page = browser
                // A different saved address can win while the sheet opens.
                // Keep the selected crawl or session, but use the origin we authenticated.
                var target = url
                if destination.addresses.count > 1,
                   let origin = try? ServerAddress.normalize(url.absoluteString),
                   destination.addresses.contains(origin),
                   var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    parts.scheme = destination.server.scheme
                    parts.host = destination.server.host
                    parts.port = destination.server.port
                    guard let resolved = parts.url else { throw URLError(.badURL) }
                    target = resolved
                }
                for try await _ in browser.load(auth.authenticatedPageURL(target)) {}
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

private struct TagFlow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
    }

    // Measurement and placement use the same wrapping rule so Dynamic Type and
    // long single tags cannot disagree about row heights or overflow the sheet.
    private func arrange(_ subviews: Subviews, width: CGFloat, origin: CGPoint? = nil) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for view in subviews {
            let proposed = ProposedViewSize(width: min(view.sizeThatFits(.unspecified).width, width), height: nil)
            let size = view.sizeThatFits(proposed)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + 8
                rowHeight = 0
            }
            if let origin { view.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading, proposal: proposed) }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + 8
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width.isFinite ? width : usedWidth, height: y + rowHeight)
    }
}
