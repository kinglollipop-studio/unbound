import SwiftUI

/// The server's Chrome and desktop in the Computer page's server card. It shows nothing when the server has neither.
struct OCServerChromeRow: View {
    let workspace: OCWorkspace
    let directory: String?

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var status: OCServerChromeClient.Status?
    @State private var user: String?

    private struct Read: Equatable {
        let directory: String?
        let active: Bool
        let turn: Bool
    }

    private var read: Read {
        .init(directory: directory, active: scenePhase == .active && workspace.isOnline, turn: workspace.watch.turn != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let status, let directory {
                Divider().overlay(palette.border).padding(.leading, 58)
                row(status, directory)
                if status.desktop {
                    Divider().overlay(palette.border).padding(.leading, 58)
                    row("Desktop", "The whole screen", symbol: "desktopcomputer", id: "desktop", running: true) {
                        workspace.watch.takeOver(.desktop, in: directory)
                    }
                }
            }
        }
        .task(id: read) { [request = read] in await follow(request) }
    }

    private func row(_ status: OCServerChromeClient.Status, _ directory: String) -> some View {
        row("Chrome", detail(status), symbol: "globe", id: "chrome", running: status.running) {
            // A conversation that waits for this hears about it, instead of being stopped.
            workspace.watch.takeOver(in: directory, ask: workspace.takeoverAsks.first { $0.screen == .chrome })
        }
    }

    private func row(_ title: String, _ detail: String, symbol: String, id: String, running: Bool,
                     takeOver: @escaping () -> Void) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(palette.muted)
                .frame(minWidth: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.body).foregroundStyle(palette.ink)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(action: takeOver) {
                Text("Take over").font(.subheadline.weight(.semibold)).foregroundStyle(palette.primaryButtonForeground)
                    .padding(.horizontal, 17).frame(minHeight: 44)
                    .background(palette.primaryButtonBackground, in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!running || !workspace.isOnline)
            .opacity(running && workspace.isOnline ? 1 : 0.45)
            .accessibilityLabel("Take over \(title)")
            .accessibilityIdentifier("computer.\(id).takeover")
        }
        .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 8)
        .frame(minHeight: 60)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("computer.\(id)")
    }

    private func detail(_ status: OCServerChromeClient.Status) -> String {
        guard status.running else { return "Not running" }
        if let until = status.heldUntil, until > .now {
            return "Kept for you until " + until.formatted(date: .omitted, time: .shortened)
        }
        return user.map { "\($0) is using it" } ?? "Not in use"
    }

    private func follow(_ request: Read) async {
        guard request.active, let directory = request.directory else { return }
        let client = OCServerChromeClient(api: workspace.api, directory: directory)
        while !Task.isCancelled {
            do {
                let found = try await client.status()
                let name = found?.running == true ? await workspace.watch.serverChromeUser(in: directory)?.name : nil
                guard !Task.isCancelled else { return }
                status = found
                user = name
                // The plugin isn't installed there. Coming back to this page asks again.
                if found == nil { return }
            } catch {
                if Task.isCancelled { return }
            }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }
}

/// The owner uses the server's Chrome or desktop here. Conversations wait for Chrome until Done.
struct OCServerChromeScreen: View {
    let turn: OCServerChromeTurn
    let serverName: String
    let close: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var display: OCServerChromeDisplay
    /// A new number opens the picture again.
    @State private var opening = 0
    @State private var failures = 0
    @State private var asking = false
    #if os(iOS)
    @State private var room = Room()

    /// Heights of the picture, of what the keyboard leaves of it, and of the row of keys above the keyboard.
    private struct Room: Equatable {
        var picture: CGFloat = 0
        var free: CGFloat = 0
        var keys: CGFloat = 0
        func hidden(typing: Bool) -> CGFloat { max(0, picture - free) + (typing ? keys : 0) }
    }
    #endif

    init(turn: OCServerChromeTurn, serverName: String, close: @escaping () -> Void) {
        self.turn = turn
        self.serverName = serverName
        self.close = close
        _display = State(initialValue: OCServerChromeDisplay(control: true, screen: turn.screen))
    }

    private struct Picture: Hashable {
        let page: URL
        let opening: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(palette.border).frame(height: 1).accessibilityHidden(true)
            #if os(iOS)
            picture
            #else
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
        .background(palette.background.ignoresSafeArea())
        .task { await turn.run() }
        #if os(macOS)
        .onDisappear {
            // On the Mac the screen lives in the Computer page, so leaving it or closing
            // the window is a genuine end. On iOS the screen is a full-screen cover, and
            // folding, unfolding or rotating can remove its view without ending the turn.
            Task {
                await turn.leave()
                close()
            }
        }
        #endif
        .task(id: display.link) { await reconnect() }
        .onChange(of: scenePhase) { _, phase in
            // The connection ends while the app is away. Start fresh instead of showing an old picture.
            if phase == .active, display.link == .lost { failures = 0; reopen() }
        }
        .onChange(of: turn.phase) { _, phase in
            if phase == .over, turn.issue == nil { close() }
        }
        .sheet(isPresented: $asking) { handBack }
        .interactiveDismissDisabled()
        .accessibilityIdentifier("chrome.screen")
    }

