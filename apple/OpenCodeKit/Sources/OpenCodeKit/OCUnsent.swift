import SwiftUI

/// Text typed into a sheet or settings page but not sent yet, so closing the
/// page never loses it. Kept in memory only: answers can be private, and
/// OpenCode holds the real copy once they are sent.
@MainActor
enum OCUnsent {
    private static var values: [AnyHashable: (value: Any, revision: UUID)] = [:]

    static func value<Value>(_ key: some Hashable, as type: Value.Type = Value.self) -> Value? {
        values[AnyHashable(key)]?.value as? Value
    }

    /// Pass nil once the text is sent, or matches what OpenCode already has.
    static func keep<Value>(_ value: Value?, for key: some Hashable) {
        values[AnyHashable(key)] = value.map { ($0 as Any, UUID()) }
    }

    static func revision<Value: Equatable>(for key: some Hashable, matching value: Value) -> UUID? {
        guard let kept = values[AnyHashable(key)], kept.value as? Value == value else { return nil }
        return kept.revision
    }

    static func clear(_ key: some Hashable, ifRevision revision: UUID?) {
        let key = AnyHashable(key)
        if let revision, values[key]?.revision == revision { values[key] = nil }
    }
}

extension View {
    /// Escape leaves the innermost page on the Mac and on an iPad with a keyboard,
    /// where a pushed page has no button of its own that answers to it.
    func ocOnEscape(_ enabled: Bool = true, moveByArrow: ((Int) -> Void)? = nil,
                    coversEditor: Bool = false, physicalEscape: Bool = false, perform: @escaping () -> Void) -> some View {
        #if os(iOS)
        modifier(OCEscapeKey(enabled: enabled, moveByArrow: moveByArrow, coversEditor: coversEditor,
                             physicalEscape: physicalEscape, perform: perform))
        #else
        modifier(OCEscapeButton(enabled: enabled, perform: perform))
        #endif
    }

    /// The cancel key for a button that is already on the page.
    func ocCancelKey(perform: @escaping () -> Void) -> some View {
        #if os(iOS)
        ocOnEscape(perform: perform)
        #else
        modifier(OCCancelKey())
        #endif
    }

    /// Keeps a page out of the app switcher picture. privacySensitive() does that by
    /// building the page a second time, which loses what was open in the first.
    func ocHiddenInAppSwitcher() -> some View { modifier(OCAppSwitcherCover()) }

    func ocEscapeGoesBack() -> some View { modifier(OCEscapeGoesBack()) }

    /// The app's own field: a visible box, a light prompt, and an outline when it needs attention.
    func ocField(needsAttention: Bool = false) -> some View { modifier(OCFieldBox(needsAttention: needsAttention)) }

    /// The page's main button, readable in light and dark, disabled, and in a Mac window that isn't in front.
    func ocProminent() -> some View { modifier(OCProminentButton()) }

    /// Forms share the background of every other page.
    func ocForm() -> some View { modifier(OCFormPage()) }
}

#if os(iOS)
/// On iPad a page under a sheet still answers the keyboard, and may answer first.
/// So whichever page hears Escape, the one in front acts on it.
@MainActor
private final class OCEscapeTarget {
    private static var shown: [OCEscapeTarget] = []

    let probe = OCEscapeResponder()
    var perform: (() -> Void)?
    var moveByArrow: ((Int) -> Void)?
    var coversEditor = false

    private static func front(in window: UIWindow?) -> OCEscapeTarget? {
        guard let window else { return nil }
        return shown.last { $0.probe.window === window && $0.isActive }
    }

    func show() {
        Self.shown.removeAll { $0 === self }
        Self.shown.append(self)
        focusForKeys()
        Self.listen(in: probe.window)
    }

    func hide() {
        Self.shown.removeAll { $0 === self }
        if probe.isFirstResponder { probe.resignFirstResponder() }
        Self.listen(in: probe.window)
    }

    /// A dismissal can briefly leave the keyboard with nobody. Only that window takes it back.
    private static func listen(in window: UIWindow?) {
        guard let window else { return }
        Task { @MainActor [weak window] in
            try? await Task.sleep(for: .milliseconds(600))
            front(in: window)?.takeFocus()
        }
    }

