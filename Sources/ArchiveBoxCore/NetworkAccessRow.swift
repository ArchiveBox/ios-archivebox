import SwiftUI

public struct NetworkAccessRow: View {
    let interfaces: [ServerInterface]
    @Binding var any: Bool
    @Binding var lan: Bool
    @Binding var tailnet: Bool
    @Binding var custom: String?
    let showGuide: () -> Void

    public init(interfaces: [ServerInterface], any: Binding<Bool>, lan: Binding<Bool>, tailnet: Binding<Bool>,
                custom: Binding<String?>, showGuide: @escaping () -> Void) {
        self.interfaces = interfaces
        _any = any
        _lan = lan
        _tailnet = tailnet
        _custom = custom
        self.showGuide = showGuide
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose which networks can connect to this device’s archive.")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 9) {
                let connected = interfaces.contains(where: \.tailnet)
                check("Any", $any)
                    .accessibilityIdentifier("network.allowAny")
                check("Tailnet", connected ? specific($tailnet) : .constant(false))
                    .disabled(!connected)
                    .accessibilityIdentifier("network.allowTailnet")
                if interfaces.contains(where: \.lan) {
                    check("LAN", specific($lan)).accessibilityIdentifier("network.allowLAN")
                }
                check("Custom", specific(Binding(get: { custom != nil }, set: { custom = $0 ? "" : nil })))
                    .accessibilityIdentifier("network.allowCustom")
                if !connected {
                    Button(action: showGuide) { Image(systemName: "book") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Tailscale setup guide")
                        .accessibilityIdentifier("network.guide")
                        .help("Tailscale setup guide")
                }
            }
            if !any && custom != nil {
                TextField("Comma-separated IPv4 or IPv6",
                          text: Binding(get: { custom ?? "" }, set: { custom = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("network.addresses")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
            }
        }
    }

    // Turning Any off restores the earlier subset. Choosing an interface
    // directly while Any is active starts a fresh subset with just that one.
    private func specific(_ selection: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { !any && selection.wrappedValue }, set: { selected in
            if any {
                any = false
                lan = false
                tailnet = false
                custom = nil
            }
            selection.wrappedValue = selected
        })
    }

    private func check(_ label: String, _ value: Binding<Bool>) -> some View {
        #if os(macOS)
        Toggle(label, isOn: value).toggleStyle(.checkbox)
        #else
        // Native switch and pill styles truncate the labels in a phone form.
        Button {
            value.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: value.wrappedValue ? "checkmark.square.fill" : "square")
                Text(label)
            }.frame(minHeight: 36)
        }
        .buttonStyle(.borderless)
        .font(.subheadline)
        .lineLimit(1).minimumScaleFactor(0.8)
        .accessibilityAddTraits(value.wrappedValue ? .isSelected : [])
        #endif
    }
}
