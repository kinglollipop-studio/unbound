import SwiftUI

struct OCTerminal: View {
    /// Set when the terminal opens from the conversation, beside it or in its place.
    struct Beside {
        /// Left out where the terminal can't grow.
        let expanded: Binding<Bool>?
        let close: () -> Void
    }

    enum Shortcut: Equatable {
        case checking, ready, unmatched, failed

        func canChangeShell(for destination: OCPty.SSHDestination?) -> Bool {
            destination == nil || self != .checking
        }

        @MainActor
        func selected(in shells: OCTerminalShells) -> OCTerminalSession? {
            self == .ready ? shells.selected : nil
        }

        @MainActor
        mutating func prepareToStart(in shells: OCTerminalShells) {
            guard self == .failed || self == .unmatched else { return }
            // Starting here must not replace an ended shell hidden by the shortcut.
            if let previous = shells.selected, case .ended = previous.state { shells.selectedID = nil }
            self = .ready
        }

        @MainActor
        mutating func select(_ id: UUID?, in shells: OCTerminalShells, for destination: OCPty.SSHDestination?) {
            guard canChangeShell(for: destination), let id,
                  shells.sessions.contains(where: { $0.id == id }) else { return }
            shells.selectedID = id
            if self == .failed || self == .unmatched { self = .ready }
        }
    }

    let workspace: OCWorkspace
    let directory: String
    var hostName: String? = nil
    var sshDestination: OCPty.SSHDestination? = nil
    var beside: Beside? = nil

    static let copyBufferTitle = String(localized: "Copy current buffer")

    static func copyFeedback(for part: TerminalDisplay.CopiedPart, copied: Bool) -> String {
        guard copied else { return "No text to copy" }
        return part == .currentBuffer ? "Copied. Scrollback holds up to 3,000 lines." : "Copied"
    }

    /// Keeps the floating copy menu inside the visible terminal height.
    static func selectionMenuOffset(for place: TerminalDisplay.SelectionMenu, in height: Double) -> Double {
        let preferred = place.top >= 62 ? place.top - 60 : place.bottom + 16
        return min(max(8, preferred), max(8, height - 52))
    }

    var body: some View {
        OCTerminalScreen(shells: workspace.terminals(in: directory),
                         host: OCTerminalShells.hostName(hostName, or: workspace.api.baseURL.host),
                         sshDestination: sshDestination, isOnline: workspace.isOnline, beside: beside)
            .id(directory)
    }
}

