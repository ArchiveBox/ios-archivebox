#if os(macOS)
import SwiftUI
import AppKit
import ArchiveBoxCore

struct LocalServerSection: View {
    @Bindable var model: SettingsModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let helper = model.localServer
        let app = helper.installedApp
        let ready = model.serverReachable && model.verifiedServer != nil
        let signedIn = ready && model.verifiedToken != nil
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label(signedIn ? "Your archive is on this Mac" : "Keep your archive on this Mac",
                      systemImage: signedIn ? "checkmark.circle.fill" : "internaldrive")
                    .font(.headline)
                if helper.busy {
                    Text(helper.message)
                    StartupProgressView(progress: helper.progress)
                    Button("Cancel") { helper.cancel() }
                } else if model.busy {
                    Text(ready ? "Signing in…" : "Checking for your archive…")
                    StartupProgressView()
                } else if ready {
                    if signedIn {
                        Text("Pages you save are stored on this Mac.")
                    } else {
                        Text("Sign in to open your saved pages and add new ones.")
                        // The signed-in Library supplies the same login as other
                        // admin pages and takes the user straight to their pages.
                        Button("Sign In") { model.openAdmin(model.adminURL?.appending(path: "core/snapshot/")) }
                            .buttonStyle(.borderedProminent)
                    }
                    if let app {
                        if !signedIn {
                            Text("First time here? Create an administrator account in ArchiveBox Server, then come back to sign in.")
                                .foregroundStyle(.secondary)
                        }
                        Button(signedIn ? "Allow access from other devices" : "Open ArchiveBox Server Settings", systemImage: signedIn ? "network" : "gearshape") {
                            NSWorkspace.shared.open(app)
                        }
                        if signedIn {
                            Text("To save pages from your phone to this Mac, choose Network access in ArchiveBox Server settings.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("A helper app called ArchiveBox Server saves your pages in the background, even when you close ArchiveBox.")
                    if app != nil {
                        Button(model.tokenText.isEmpty ? "Set Up on This Mac" : "Open Archive", systemImage: "archivebox") { helper.launch(settings: model) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        #if !DIRECT_DOWNLOAD
                        Text("Open the download, move ArchiveBox Server to Applications, then return here.")
                            .foregroundStyle(.secondary)
                        #endif
                        Button(helper.downloadRequired ? "Download Again…" : "Download Helper App…",
                               systemImage: "arrow.down.app") { helper.launch(settings: model) }
                            .buttonStyle(.borderedProminent)
                    }
                    if let error = helper.error {
                        Text(error).foregroundStyle(.red)
                        if let app {
                            Button("Open ArchiveBox Server Settings") { NSWorkspace.shared.open(app) }
                        }
                    }
                }
            }
            .controlSize(.large)
            .buttonBorderShape(.roundedRectangle(radius: 6))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 6)
        }
        // A browser download can be installed or opened while we're in the background.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, helper.downloadRequired, !helper.busy, !model.busy, !ready {
                model.scheduleValidation(debounce: false)
            }
        }
    }
}
#endif
