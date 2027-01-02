import SwiftUI

/// The reactions on one text, just below its bubble. The owner's own takes itself back.
struct OCReactionPills: View {
    let agent: String?
    let owner: String?
    let remove: (() -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            if let agent {
                pill(agent, fill: palette.surface)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Unbound reacted \(agent)")
                    .accessibilityIdentifier("message.reaction.agent")
            }
            if let owner {
                Button { remove?() } label: {
                    // The target is larger than the pill it shows.
                    pill(owner, fill: palette.userBubble).padding(7).contentShape(Rectangle()).padding(-7)
                }
                .buttonStyle(.plain).disabled(remove == nil)
                .accessibilityLabel("You reacted \(owner)")
                .accessibilityHint("Takes your reaction back")
                .accessibilityIdentifier("message.reaction.owner")
            }
        }
        .padding(.horizontal, 10)
        .animation(reduceMotion ? nil : .bouncy(duration: 0.28), value: [agent, owner])
    }

    private func pill(_ emoji: String, fill: Color) -> some View {
        Text(verbatim: emoji).font(.body)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .frame(minWidth: 38, minHeight: 32)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.8))
            // Separates the pill from the bubble it overlaps.
            .padding(2).background(palette.background, in: Capsule())
            .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
    }
}

/// The emoji palette in a reply's menu.
struct OCReactionMenuRow: View {
    let current: String?
    let question: Bool
    let react: (String) -> Void
    let more: () -> Void
    @AppStorage(OCRecentReactions.key) private var recent = OCRecentReactions()

    /// Menus are narrower on iPad, where a sixth item would push the plus off the edge.
    private static var shown: Int {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? OCReactions.quick - 1 : OCReactions.quick
        #else
        OCReactions.quick
        #endif
    }

    var body: some View {
        ControlGroup {
            ForEach(recent.row(Self.shown, question: question), id: \.self) { emoji in
                Toggle(isOn: Binding(get: { current == emoji }, set: { _ in react(emoji) })) {
                    Label { Text(verbatim: emoji) } icon: { OCEmojiImage.image(emoji) }
                }
                .accessibilityIdentifier("message.react." + emoji)
            }
            Button("More emoji", systemImage: "plus", action: more)
                .accessibilityIdentifier("message.react.more")
        }
        .controlGroupStyle(.palette)
        // A row of choices would otherwise stay open after a tap.
        .menuActionDismissBehavior(.enabled)
    }
}

extension EnvironmentValues {
    @Entry var ocReactionTranscriptExposed = true
}

extension View {
    func ocReactionPopover(isPresented: Binding<Bool>, current: String?, press: OCPress, key: String,
                           canReact: Bool, react: @escaping (String) -> Void) -> some View {
        modifier(OCReactionPopover(isPresented: isPresented, current: current, press: press, key: key,
                                   canReact: canReact, react: react))
    }
}

private struct OCReactionPopover: ViewModifier {
    @Binding var isPresented: Bool
    let current: String?
    let press: OCPress
    let key: String
    let canReact: Bool
    let react: (String) -> Void
    @Environment(\.ocOpenedParts) private var openedParts
    @Environment(\.ocOutOfSight) private var outOfSight
    @Environment(\.ocReactionTranscriptExposed) private var transcriptExposed
    @State private var anchor: UnitPoint?
    @State private var hold: UUID?

    private var allowed: Bool { canReact && transcriptExposed && !outOfSight }

