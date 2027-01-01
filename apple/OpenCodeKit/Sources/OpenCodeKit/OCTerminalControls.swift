import SwiftUI

enum OCTerminalMetrics {
    #if os(iOS)
    static let control: CGFloat = 44
    #else
    static let control: CGFloat = 32
    #endif
}

struct OCTerminalMenuStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            #if os(macOS)
            .menuStyle(.button)
            #endif
            .menuIndicator(.hidden)
            .fixedSize()
    }
}

struct OCTerminalDot: View {
    let session: OCTerminalSession
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Circle()
            .fill(session.isRunning ? palette.ok : palette.faint)
            .opacity(session.isRunning && session.state != .live && session.viewer != nil ? 0.45 : 1)
            .frame(width: 8, height: 8)
            .accessibilityLabel(session.state == .unconfirmed ? "Unknown" : session.isRunning ? "Running" : "Ended")
    }
}

struct OCTerminalAction: View {
    let title: LocalizedStringKey
    let icon: String
    let prominent: Bool
    let expand: Bool
    let run: () -> Void
    @Environment(\.duetPalette) private var palette

    init(_ title: LocalizedStringKey, icon: String, prominent: Bool, expand: Bool, run: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.prominent = prominent
        self.expand = expand
        self.run = run
    }

    var body: some View {
        Button(action: run) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(prominent ? palette.primaryButtonForeground : palette.ink)
                .padding(.horizontal, 16)
                .frame(maxWidth: expand ? .infinity : nil, minHeight: 44)
                .background(prominent ? palette.primaryButtonBackground : palette.subtle, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct OCTerminalSSHForm: View {
    let server: String
    let connect: (OCPty.SSHDestination) -> Void
    @State private var host: String
    @State private var user: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @FocusState private var focused: Bool

    init(destination: OCPty.SSHDestination?, server: String, connect: @escaping (OCPty.SSHDestination) -> Void) {
        self.server = server
        self.connect = connect
        _host = State(initialValue: destination?.host ?? "")
        _user = State(initialValue: destination?.user ?? "")
    }

    private var destination: OCPty.SSHDestination? { .init(host: host, user: user) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field("Host alias", text: $host).focused($focused)
                        .accessibilityIdentifier("opencode.terminal.ssh-host")
                    field("User name (optional)", text: $user)
                        .accessibilityIdentifier("opencode.terminal.ssh-user")
                } footer: {
                    if !host.isEmpty, destination == nil {
                        Text("Use a host alias and user name without spaces or symbols.").foregroundStyle(palette.warn)
                    } else {
                        Text("Connects from \(server) with its own SSH settings and keys.")
                    }
                }
            }
            .ocForm()
            .navigationTitle("Connect with SSH")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: submit).disabled(destination == nil)
                        .accessibilityIdentifier("opencode.terminal.ssh-connect")
                }
            }
            .onAppear { focused = host.isEmpty }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 380, minHeight: 240)
        #endif
    }

    private func submit() {
        guard let destination else { return }
        dismiss()
        connect(destination)
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        TextField(label, text: text)
            .monospaced()
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .onSubmit(submit)
    }
}

#if os(iOS)
/// Keys that the software keyboard doesn't have.
struct OCTerminalKeys: View {
    let session: OCTerminalSession
    var showsReturn = false
    @Environment(\.duetPalette) private var palette

    static func canToggleKeyboard(state: OCTerminalSession.State, inputFocused: Bool) -> Bool {
        state == .live || inputFocused
    }

    var body: some View {
        let display = session.display
        HStack(spacing: 2) {
            ScrollView(.horizontal) {
                HStack(spacing: 1) {
                    key("esc", "Escape") { display.press(.escape) }
                    key("tab", "Tab") { display.press(.tab) }
                    control
                    arrow("arrow.up", "Up arrow", .up)
                    arrow("arrow.down", "Down arrow", .down)
                    arrow("arrow.left", "Left arrow", .left)
                    arrow("arrow.right", "Right arrow", .right)
                    ForEach(["/", "|", "~", "-"], id: \.self) { symbol in
                        key(symbol, name(of: symbol)) { display.insertSymbol(symbol) }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .disabled(session.state != .live)

            Rectangle().fill(palette.border).frame(width: 1, height: 26).accessibilityHidden(true)

            if showsReturn {
                key("return", "Return") { display.press(.enter) }
                    .disabled(session.state != .live)
                    .accessibilityIdentifier("opencode.terminal.return")
            }

            PasteButton(payloadType: String.self) { values in
                guard session.state == .live, let text = values.first else { return }
                display.paste(text)
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
            .tint(palette.subtle)
            .foregroundStyle(palette.ink)
            .frame(minWidth: 44, minHeight: 44)
            .disabled(session.state != .live)
            .accessibilityIdentifier("opencode.terminal.paste")

            Button { display.focusInput(!display.inputFocused) } label: {
                face { Image(systemName: display.inputFocused ? "keyboard.chevron.compact.down" : "keyboard") }
            }
            .buttonStyle(.plain)
            .disabled(!Self.canToggleKeyboard(state: session.state, inputFocused: display.inputFocused))
            .accessibilityLabel(display.inputFocused ? "Hide keyboard" : "Show keyboard")
            .accessibilityIdentifier("opencode.terminal.keyboard")
        }
        // Every key stays within reach. Touching and holding one shows it larger.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(4)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private var control: some View {
        let armed = session.display.controlArmed
        return Button { session.display.controlArmed.toggle() } label: {
            face { Text(verbatim: "ctrl") }
                .foregroundStyle(armed ? palette.primaryButtonForeground : palette.ink)
                .background(armed ? palette.primaryButtonBackground : .clear, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityShowsLargeContentViewer()
        .accessibilityLabel("Control")
        .accessibilityHint("Applies to the next key")
        .accessibilityAddTraits(armed ? .isSelected : [])
        .accessibilityIdentifier("opencode.terminal.control")
    }

    private func arrow(_ symbol: String, _ name: LocalizedStringKey, _ key: OCTerminalHardwareKey.Named) -> some View {
        Button { session.display.press(key) } label: { face(width: 36) { Image(systemName: symbol) } }
            .buttonStyle(.plain)
            .buttonRepeatBehavior(.enabled)
            .accessibilityShowsLargeContentViewer()
            .accessibilityLabel(name)
    }

    private func key(_ title: String, _ name: LocalizedStringKey, _ press: @escaping () -> Void) -> some View {
        Button(action: press) { face { Text(verbatim: title) } }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer()
            .accessibilityLabel(name)
    }

    private func name(of symbol: String) -> LocalizedStringKey {
        switch symbol {
        case "/": "Slash"
        case "|": "Vertical bar"
        case "~": "Tilde"
        default: "Hyphen"
        }
    }

    private func face<Content: View>(width: CGFloat = 42, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(minWidth: width, minHeight: 44)
            .contentShape(Rectangle())
    }
}
#endif