    /// A gallery takes the keys when it first appears, not after the Escape retry.
    /// A visible editor gets to keep them until it finishes editing.
    func focusForKeys() {
        guard moveByArrow != nil || probe.physicalEscape else { return }
        Task { @MainActor [weak self] in
            guard let self, Self.front(in: probe.window) === self else { return }
            takeFocus()
            // UIKit can move focus again at the end of the presentation.
            probe.controller?.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, Self.front(in: probe.window) === self else { return }
                takeFocus()
            }
        }
    }

    static func focusForKeys(attached probe: OCEscapeResponder) {
        guard let front = front(in: probe.window), front.probe === probe else { return }
        front.focusForKeys()
        listen(in: probe.window)
    }

    private func takeFocus() {
        guard let window = probe.window, !probe.isFirstResponder,
              coversEditor || !OCEscapeResponder.isTyping(in: window) else { return }
        probe.becomeFirstResponder()
    }

    static func press(in window: UIWindow?) {
        guard let front = front(in: window), !front.probe.physicalEscape || front.probe.isFirstResponder else { return }
        front.perform?()
    }

    static func press(from probe: OCEscapeResponder) -> Bool {
        guard probe.isFirstResponder, let front = front(in: probe.window), front.probe === probe,
              let perform = front.perform else { return false }
        perform()
        return true
    }

    static func acceptsArrows(from probe: OCEscapeResponder) -> Bool {
        guard let front = front(in: probe.window), front.probe === probe else { return false }
        return front.moveByArrow != nil
    }

    static func page(_ step: Int, from probe: OCEscapeResponder) {
        guard probe.isFirstResponder, let front = front(in: probe.window), front.probe === probe else { return }
        front.moveByArrow?(step)
    }

    private var isActive: Bool { perform != nil && isInFront }

    /// A question over the page keeps the key from the page, so nothing is discarded unasked.
    private var isInFront: Bool {
        guard let window = probe.window, window.isKeyWindow, let controller = probe.controller else { return false }
        if let scene = window.windowScene, scene.activationState != .foregroundActive { return false }
        return controller.presentedViewController == nil
    }
}

final class OCEscapeResponder: UIView {
    private static weak var first: UIResponder?
    fileprivate var physicalEscape = false

    static func isTyping(in window: UIWindow) -> Bool {
        guard let input = current as? UIView, input.window === window else { return false }
        return input is any UITextInput
    }

    /// What has the keyboard now.
    static var current: UIResponder? {
        first = nil
        UIApplication.shared.sendAction(#selector(UIResponder.ocNoteFirstResponder), to: nil, from: nil, for: nil)
        return first
    }

    static func note(_ responder: UIResponder) { first = responder }

    override var canBecomeFirstResponder: Bool { true }

    fileprivate var controller: UIViewController? {
        var responder: UIResponder? = self
        while let next = responder, !(next is UIViewController) { responder = next.next }
        return responder as? UIViewController
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { OCEscapeTarget.focusForKeys(attached: self) }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var remaining = presses
        // The picture viewer owns a plain Escape on its focused responder, rather
        // than asking the system to pick a cancel shortcut for the presentation.
        if physicalEscape, let escape = presses.first(where: { press in
            guard let key = press.key,
                  key.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty else { return false }
            return key.keyCode == .keyboardEscape || key.charactersIgnoringModifiers == "\u{1b}"
        }), OCEscapeTarget.press(from: self) {
            remaining.remove(escape)
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = [UIKeyCommand(input: ".", modifierFlags: .command, action: #selector(goBack))]
        if !physicalEscape {
            commands.append(UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(goBack)))
        }
        if OCEscapeTarget.acceptsArrows(from: self) {
            commands += [
                UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(previousPicture)),
                UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(nextPicture))
            ]
        }
        return commands.map {
            $0.wantsPriorityOverSystemBehavior = true
            return $0
        }
    }

    @objc private func goBack() { OCEscapeTarget.press(in: window) }
    @objc private func previousPicture() { OCEscapeTarget.page(-1, from: self) }
    @objc private func nextPicture() { OCEscapeTarget.page(1, from: self) }
}

private extension UIResponder {
    @objc func ocNoteFirstResponder() { OCEscapeResponder.note(self) }
}

private struct OCEscapeProbe: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView {
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

private struct OCEscapeKey: ViewModifier {
    let enabled: Bool
    let moveByArrow: ((Int) -> Void)?
    let coversEditor: Bool
    let physicalEscape: Bool
    let perform: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocCovered) private var covered
    @State private var target = OCEscapeTarget()

    private var available: Bool { enabled && !covered }