private struct OCTerminalScreen: View {
    let shells: OCTerminalShells
    let host: String
    let sshDestination: OCPty.SSHDestination?
    let isOnline: Bool
    let beside: OCTerminal.Beside?
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @AppStorage("duet.code.fontSize") private var codeSize: Double = 12.5
    @AppStorage("duet.terminal.fontAdjustment") private var fontAdjustment: Double = 0
    @ScaledMetric(relativeTo: .body) private var scale = 1.0
    @State private var viewer = UUID()
    @State private var lookup = UUID()
    @State private var shortcut = OCTerminal.Shortcut.checking
    @State private var choosingSSH = false
    @State private var ending: OCTerminalSession?
    @State private var link: URL?
    @State private var feedback: String?
    @State private var pinchBase: Double?

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader { header }
            ZStack {
                if let session = selected {
                    OCTerminalPane(session: session, viewer: viewer, fontSize: fontSize, openLink: { link = $0 },
                                   pinch: pinch, copy: copy, startNew: { startShell(connectingTo: session.destination) },
                                   dismiss: { shells.discard(session) })
                        .id(session.id)
                } else if shells.opening || (sshDestination != nil && shortcut == .checking) {
                    ProgressView("Opening shell…").foregroundStyle(palette.muted)
                } else if shortcut == .failed || shells.listFailed {
                    VStack(spacing: 18) {
                        Text("Couldn’t list shells").font(.title3.weight(.semibold))
                        OCTerminalAction("Retry", icon: "arrow.clockwise", prominent: true, expand: false) {
                            shortcut = .checking
                            lookup = UUID()
                        }
                        .accessibilityIdentifier("opencode.terminal.retry-list")
                    }
                    .padding(24)
                } else {
                    empty
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) { linkCard }
            .overlay(alignment: .top) { pill.id(selected?.id) }
            #if os(iOS)
            if let session = selected, session.isRunning, session.viewer == nil || session.viewer == viewer {
                OCTerminalKeys(session: session)
            }
            #endif
        }
        .background(palette.background)
        .foregroundStyle(palette.ink)
        // Keeps the shell out of the app switcher. privacySensitive() makes a second web view to do that.
        .ocHiddenInAppSwitcher()
        #if os(iOS)
        .toolbar { toolbar }
        .toolbarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $choosingSSH) {
            OCTerminalSSHForm(destination: sshDestination, server: host) { startShell(connectingTo: $0) }
        }
        .task(id: lookup) { await openShells() }
        .onChange(of: shells.opening) { _, opening in
            if !opening, sshDestination != nil, shortcut == .checking { lookup = UUID() }
        }
        .onChange(of: isOnline) { _, online in if online { selected?.reconnect() } }
        .onChange(of: shells.selectedID) { link = nil }
    }

    private func openShells() async {
        guard !shells.opening else { return }
        let opened = await shells.open(matching: sshDestination)
        guard !Task.isCancelled, sshDestination != nil else { return }
        switch opened {
        case .opened: shortcut = .ready
        case .unmatched:
            shortcut = .unmatched
            choosingSSH = true
        case .failed: shortcut = .failed
        }
    }

    private var selected: OCTerminalSession? {
        sshDestination == nil ? shells.selected : shortcut.selected(in: shells)
    }

    private var canChangeShell: Bool { shortcut.canChangeShell(for: sshDestination) }

    private func startShell(connectingTo destination: OCPty.SSHDestination? = nil) {
        guard canChangeShell else { return }
        shortcut.prepareToStart(in: shells)
        shells.start(connectingTo: destination)
    }

    private var message: String? { feedback ?? selected?.notice }

    private var showsHeader: Bool {
        #if os(iOS)
        beside != nil
        #else
        true
        #endif
    }

    // MARK: Header

    #if os(iOS)
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if beside == nil {
            ToolbarItem(placement: .principal) { switcher }
            ToolbarItem(placement: .topBarTrailing) { options }
        }
    }
    #endif

    private var switcher: some View {
        Menu { shellChoices } label: {
            HStack(spacing: 8) {
                if let session = selected { OCTerminalDot(session: session) }
                Text(verbatim: selected.map { shells.name(of: $0, host: host) } ?? "Terminal")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: 252, minHeight: 44)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .glassEffect(.regular.interactive(), in: .capsule)
        .disabled(!canChangeShell)
        .accessibilityLabel("Shell")
        .accessibilityValue(selected.map { shells.name(of: $0, host: host) } ?? "None")
        .accessibilityIdentifier("opencode.terminal.shells")
    }

    @ViewBuilder private var shellChoices: some View {
        if !shells.sessions.isEmpty {
            Picker("Shell", selection: Binding { selected?.id } set: {
                shortcut.select($0, in: shells, for: sshDestination)
            }) {
                ForEach(shells.sessions) { session in
                    Text(verbatim: shells.name(of: session, host: host)).tag(Optional(session.id))
                }
            }
            .pickerStyle(.inline)
        }
        newShellChoices
    }

    @ViewBuilder private var newShellChoices: some View {
        Button("New shell", systemImage: "plus") { startShell() }
            .accessibilityIdentifier("opencode.terminal.new")
        Button("Connect with SSH…", systemImage: "arrow.up.right") { choosingSSH = true }
            .accessibilityIdentifier("opencode.terminal.ssh")
    }

    private var header: some View {
        HStack(spacing: 4) {
            ScrollViewReader { tabs in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(shells.sessions) { session in tab(session).id(session.id) }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: shells.selectedID, initial: true) { _, id in
                    if let id { tabs.scrollTo(id) }
                }
            }
            Menu { newShellChoices } label: { icon("plus") }
                .modifier(OCTerminalMenuStyle())
                .disabled(!canChangeShell)
                .accessibilityLabel("New shell")
                .accessibilityIdentifier("opencode.terminal.shells")
            options
            if let beside {
                if let expanded = beside.expanded {
                    Button { expanded.wrappedValue.toggle() } label: {
                        icon(expanded.wrappedValue ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded.wrappedValue ? "Show conversation" : "Fill the window")
                    .accessibilityIdentifier("opencode.terminal.expand")
                }
                Button(action: beside.close) { icon("xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide terminal")
                    .accessibilityIdentifier("opencode.terminal.dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private func tab(_ session: OCTerminalSession) -> some View {
        let selected = session.id == self.selected?.id
        return Button { shortcut.select(session.id, in: shells, for: sshDestination) } label: {
            HStack(spacing: 8) {
                OCTerminalDot(session: session)
                Text(verbatim: shells.name(of: session, host: host))
                    .font(.subheadline.weight(selected ? .semibold : .medium))
                    // Shells on one computer differ only in the number at the end of their name.
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: shells.sessions.count > 1 ? 150 * scale : nil)
            .foregroundStyle(selected ? palette.ink : palette.muted)
            .padding(.horizontal, 14)
            .frame(minHeight: OCTerminalMetrics.control)
            .background(selected ? palette.subtle : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canChangeShell)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.muted)
            .frame(width: OCTerminalMetrics.control, height: OCTerminalMetrics.control)
            .contentShape(Circle())
    }

    private var options: some View {
        Menu {
            Section {
                Button("Larger text", systemImage: "plus.magnifyingglass") { setFont(fontSize + 1) }
                    .disabled(fontSize >= 32)
                Button("Smaller text", systemImage: "minus.magnifyingglass") { setFont(fontSize - 1) }
                    .disabled(fontSize <= 8)
                Button("Use code text size", systemImage: "textformat.size") { fontAdjustment = 0 }
                    .disabled(fontAdjustment == 0)
            }
            if let session = selected {
                Section {
                    Button("Copy selection", systemImage: "selection.pin.in.out") { copy(session, .selection) }
                        .disabled(!session.display.hasSelection)
                        .accessibilityIdentifier("opencode.terminal.copy-selection")
                    Button(OCTerminal.copyBufferTitle, systemImage: "document.on.document") {
                        copy(session, .currentBuffer)
                    }
                    .disabled(!session.hasTranscript)
                    .accessibilityIdentifier("opencode.terminal.copy-output")
                }
                if session.isRunning {
                    Button("End shell", systemImage: "stop.fill", role: .destructive) { ending = session }
                        .accessibilityIdentifier("opencode.terminal.close")
                }
            }
        } label: { icon("ellipsis") }
        .modifier(OCTerminalMenuStyle())
        .accessibilityLabel("Terminal options")
        .accessibilityIdentifier("opencode.terminal.options")
        .confirmationDialog("End this shell?", isPresented: Binding { ending != nil } set: { if !$0 { ending = nil } },
                            titleVisibility: .visible, presenting: ending) { session in
            Button("End shell", role: .destructive) { shells.close(session) }
                .accessibilityIdentifier("opencode.terminal.confirm-close")
        } message: { _ in
            Text("Any command still running in it stops.")
        }
    }

    // MARK: Text size

    private var baseSize: Double { min(max(codeSize.isFinite ? codeSize : 12.5, 10), 18) * scale }
    private var fontSize: Double { min(32, max(8, baseSize + fontAdjustment)) }
    private func setFont(_ size: Double) { fontAdjustment = min(32, max(8, size)) - baseSize }

    private func pinch(_ change: TerminalDisplay.Pinch) {
        switch change {
        case .began: pinchBase = fontSize
        case .changed(let amount):
            guard let pinchBase else { return }
            // Whole points keep the text sharp and spare the shell a resize for every frame.
            let size = min(32, max(8, (pinchBase * amount).rounded()))
            guard size != fontSize.rounded() else { return }
            setFont(size)
            feedback = "\(Int(size)) pt"
        case .ended: pinchBase = nil
        }
    }

    // MARK: Overlays

    private func copy(_ session: OCTerminalSession, _ part: TerminalDisplay.CopiedPart) {
        Task {
            let copied = await session.display.copy(part)
            feedback = OCTerminal.copyFeedback(for: part, copied: copied)
            if copied { session.display.clearSelection() }
        }
    }

    @ViewBuilder private var pill: some View {
        if let message {
            let session = selected
            let showingFeedback = feedback != nil
            Text(verbatim: message)
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 15).padding(.vertical, 9)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
                .padding(.top, 8).padding(.horizontal, 20)
                .allowsHitTesting(false)
                .accessibilityIdentifier("opencode.terminal.notice")
                .task(id: message) {
                    AccessibilityNotification.Announcement(message).post()
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if showingFeedback {
                        if feedback == message { feedback = nil }
                    } else if session === selected, session?.notice == message {
                        session?.notice = nil
                    }
                }
        }
    }

    @ViewBuilder private var linkCard: some View {
        if let link {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: link.host() ?? "Link").font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text(verbatim: link.absoluteString)
                            .font(.footnote.monospaced()).foregroundStyle(palette.muted)
                            .lineLimit(4).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button { self.link = nil } label: { icon("xmark").ocTarget() }
                        .buttonStyle(.plain).accessibilityLabel("Close")
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { linkActions(link) }
                    VStack(spacing: 8) { linkActions(link) }
                }
            }
            .padding(16)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 24))
            .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(palette.border) }
            .shadow(color: .black.opacity(0.1), radius: 16, y: 4)
            .frame(maxWidth: 460)
            .padding(12)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("opencode.terminal.link")
        }
    }

    @ViewBuilder private func linkActions(_ url: URL) -> some View {
        OCTerminalAction("Open link", icon: "arrow.up.right.square", prominent: true, expand: true) {
            link = nil
            openURL(url)
        }
        .accessibilityIdentifier("opencode.terminal.link.open")
        OCTerminalAction("Copy link", icon: "document.on.document", prominent: false, expand: true) {
            link = nil
            TerminalDisplay.setClipboard(url.absoluteString)
            feedback = "Copied"
        }
        .accessibilityIdentifier("opencode.terminal.link.copy")
    }

    private var empty: some View {
        VStack(spacing: 18) {
            if let sshDestination {
                Text(verbatim: sshDestination.name).font(.title3.weight(.semibold))
                OCTerminalAction("Connect with SSH", icon: "arrow.up.right", prominent: true, expand: false) {
                    choosingSSH = true
                }
            } else {
                Text("No shell is open").font(.title3.weight(.semibold))
                OCTerminalAction("Open terminal", icon: "terminal", prominent: true, expand: false) { startShell() }
                    .accessibilityIdentifier("opencode.terminal.open")
            }
        }
        .padding(24)
    }
}