    func body(content: Content) -> some View {
        content
            .background {
                // Only ask for geometry on the way into the picker. In particular,
                // idle transcript rows must not record frames during layout or scrolling.
                if allowed, isPresented, anchor == nil {
                    GeometryReader { proxy in
                        Color.clear.onAppear {
                            let bubble = CGRect(origin: .zero, size: proxy.size)
                            let viewport = proxy.bounds(of: .scrollView(axis: .vertical))
                            let visible = OCPress.visibleAnchor(of: bubble, in: viewport) ?? .center
                            #if os(iOS)
                            if !UIAccessibility.isVoiceOverRunning,
                               let touch = press.anchor(in: key), let viewport,
                               viewport.contains(CGPoint(x: touch.x * bubble.width, y: touch.y * bubble.height)) {
                                anchor = touch
                                return
                            }
                            #endif
                            anchor = visible
                        }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .popover(isPresented: Binding(get: { allowed && isPresented && anchor != nil },
                                          set: { if !$0 { dismiss() } }),
                     attachmentAnchor: .point(anchor ?? .center)) {
                OCReactionGrid(current: current) { emoji in
                    guard allowed, isPresented else { return }
                    dismiss()
                    react(emoji)
                }
                .presentationCompactAdaptation(.popover)
            }
            .onChange(of: isPresented, initial: true) { _, showing in
                if showing, allowed {
                    guard hold == nil else { return }
                    let id = UUID()
                    hold = id
                    openedParts?.setReactionPicker(id, open: true)
                } else {
                    dismiss()
                }
            }
            .onChange(of: allowed) { _, allowed in if !allowed { dismiss() } }
            .onDisappear { dismiss() }
    }

    private func dismiss() {
        if isPresented { isPresented = false }
        if anchor != nil { anchor = nil }
        if let hold {
            openedParts?.setReactionPicker(hold, open: false)
            self.hold = nil
        }
    }
}

/// Everything behind the plus.
struct OCReactionGrid: View {
    let current: String?
    let react: (String) -> Void
    @Environment(\.duetPalette) private var palette
    #if os(macOS)
    private static let size: CGFloat = 36
    #else
    private static let size: CGFloat = 46
    #endif

    private static let spacing: CGFloat = 2, margin: CGFloat = 10

    private static func length(_ count: Int) -> CGFloat {
        CGFloat(count) * size + CGFloat(count - 1) * spacing + 2 * margin
    }

    /// The popover is lower than the grid when a long message, the keyboard or a short screen leaves it little room,
    /// and narrower when it sits beside the message. Fewer columns keep every emoji whole at any width.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            columns(6)
            columns(5)
            columns(4)
            columns(3)
            columns(2)
            columns(1)
        }
    }

    private func columns(_ count: Int) -> some View {
        let height = Self.length((OCReactions.choices.count + count - 1) / count)
        return ScrollView { grid(count) }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .frame(width: Self.length(count))
            .frame(idealHeight: height, maxHeight: height)
    }

    private func grid(_ count: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.size), spacing: Self.spacing), count: count), spacing: Self.spacing) {
            ForEach(OCReactions.choices, id: \.self) { emoji in
                Button { react(emoji) } label: {
                    Text(verbatim: emoji).font(.system(size: Self.size * 0.56))
                        .frame(width: Self.size, height: Self.size)
                        .background(current == emoji ? palette.userBubble : .clear, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(current == emoji ? .isSelected : [])
                .accessibilityIdentifier("message.react." + emoji)
            }
        }
        .padding(Self.margin)
    }
}

/// System menus only show pictures in a row of choices, so each emoji is drawn as one.
@MainActor
private enum OCEmojiImage {
    private static let side: CGFloat = 24
    #if os(macOS)
    private static var drawn: [String: NSImage] = [:]
    #else
    private static var drawn: [String: UIImage] = [:]
    #endif

    static func image(_ emoji: String) -> Image {
        #if os(macOS)
        let picture = drawn[emoji] ?? NSImage(size: NSSize(width: side, height: side), flipped: false) { box in
            let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: side * 0.8)])
            let size = text.size()
            text.draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2))
            return true
        }
        drawn[emoji] = picture
        return Image(nsImage: picture).renderingMode(.original)
        #else
        let picture = drawn[emoji] ?? UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            let text = NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: side * 0.84)])
            let size = text.size()
            text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
        }.withRenderingMode(.alwaysOriginal)
        drawn[emoji] = picture
        return Image(uiImage: picture).renderingMode(.original)
        #endif
    }
}

#if os(macOS)
/// The buttons beside a message under the pointer: a smile that opens a reply's own menu, and Reply.
/// A right-click on an agent's selectable text opens the system's text menu, so both need a place of their own.
struct OCMessageHover<Items: View>: ViewModifier {
    let enabled: Bool
    let canReact: Bool
    let mine: Bool
    let reply: () -> Void
    @ViewBuilder let items: () -> Items
    @State private var over = false
    @FocusState private var focused: Bool
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content
            .overlay(alignment: mine ? .topLeading : .topTrailing) {
                HStack(spacing: 2) {
                    if enabled, canReact {
                        Menu(content: items) { circle("React", icon: "face.smiling") }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .focused($focused)
                            .opacity(over || focused ? 1 : 0)
                            .help("React to this message")
                            .accessibilityIdentifier("message.react")
                    }
                    if enabled, over {
                        Button(action: reply) { circle("Reply", icon: "arrowshape.turn.up.left") }
                            .buttonStyle(.plain)
                            .help("Reply to this message")
                            // The message's own menu has the same action.
                            .accessibilityHidden(true)
                    } else {
                        Color.clear.frame(width: 32, height: 32).allowsHitTesting(false)
                    }
                }
                .padding(6)
            }
            .contentShape(Rectangle())
            .onHover { over = $0 }
    }

    private func circle(_ title: LocalizedStringKey, icon: String) -> some View {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
            .font(.callout)
            .foregroundStyle(palette.muted)
            .frame(width: 32, height: 32)
            .background(palette.surface, in: Circle())
            .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.75))
            .contentShape(Circle())
    }
}
#endif