    #if os(iOS)
    /// The keyboard and its keys come over the picture, which keeps its size. So Chrome keeps its shape too.
    private var picture: some View {
        ZStack(alignment: .bottom) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, display.typing && !display.covers ? room.keys : 0)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room.picture = $0 }
                .ignoresSafeArea(display.covers ? .keyboard : [], edges: .bottom)
            if display.typing {
                OCServerChromeKeys(display: display)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room.keys = $0 }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room.free = $0 }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: display.typing)
        .onChange(of: room.hidden(typing: display.typing)) { _, hidden in display.cover(hidden) }
        // A picture that opened again starts out uncovered.
        .onChange(of: display.link) { _, link in
            if link == .live { display.cover(room.hidden(typing: display.typing)) }
        }
    }
    #endif

    private var title: String {
        if turn.phase == .ending, turn.page == nil { return "Closing \(turn.screen.name)" }
        if turn.phase == .using || turn.phase == .ending { return "You have \(turn.screen.name)" }
        return turn.screen == .chrome ? "Chrome" : "Desktop"
    }
    private var subtitle: String {
        if let ask = turn.ask { return ask.title }
        guard let name = turn.paused?.name else { return serverName }
        return switch turn.standing {
        case .stopped: "\(name) is paused"
        case .working: "\(name) is still working, without Chrome"
        case .waiting: "\(name) is waiting for Chrome"
        }
    }

    private var bar: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                Text(verbatim: subtitle).font(.footnote).foregroundStyle(palette.muted)
            }
            .lineLimit(1)
            .padding(.horizontal, 104)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("chrome.title")
            HStack {
                tools
                Spacer()
                Button(action: done) {
                    Text("Done").font(.callout.weight(.semibold)).foregroundStyle(palette.primaryButtonForeground)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(palette.primaryButtonBackground, in: Capsule()).contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(turn.phase == .ending)
                .accessibilityIdentifier("chrome.done")
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var tools: some View {
        HStack(spacing: 0) {
            PasteButton(payloadType: String.self) { values in
                if let text = values.first { display.type(text) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
            .tint(palette.surface)
            .foregroundStyle(palette.ink)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("chrome.paste")
            #if os(iOS)
            Button { display.showKeyboard(!display.typing) } label: {
                Image(systemName: display.typing ? "keyboard.chevron.compact.down" : "keyboard").ocTarget()
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.ink)
            .accessibilityLabel(display.typing ? "Hide keyboard" : "Show keyboard")
            .accessibilityIdentifier("chrome.keyboard")
            #endif
        }
        .background(palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        .disabled(turn.phase != .using || display.link != .live)
    }

    @ViewBuilder private var content: some View {
        switch turn.phase {
        case .failed(let reason):
            message(reason, symbol: "exclamationmark.circle") {
                Button("Try again") { Task { await turn.retry() } }.ocProminent()
                Button("Close", action: done)
            }
        case .over:
            message(turn.issue ?? "Chrome is free again.", symbol: turn.issue == nil ? "checkmark.circle" : "exclamationmark.circle") {
                if turn.unansweredAsk != nil {
                    Button("Try again") { Task { await turn.retryAnswer() } }.ocProminent()
                        .disabled(turn.retryingAnswer)
                        .accessibilityLabel(turn.retryingAnswer ? "Trying again" : "Try again")
                    Button("Close", action: close)
                } else {
                    Button("Close", action: close).ocProminent()
                }
            }
        case .starting:
            ProgressView("Opening \(turn.screen.name)…").tint(palette.muted).foregroundStyle(palette.muted)
        case .ending where turn.page == nil:
            ProgressView("Closing…").tint(palette.muted).foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .using, .ending:
            if let page = turn.page {
                OCServerChromeSurface(display: display, page: page)
                    .id(Picture(page: page, opening: opening))
                    .task(id: display.link) { await display.timeOutOpening() }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(turn.screen == .chrome ? "Chrome on \(serverName)" : "Desktop on \(serverName)")
                    .overlay { covering }
                    .overlay(alignment: .top) { notice }
            }
        }
    }

    @ViewBuilder private var covering: some View {
        if turn.phase == .ending {
            // Chrome gets its own shape back meanwhile, which isn't for the owner to watch.
            ProgressView("Closing…").tint(palette.muted).foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.background)
        } else if display.link == .lost, failures >= 4 {
            message("The picture from \(turn.screen.name) stopped.", symbol: "wifi.slash") {
                Button("Try again") { failures = 0; reopen() }.ocProminent()
            }
            .background(palette.background)
        } else if display.link != .live {
            ProgressView(failures == 0 ? "Opening \(turn.screen.name)…" : "Reconnecting…")
                .tint(palette.muted).foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.background)
        }
    }

    @ViewBuilder private var notice: some View {
        if let issue = turn.issue {
            Text(verbatim: issue).font(.footnote.weight(.medium)).foregroundStyle(palette.ink)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule).padding()
                .accessibilityIdentifier("chrome.notice")
        }
    }

    private func message<Actions: View>(_ text: String, symbol: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(palette.muted).accessibilityHidden(true)
            Text(verbatim: text).font(.body).foregroundStyle(palette.ink).multilineTextAlignment(.center)
            actions()
        }
        .padding(24).frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var handBack: some View {
        let name = turn.paused?.name ?? "the conversation"
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Give Chrome back to \(name)?").font(.title3.weight(.semibold)).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("It takes a fresh look at the page first, then carries on from there.")
                    .foregroundStyle(palette.muted).padding(.bottom, 10)
                choice("Let it carry on", prominent: true, id: "carry-on") { end(carryOn: true) }
                choice(turn.standing == .working ? "Don’t tell it" : "Leave it paused", id: "leave-paused") { end(carryOn: false) }
                choice("Keep using Chrome", id: "keep") { asking = false }.ocCancelKey { asking = false }
            }
            .padding(.horizontal, 20).padding(.top, 28).padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(palette.background)
        #if os(iOS)
        .presentationDetents([.height(330), .large])
        #else
        .frame(width: 400, height: 310)
        #endif
    }

    private func choice(_ title: LocalizedStringKey, prominent: Bool = false, id: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.body.weight(.semibold))
                .foregroundStyle(prominent ? palette.primaryButtonForeground : palette.ink)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(prominent ? palette.primaryButtonBackground : palette.surface, in: Capsule())
                .overlay { if !prominent { Capsule().strokeBorder(palette.border, lineWidth: 1) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chrome." + id)
    }

    private func done() {
        #if os(iOS)
        display.showKeyboard(false)
        #endif
        switch turn.phase {
        case .using where turn.paused != nil: asking = true
        case .using: end(carryOn: false)
        case .starting, .failed:
            Task {
                await turn.leave()
                close()
            }
        case .over: close()
        case .ending: break
        }
    }

    private func end(carryOn: Bool) {
        asking = false
        Task { await turn.finish(carryOn: carryOn) }
    }

    private func reopen() {
        guard turn.phase == .using else { return }
        Task {
            await turn.renew()
            opening += 1
        }
    }

    private func reconnect() async {
        switch display.link {
        case .live: failures = 0
        case .opening: break
        case .lost:
            guard scenePhase == .active, failures < 4 else { return }
            try? await Task.sleep(for: .seconds(1 << failures))
            guard !Task.isCancelled else { return }
            failures += 1
            reopen()
        }
    }
}

#if os(iOS)
/// Keys that the on-screen keyboard doesn't have.
private struct OCServerChromeKeys: View {
    let display: OCServerChromeDisplay
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            key("Escape") { display.tap(.escape) } face: { Text(verbatim: "esc") }
            key("Tab") { display.tap(.tab) } face: { Text(verbatim: "tab") }
            modifier("Control", .ctrl)
            modifier("Alt", .alt)
            arrow("Left arrow", "arrow.left", .left)
            arrow("Right arrow", "arrow.right", .right)
            arrow("Up arrow", "arrow.up", .up)
            arrow("Down arrow", "arrow.down", .down)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(palette.ink)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(palette.background)
        .disabled(display.link != .live)
    }

    private func modifier(_ name: LocalizedStringKey, _ held: OCServerChromeDisplay.Held) -> some View {
        let on = display.armed.contains(held)
        return key(name, on: on) {
            if on { display.armed.remove(held) } else { display.armed.insert(held) }
        } face: { Text(verbatim: held.rawValue) }
        .accessibilityHint("Applies to the next key")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func arrow(_ name: LocalizedStringKey, _ symbol: String, _ key: OCTerminalHardwareKey.Named) -> some View {
        self.key(name) { display.tap(key) } face: { Image(systemName: symbol) }.buttonRepeatBehavior(.enabled)
    }

    private func key<Face: View>(_ name: LocalizedStringKey, on: Bool = false, press: @escaping () -> Void,
                                 @ViewBuilder face: () -> Face) -> some View {
        Button(action: press) {
            face().lineLimit(1)
                .foregroundStyle(on ? palette.primaryButtonForeground : palette.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(on ? palette.primaryButtonBackground : palette.subtle, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}
#endif
