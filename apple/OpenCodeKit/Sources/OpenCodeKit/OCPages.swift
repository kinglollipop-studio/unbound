import SwiftUI

/// Tells the page around an editor about unsaved changes and saves in progress.
@MainActor @Observable
final class OCOpenEdit {
    @MainActor
    final class Scope {
        private let id = UUID()
        private weak var edit: OCOpenEdit?
        var discard: () -> Void = {}

        func update(in edit: OCOpenEdit?, changed: Bool, saving: Bool, discard: @escaping () -> Void) {
            if self.edit !== edit {
                remove()
                self.edit = edit
            }
            edit?.update(id, changed: changed, saving: saving, discard: discard)
        }

        func remove() { edit?.remove(id) }

        isolated deinit { remove() }
    }

    private var entries: [UUID: (changed: Bool, saving: Bool, discard: () -> Void)] = [:]

    var changed: Bool {
        get { entries.values.contains { $0.changed } }
        set { if !newValue { discard() } }
    }
    var saving: Bool { entries.values.contains { $0.saving } }

    func update(_ id: UUID, changed: Bool, saving: Bool = false, discard: @escaping () -> Void) {
        if changed || saving { entries[id] = (changed, saving, discard) } else { remove(id) }
    }

    func remove(_ id: UUID) {
        guard entries[id] != nil else { return }
        entries.removeValue(forKey: id)
    }

    @discardableResult func discard() -> Bool {
        guard !saving else { return false }
        guard !entries.isEmpty else { return true }
        let actions = entries.values.map { $0.discard }
        entries.removeAll()
        for action in actions { action() }
        return true
    }
}

/// Pages and sheets on top of a Settings page. While one is open, the settings
/// layout keeps its current stack instead of rebuilding it on a resize.
@MainActor @Observable
final class OCPageStack {
    @MainActor
    final class Scope {
        private let token = UUID()
        private weak var stack: OCPageStack?

        func update(in stack: OCPageStack?, pushed: Bool) {
            if self.stack !== stack {
                self.stack?.closed(token)
                self.stack = stack
            }
            if pushed { stack?.opened(token) } else { stack?.closed(token) }
        }

        isolated deinit { stack?.closed(token) }
    }

    private var tokens: Set<UUID> = []
    var isPushed: Bool { !tokens.isEmpty }

    func opened(_ token: UUID) { tokens.insert(token) }
    func closed(_ token: UUID) { tokens.remove(token) }
}

private struct OCPageItem<Item: Identifiable>: Hashable {
    let value: Item

    static func == (left: Self, right: Self) -> Bool { left.value.id == right.value.id }
    func hash(into hasher: inout Hasher) { hasher.combine(value.id) }
}

extension View {
    /// Opens a page on top of this one for as long as there is an item.
    /// Not for use inside a lazy stack or grid, where a page may never open.
    func ocPage<Item: Identifiable, Page: View>(_ item: Binding<Item?>, onClose: @escaping () -> Void = {},
                                                @ViewBuilder page: @escaping (Item) -> Page) -> some View {
        modifier(OCPageStackMember(item: item))
            .navigationDestination(item: Binding<OCPageItem<Item>?>(
                get: { item.wrappedValue.map { OCPageItem(value: $0) } },
                set: { item.wrappedValue = $0?.value }
            )) { page($0.value) }
            .onChange(of: item.wrappedValue?.id) { _, id in if id == nil { onClose() } }
    }

    /// A screen that can open as a page inside Settings, or in a window of its own elsewhere.
    @ViewBuilder func ocStack(unless isPage: Bool) -> some View {
        if isPage { self } else { NavigationStack { self } }
    }

    @ViewBuilder func ocEscapeGoesBack(if isPage: Bool, unless busy: Bool, perform: @escaping () -> Void) -> some View {
        if isPage { ocOnEscape(!busy, perform: perform) } else { self }
    }

    /// A page with something to lose. Once anything changed, Back becomes Cancel and asks first.
    func ocEditingPage(changed: Bool, busy: Bool, showsCancel: Bool = false, discard: @escaping () -> Void = {}) -> some View {
        modifier(OCEditingPage(changed: changed, busy: busy, showsCancel: showsCancel, discard: discard))
    }

