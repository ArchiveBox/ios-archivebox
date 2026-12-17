import SwiftUI
import ArchiveBoxCore

/// Shared, optional introduction. Installation stays with the existing companion
/// flow or the server's published instructions; this view never changes credentials.
struct SetupGuide: View {
    let connect: () -> Void
    let chooseServer: (URL) -> Void
    @State private var networkGuide = false
    @State private var discovery = false
    let useLocal: () -> Void
    @State private var page: Page = .welcome

    private enum Page { case welcome, choices, ios, android, mac, windows, docker, python }
    private let quickstart = URL(string: "https://github.com/ArchiveBox/ArchiveBox#quickstart")!

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch page {
                        case .welcome: welcome
                        case .choices: choices
                        case .mac: mac
                        case .ios: mobile("iOS", url: "https://app.archivebox.io/")
                        case .android: mobile("Android", url: "https://android.archivebox.io/")
                        case .windows: windows
                        case .docker: docker
                        case .python: python
                        }
                    }
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
                .id(page) // Each guide opens at the top, including after Back.
                .accessibilityIdentifier("setup.content")
                if page != .choices {
                    Divider()
                    VStack(alignment: .center, spacing: 12) {
                        if page == .welcome {
                            Button("Search for nearby servers", systemImage: "wifi") { discovery = true }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("setup.discover")
                            Button("Connect to existing server") { connect() }
                                .accessibilityIdentifier("setup.skip")
                            Button("Set up ArchiveBox") { page = .choices }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("setup.choose")
                        } else {
                            Button("My server is ready — connect") { connect() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("setup.connect")
                        }
                    }
                    .multilineTextAlignment(.center)
                    .controlSize(.large)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.background)
                }
            }
            .navigationTitle("Get started")
            .sheet(isPresented: $networkGuide) { TailscaleGuide(role: .client, connect: chooseServer) }
            .sheet(isPresented: $discovery) { ServerDiscoveryView(select: chooseServer) }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if page != .welcome {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back", systemImage: "chevron.left") {
                            page = page == .choices ? .welcome : .choices
                        }
                        .accessibilityIdentifier("setup.back")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private var welcome: some View {
        Group {
            Image("BrandLogo")
                .resizable().scaledToFit().frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 14)).accessibilityHidden(true)
            heading("Keep the web that matters to you.",
                    "ArchiveBox saves copies of web pages so you can revisit them after the originals change or disappear.")
            Text("Your archive needs a home. An ArchiveBox **server** saves your pages and stores the files. You choose where it runs.")
            archiveDiagram
            Text("This app connects to your server to save links and browse your archive from your devices. You choose where the files live and who can access them.")
                .foregroundStyle(.secondary)
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Where do you want your data to live?")
                .font(.title.bold()).accessibilityAddTraits(.isHeader)
                .padding(.bottom, 8)
            Text("Your **server** is the device that downloads web pages and stores your archive.")
            VStack(alignment: .leading, spacing: 8) {
                Label("On and plugged in most of the time", systemImage: "powerplug")
                Label("Over 2 GB of available RAM, ideally over 4 GB", systemImage: "memorychip")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 4)
            HStack(spacing: 12) {
                #if os(iOS)
                if #available(iOS 27, *) {
                    let pad = UIDevice.current.userInterfaceIdiom == .pad
                    choice(pad ? "This iPad" : "This iPhone", icon: pad ? "ipad" : "iphone", id: "local",
                           badge: "BETA", description: "Save pages here while the app is open.", action: useLocal)
                }
                choice("Remote server", icon: "server.rack", id: "remote",
                       badge: "Recommended", description: "Connect to your Mac or another server.", action: connect)
                #else
                choice("This Mac", icon: "macbook", id: "local",
                       description: "Save pages here with ArchiveBox Server.", action: useLocal)
                choice("Remote server", icon: "server.rack", id: "remote",
                       description: "Find a server nearby or enter its address.", action: connect)
                #endif
            }
            Text("Set up another device")
                .font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.top, 12)
            HStack(spacing: 12) {
                choice("iOS", icon: "iphone", id: "ios") { page = .ios }
                choice("Android", id: "android") { page = .android }
            }
            HStack(spacing: 12) {
                choice("Mac", icon: "macbook", id: "mac") { page = .mac }
                choice("Windows", id: "windows") { page = .windows }
            }
            HStack(spacing: 12) {
                choice("Linux", id: "python") { page = .python }
                choice("Docker", id: "docker") { page = .docker }
            }
        }
    }

    private func mobile(_ platform: String, url: String) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("ArchiveBox for " + platform, "Share links from your phone and browse your archive on the go.")
            Link("Get ArchiveBox for " + platform, destination: URL(string: url)!)
            if platform == "iOS" {
                detail("Save pages on an iPhone or iPad", icon: "iphone",
                       "On iOS or iPadOS 27 or later, choose Set up ArchiveBox, then This iPhone or This iPad. Create an administrator password and choose Download and Start.")
            }
            detail("Connect to your server", icon: "network",
                   "Open Connection Settings and choose your server or enter its address. Choose Get Key to sign in.")
            networkAdvice
        }
    }

    private var windows: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("Keep your archive on Windows", "Run ArchiveBox on your PC and connect your devices with Tailscale.")
            Link("Download ArchiveBox for Windows", destination: URL(string: "https://windows.archivebox.io/")!)
            detail("1. Set up ArchiveBox", icon: "desktopcomputer",
                   "Extract the ZIP, open ArchiveBox.exe and choose Set up on this PC. Create your administrator account.")
            detail("2. Connect your devices", icon: "network",
                   "In Connection Settings, turn on Allow access from users on my Tailscale network. Connect this device to the same network and enter your PC’s Tailscale address.")
            networkAdvice
        }
    }

    private var mac: some View {
        Group {
            heading("Keep your archive on a Mac",
                    "ArchiveBox Server.app does the saving and stores the files. ArchiveBox.app is how you use the archive.")
            Text("Requires an Apple Silicon Mac with macOS 26 or later. No Docker or terminal setup needed.")
                .font(.subheadline).foregroundStyle(.secondary)
            detail("1. Install the server app", icon: "arrow.down.app",
                   "On the Mac that will store your archive, download ArchiveBox Server.app, move it to Applications, and open it.")
            detail("2. Create your account", icon: "person.crop.circle",
                   "Open the server’s Settings from its menu-bar icon and create an administrator account.")
            detail("3. Connect this app", icon: "link",
                   "Return to Connection Settings. Connect to the server, choose Get Key, and paste the API key here. The key lets this app access your archive.")
            #if os(macOS)
            Button("Set up on this Mac", systemImage: "desktopcomputer") { useLocal() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityIdentifier("setup.local")
            Text("This opens Run Server Locally in Connection Settings, where you can download or start the companion.")
                .font(.caption).foregroundStyle(.secondary)
            #else
            ShareLink("Send the Mac setup guide", item: URL(string: "https://app.archivebox.io/#your-server-your-choice")!)
            Text("Open the guide on your Mac to install the companion.")
                .foregroundStyle(.secondary)
            #endif
            detail("Using an iPhone, iPad, or another Mac?", icon: "network",
                   "In ArchiveBox Server’s Settings, choose Connect my devices. Then keep Tailscale connected on your iPhone and choose Find a server here. On the same Wi-Fi, the server’s private address appears automatically. You can also scan the code shown on the Mac.")
            Button("Find my server", systemImage: "magnifyingglass") { discovery = true }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("setup.findMac")
            networkAdvice
            Link("Mac server setup guide", destination: URL(string: "https://app.archivebox.io/#your-server-your-choice")!)
        }
    }

    private var docker: some View {
        Group {
            heading("Install with Docker Compose",
                    "Run these commands in Terminal on the computer that will store your archive. Docker Compose is the README’s recommended container installation and includes the archiving tools.")
            Link("1. Install Docker first ↗", destination: URL(string: "https://docs.docker.com/get-docker/")!)
            Text("2. Create a collection and start the server").font(.headline)
            commands("""
            mkdir -p ~/archivebox/data && cd ~/archivebox
            curl -fsSL 'https://docker-compose.archivebox.io' > docker-compose.yml
            docker compose pull
            docker compose up -d --wait
            """)
            Text("First startup creates the collection automatically. Keep the data folder: it holds your archive.")
                .foregroundStyle(.secondary)
            finishInstallation
            Link("Full README: Docker, NAS, and other install options ↗", destination: quickstart)
        }
    }

    private var python: some View {
        Group {
            heading("Install the Python package",
                    "Use Terminal on a Mac or Linux computer you manage. The README recommends uv to install the package in its own environment; runtime tools are installed separately.")
            Link("1. Install uv first ↗", destination: URL(string: "https://docs.astral.sh/uv/getting-started/installation/")!)
            Text("2. Install ArchiveBox and start the server").font(.headline)
            commands("""
            uv tool install --python 3.13 --prerelease explicit --upgrade 'archivebox>=0.9.0rc0,<0.10'
            mkdir -p ~/archivebox/data && cd ~/archivebox/data
            archivebox init
            archivebox install
            archivebox server 0.0.0.0:5797
            """)
            Text("Already use pip? ArchiveBox is also a Python package on PyPI. Follow the installation guide for supported Python versions and dependencies. Homebrew and Debian options are in the README too.")
                .foregroundStyle(.secondary)
            finishInstallation
            Link("Full README: Python and package managers ↗", destination: quickstart)
        }
    }

    private var finishInstallation: some View {
        Group {
            detail("3. Create your account in the browser", icon: "person.crop.circle",
                   "On that computer, open http://admin.archivebox.localhost:5797/admin/ and follow the web setup to create your first administrator.")
            detail("4. Connect this app", icon: "link",
                   "Use the server address that opens from this device. In Connection Settings, choose Get Key, sign in, create an API key, and paste it into the app.")
            networkAdvice
        }
    }

    private var networkAdvice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Connecting from another device", systemImage: "wifi").font(.headline)
            Text("Keep the server computer awake and reachable. A localhost address only works on the computer running the server. On your iPhone or another computer, use its network or VPN address instead; network setup may be needed first.")
            Button("Tailscale & network guide", systemImage: "network.badge.shield.half.filled") { networkGuide = true }
                .accessibilityIdentifier("network.guide")
        }
        .font(.subheadline)
        .padding().frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var archiveDiagram: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                diagramNode("Link", caption: "Share", icon: "link", color: .blue)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                diagramNode("Server", caption: "Save a copy", icon: "externaldrive.fill", color: .orange)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                diagramNode("Archive", caption: "Read", icon: "books.vertical.fill", color: .teal)
            }
            VStack(spacing: 12) {
                diagramNode("Link", caption: "Share", icon: "link", color: .blue)
                Image(systemName: "arrow.down").foregroundStyle(.secondary)
                diagramNode("Server", caption: "Save a copy", icon: "externaldrive.fill", color: .orange)
                Image(systemName: "arrow.down").foregroundStyle(.secondary)
                diagramNode("Archive", caption: "Read", icon: "books.vertical.fill", color: .teal)
            }
        }
        .padding(20).frame(maxWidth: .infinity)
        .background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("How it works: share a link, your server saves a copy, then open your archive in this app.")
    }

    private func diagramNode(_ title: String, caption: String, icon: String, color: Color) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2)
                .foregroundStyle(color).frame(width: 52, height: 52)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            Text(title).font(.subheadline.bold())
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func heading(_ title: String, _ description: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Text(description).font(.body).foregroundStyle(.secondary)
        }
    }

    private func detail(_ title: String, icon: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(description).foregroundStyle(.secondary)
            }
        }
    }

    private func choice(_ title: String, icon: String? = nil, id: String, badge: String? = nil, description: String? = nil,
                        action: @escaping () -> Void) -> some View {
        let primary = description != nil
        return Button(action: action) {
            VStack(spacing: 8) {
                Group {
                    if let icon { Image(systemName: icon).resizable() }
                    else { Image(title).resizable() }
                }
                .scaledToFit().frame(width: primary ? 46 : 32, height: primary ? 38 : 25)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
                Text(title).font(primary ? .headline : .subheadline.weight(.semibold))
                if let badge {
                    Text(badge).font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                }
                if let description {
                    Text(description).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, primary ? 12 : 6)
            .padding(.vertical, primary ? 18 : 12)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.accentColor.opacity(primary ? 0.09 : 0.04), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor.opacity(primary ? 0.25 : 0.14)))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("setup.\(id)")
    }

    private func commands(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal) {
                Text(text).font(.callout.monospaced()).textSelection(.enabled).fixedSize()
            }
            Button("Copy commands", systemImage: "doc.on.doc") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #else
                UIPasteboard.general.string = text
                #endif
            }
        }
        .padding().background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}