    func body(content: Content) -> some View {
        target.perform = available ? perform : nil
        target.moveByArrow = available ? moveByArrow : nil
        target.coversEditor = available && coversEditor
        target.probe.physicalEscape = available && physicalEscape
        return content
            .background {
                if available {
                    let probe = OCEscapeProbe(view: target.probe).accessibilityHidden(true)
                    if moveByArrow != nil || physicalEscape {
                        probe
                            .onChange(of: phase) { _, phase in
                                if phase == .active { target.focusForKeys() }
                            }
                            .onReceive(NotificationCenter.default.publisher(for: UIWindow.didBecomeKeyNotification)) { note in
                                if note.object as? UIWindow === target.probe.window { target.focusForKeys() }
                            }
                            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)
                                .merge(with: NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification))) { _ in
                                    target.focusForKeys()
                                }
                    } else {
                        probe
                    }
                    if !physicalEscape {
                        Button("Back") { OCEscapeTarget.press(in: target.probe.window) }
                            .keyboardShortcut(.cancelAction)
                            .buttonStyle(.plain).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
            .onAppear { if available { target.show() } }
            .onChange(of: available) { _, active in
                if active { target.show() } else { target.hide() }
            }
            .onChange(of: coversEditor) { _, _ in target.focusForKeys() }
            .onDisappear { target.hide() }
    }
}
#endif

#if os(macOS)
private struct OCEscapeButton: ViewModifier {
    let enabled: Bool
    let perform: () -> Void
    @Environment(\.ocCovered) private var covered
    @State private var latest = Latest()

    /// The hidden button keeps the action it was made with, which wouldn't know about anything typed since.
    @MainActor private final class Latest { var perform: () -> Void = {} }

    func body(content: Content) -> some View {
        latest.perform = perform
        return content.background {
            if enabled, !covered {
                Button("Back") { latest.perform() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
#endif

#if os(macOS)
private struct OCCancelKey: ViewModifier {
    @Environment(\.ocCovered) private var covered
    func body(content: Content) -> some View {
        content.keyboardShortcut(covered ? nil : KeyboardShortcut.cancelAction)
    }
}
#endif

extension EnvironmentValues {
    /// The sidebar drawer or a task card lies over this part of the window, so Escape is for what is on top.
    @Entry var ocCovered = false
    /// An open artifact fills the window, so nothing of what is below it shows.
    @Entry var ocUnderArtifact = false
}

private struct OCEscapeGoesBack: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View { content.ocOnEscape { dismiss() } }
}

private struct OCAppSwitcherCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content.overlay { if phase == .background { palette.background.ignoresSafeArea() } }
    }
}

private struct OCFieldBox: ViewModifier {
    let needsAttention: Bool
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content
            .labelsHidden()
            .textFieldStyle(.plain)
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(needsAttention ? palette.warn : palette.border, lineWidth: needsAttention ? 1.5 : 0.75)
            }
    }
}

private struct OCProminentButton: ViewModifier {
    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    #if os(macOS)
    @Environment(\.appearsActive) private var front
    #else
    private let front = true
    #endif

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .tint(palette.primaryButtonBackground)
            .foregroundStyle(!enabled ? palette.muted : front ? palette.primaryButtonForeground : palette.ink)
    }
}

private struct OCFormPage: ViewModifier {
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content.formStyle(.grouped).scrollContentBackground(.hidden).background(palette.background)
    }
}

/// A row whose label fills the line, so every switch meets the same right edge on the Mac too.
struct OCRowSwitch: ToggleStyle {
    @Environment(\.duetPalette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        // LabeledContent only fills the row inside a Form.
        HStack {
            configuration.label.accessibilityHidden(true)
            Spacer(minLength: 6)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch).labelsHidden().tint(palette.ok)
                // A switch that is off is nearly the color of the card behind it.
                .overlay {
                    if !configuration.isOn {
                        Capsule().strokeBorder(palette.muted.opacity(0.55), lineWidth: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
    }
}

#if os(macOS)
/// A Mac page draws its own header. A window toolbar would sit above the sidebar and push it down.
struct OCMacPage<Leading: View, Actions: View>: ViewModifier {
    let title: String
    /// Stands in for the plain title, for a page whose title can be changed.
    var heading: AnyView? = nil
    @ViewBuilder let leading: Leading
    @ViewBuilder let actions: Actions
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                leading
                if let heading {
                    heading
                } else {
                    Text(verbatim: title).font(.headline).foregroundStyle(palette.ink).lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 8)
                actions
            }
            .labelStyle(.iconOnly)
            .buttonStyle(OCMacHeaderButton())
            .menuIndicator(.hidden)
            .padding(.horizontal, 14)
            .frame(minHeight: 60)
            content
        }
        .background(palette.background)
        .navigationBarBackButtonHidden(true)
    }
}

struct OCMacHeaderButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16))
            .frame(width: 40, height: 40).contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
    }
}
#endif

extension View {
    /// A picture in a button of a fixed size stops growing before it is larger than the button.
    func ocIconSize() -> some View { dynamicTypeSize(...DynamicTypeSize.xxxLarge) }

    /// The whole 44-point square answers a tap, not only the picture in it.
    func ocTarget() -> some View { frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
}