/// One shell. It connects while it is on screen and lets go when it isn't.
struct OCTerminalPane: View {
    let session: OCTerminalSession
    let viewer: UUID
    let fontSize: Double
    let openLink: (URL?) -> Void
    let pinch: (TerminalDisplay.Pinch) -> Void
    let copy: (OCTerminalSession, TerminalDisplay.CopiedPart) -> Void
    let startNew: () -> Void
    let dismiss: () -> Void
    var showsShellActions = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.duetPalette) private var palette
    @AppStorage("duet.code.fontFamily") private var codeFamily = CodeTypeface.system.rawValue

    private var isHere: Bool { session.viewer == nil || session.viewer == viewer }
    private var surfaceReady: Bool { session.hasTranscript && !session.display.unavailable }

    var body: some View {
        VStack(spacing: 0) {
            if isHere {
                TerminalSurface(host: session.display, closed: { [session, viewer] in session.displayClosed(for: viewer) })
                    .accessibilityIdentifier("opencode.terminal.surface")
                    .opacity(surfaceReady ? 1 : 0)
                    .allowsHitTesting(surfaceReady)
                    .accessibilityHidden(!surfaceReady)
                    .overlay(alignment: .topLeading) { if surfaceReady, showsShellActions { selectionMenu } }
                    .overlay { if !surfaceReady { opening } }
                    .overlay(alignment: .topTrailing) { status }
            } else {
                VStack(spacing: 16) {
                    Text("This shell is open in another view").font(.headline)
                    OCTerminalAction("Use it here", icon: "arrow.down.left", prominent: true, expand: false) {
                        claim()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if session.statusMessage != nil { footer }
        }
        .onChange(of: appearance, initial: true) { session.display.apply(appearance) }
        .onAppear {
            if scenePhase != .background { claim() }
        }
        .onDisappear { session.hide(from: viewer) }
        .onChange(of: scenePhase) { _, phase in
            // A login socket also retains the stock OpenCode location. Keep it
            // open when possible during the browser trip; reconnect if iOS drops it.
            if phase == .background {
                if showsShellActions { session.hide(from: viewer, returning: true) }
            }
            else if session.viewer == nil { claim() }
            else if !showsShellActions, phase == .active, session.needsReconnect { session.reconnect() }
        }
        .onChange(of: session.viewer) { _, current in
            if current == nil, scenePhase != .background { claim() }
        }
    }

    private func claim() {
        session.display.openLink = openLink
        session.display.pinch = pinch
        session.show(in: viewer)
    }

    private var appearance: TerminalDisplay.Appearance {
        let family = switch CodeTypeface.resolve(codeFamily) {
        case .system: "ui-monospace, Menlo, monospace"
        case .menlo: "Menlo, ui-monospace, monospace"
        case .jetBrains: "'JetBrains Mono', ui-monospace, monospace"
        case .courier: "'Courier New', ui-monospace, monospace"
        }
        return .init(size: fontSize, family: family, dark: scheme == .dark,
                     background: css(palette.background), foreground: css(palette.ink), cursor: css(palette.accent))
    }

    private func css(_ color: Color) -> String { String(format: "#%06X", color.duetResolvedHex()) }

    @ViewBuilder private var opening: some View {
        if session.display.unavailable {
            OCTerminalAction("Reload terminal display", icon: "arrow.clockwise", prominent: true, expand: false) {
                session.display.reload()
            }
        } else if session.isRunning, !session.needsReconnect {
            VStack(spacing: 12) {
                ProgressView()
                Text(session.destination.map { "Connecting to \($0.name)…" } ?? "Opening shell…")
                    .font(.subheadline).foregroundStyle(palette.muted)
            }
        }
    }

    /// Read by VoiceOver and tests. Sighted owners see the dot beside the shell's name.
    @ViewBuilder private var status: some View {
        if session.state == .live {
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel("Shell connected")
                .accessibilityIdentifier("opencode.terminal.status")
        }
    }

    @ViewBuilder private var selectionMenu: some View {
        if let place = session.display.selectionMenu {
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    Button("Copy") { copy(session, .selection) }
                        .accessibilityIdentifier("opencode.terminal.selection.copy")
                        .padding(.horizontal, 17).frame(minHeight: 44).contentShape(Rectangle())
                    Rectangle().fill(palette.border).frame(width: 1, height: 20)
                    Button(OCTerminal.copyBufferTitle) { copy(session, .currentBuffer) }
                        .padding(.horizontal, 17).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.subheadline.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .fixedSize()
                .glassEffect(.regular.interactive(), in: .capsule)
                .frame(maxWidth: .infinity)
                // Above the selection, or below it when there is no room, kept inside the pane.
                .offset(y: OCTerminal.selectionMenuOffset(for: place, in: proxy.size.height))
            }
        }
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                statusText.fixedSize()
                Spacer(minLength: 0)
                actions.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                statusText
                actions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusText: some View {
        Text(verbatim: session.statusMessage ?? "")
            .font(.footnote).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("opencode.terminal.status")
    }

    @ViewBuilder private var actions: some View {
        if session.busy {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        } else if session.needsReconnect {
            OCTerminalAction("Reconnect", icon: "arrow.clockwise", prominent: true, expand: false) { session.reconnect() }
                .accessibilityIdentifier("opencode.terminal.reconnect")
        } else if session.hasPendingRemoval {
            OCTerminalAction("Retry close", icon: "arrow.clockwise", prominent: true, expand: false) { session.remove() }
                .accessibilityIdentifier("opencode.terminal.retry-close")
        } else if showsShellActions {
            HStack(spacing: 8) {
                OCTerminalAction("Close", icon: "xmark", prominent: false, expand: false, run: dismiss)
                    .accessibilityIdentifier("opencode.terminal.discard")
                OCTerminalAction("New shell", icon: "plus", prominent: true, expand: false, run: startNew)
                    .accessibilityIdentifier("opencode.terminal.open")
            }
        }
    }
}