    func ocDiscardQuestion(_ isPresented: Binding<Bool>, discard: @escaping () -> Void) -> some View {
        confirmationDialog("Discard your changes?", isPresented: isPresented, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive, action: discard)
            Button("Keep editing", role: .cancel) {}
        }
    }
}

/// A native link whose destination belongs to the current Settings stack.
struct OCPageLink<Destination: View, Label: View>: View {
    let destination: Destination
    let label: Label

    init(@ViewBuilder destination: () -> Destination, @ViewBuilder label: () -> Label) {
        self.destination = destination()
        self.label = label()
    }

    var body: some View {
        NavigationLink { destination.ocTracksSubpage() } label: { label }
    }
}

extension View {
    func ocTracksSubpage() -> some View { modifier(OCTrackedSubpage()) }

    /// Keeps the Settings layout steady while a sheet or cover is presented.
    func ocHoldsLayout(while presented: Bool) -> some View { modifier(OCLayoutHold(presented: presented)) }
}

private struct OCLayoutHold: ViewModifier {
    let presented: Bool
    @Environment(OCPageStack.self) private var stack: OCPageStack?
    @State private var scope = OCPageStack.Scope()

    func body(content: Content) -> some View {
        content.onChange(of: presented, initial: true) { _, holds in
            scope.update(in: stack, pushed: holds)
        }
    }
}

private struct OCTrackedSubpage: ViewModifier {
    @Environment(OCPageStack.self) private var stack: OCPageStack?
    @State private var scope: OCPageStack.Scope?

    func body(content: Content) -> some View {
        // A destination can disappear under a deeper push without leaving the stack.
        // Keep the token only in the mounted destination, not the link's input value.
        content.onAppear {
            guard let stack else { return }
            let current = scope ?? OCPageStack.Scope()
            scope = current
            current.update(in: stack, pushed: true)
        }
    }
}

private struct OCPageStackMember<Item: Identifiable>: ViewModifier {
    let item: Binding<Item?>
    @Environment(OCPageStack.self) private var stack: OCPageStack?
    @State private var scope = OCPageStack.Scope()

    func body(content: Content) -> some View {
        content.onChange(of: item.wrappedValue?.id, initial: true) { _, id in
            // The presenting view disappears when its destination is pushed.
            // Only the pop (or removal of its view state) ends this scope.
            scope.update(in: stack, pushed: id != nil)
        }
    }
}

enum OCEditorExit: Equatable {
    case dismiss, ask, wait

    init(changed: Bool, busy: Bool) {
        if busy { self = .wait }
        else if changed { self = .ask }
        else { self = .dismiss }
    }
}

private struct OCEditingPage: ViewModifier {
    let changed: Bool
    let busy: Bool
    let showsCancel: Bool
    let discard: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(OCOpenEdit.self) private var edit: OCOpenEdit?
    @State private var scope = OCOpenEdit.Scope()
    @State private var asking = false

    #if os(macOS)
    // A window over the app has no place for buttons at its top. This is beside Save.
    private let leading = ToolbarItemPlacement.cancellationAction
    #else
    private let leading = ToolbarItemPlacement.topBarLeading
    #endif

    private var exit: OCEditorExit { .init(changed: changed, busy: busy) }

    private func leave() {
        switch exit {
        case .dismiss: dismiss()
        case .ask: asking = true
        case .wait: break
        }
    }

    func body(content: Content) -> some View {
        scope.discard = discard
        return content
            .navigationBarBackButtonHidden(exit != .dismiss)
            .toolbar {
                if showsCancel || exit != .dismiss {
                    ToolbarItem(placement: leading) {
                        // The page answers Escape itself. A Mac's Cancel would take the key and never give it back.
                        Button("Cancel", action: leave).keyboardShortcut(nil).disabled(exit == .wait)
                            .accessibilityIdentifier("editor.cancel")
                    }
                }
            }
            .interactiveDismissDisabled(exit != .dismiss)
            .ocOnEscape(perform: leave)
            .ocDiscardQuestion($asking) {
                scope.remove()
                discard()
                dismiss()
            }
            .onChange(of: changed, initial: true) { _, _ in sync() }
            .onChange(of: busy) { _, _ in sync() }
            .onAppear { sync() }
    }

    private func sync() {
        scope.update(in: edit, changed: changed, saving: busy) { [weak scope] in scope?.discard() }
    }
}
