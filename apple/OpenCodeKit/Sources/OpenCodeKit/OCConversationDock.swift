import SwiftUI

enum DuetTab: String, Identifiable {
    var id: Self { self }
    case chat, tasks, make, sessions
    var isSidebarPlace: Bool { self == .make || self == .sessions }
    var title: String {
        switch self {
        case .chat: "Chat"
        case .tasks: "Tasks"
        case .make: "Artifacts"
        case .sessions: "Computer"
        }
    }
}

/// Keep the same sheet motif on the portrait bar and the folded phone's
/// side rail. The gap between sheets stays clear on every selected tint.
struct DuetDockGlyph: View {
    let tab: DuetTab
    let selected: Bool

    var body: some View {
        switch tab {
        case .chat: Image(systemName: selected ? "message.fill" : "message")
        case .tasks: Image(systemName: "checklist")
        case .sessions: Image(systemName: "laptopcomputer")
        case .make:
            let sheet = selected ? "rectangle.portrait.fill" : "rectangle.portrait"
            ZStack {
                Image(systemName: sheet).rotationEffect(.degrees(7)).offset(x: 3.5, y: -2)
                Image(systemName: "rectangle.portrait.fill")
                    .scaleEffect(1.17).rotationEffect(.degrees(-6)).offset(x: -3.5, y: 2)
                    .blendMode(.destinationOut)
                Image(systemName: sheet).rotationEffect(.degrees(-6)).offset(x: -3.5, y: 2)
            }
            .font(.system(size: 17, weight: .medium))
            .compositingGroup()
        }
    }
}

private struct DockTabButton<Label: View>: View {
    let tab: DuetTab
    let title: String
    @Binding var selection: DuetTab
    let badge: (DuetTab) -> Int
    @ViewBuilder let label: (Bool, Int) -> Label

    var body: some View {
        Button { selection = tab } label: { label(selection == tab, badge(tab)) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityIdentifier("dock." + tab.rawValue)
            .accessibilityValue(tab == .tasks ? DuetFloatingTabBar.openTaskText(badge(tab)) : DuetFloatingTabBar.pendingText(badge(tab)))
            .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

/// The folded phone and tablet dock keep three 48pt hit rows in a 153pt
/// capsule. Computer has its own 48pt circular button.
struct DuetVerticalFloatingDock: View {
    @Binding var selection: DuetTab
    let badge: (DuetTab) -> Int
    /// Smaller steps where a page's own buttons share the column. Each stays 44 points high.
    var compact = false
    private var step: CGFloat { compact ? 44 : 48 }

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var shell: Color {
        palette.surface.opacity(reduceTransparency ? 1 : 0.94)
    }

    private var selectedFill: Color {
        palette.theme == .unbound ? palette.subtle : palette.selectedDock
    }

    var body: some View {
        let pending = badge(.sessions)
        VStack(spacing: compact ? 5 : 7) {
            VStack(spacing: 0) {
                dockItem(.chat, label: "Chat")
                dockItem(.tasks, label: "Tasks")
                dockItem(.make, label: "Artifacts")
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 4.5)
            .background(shell, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.65))
            .compositingGroup()
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 5, y: 1)

            Button {
                selection = .sessions
            } label: {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(selection == .sessions ? palette.ink : palette.muted)
                    .frame(width: step, height: step)
                    .background(selection == .sessions ? selectedFill : shell, in: Circle())
                    .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.65))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 5, y: 1)
                    .overlay(alignment: .topTrailing) { countBadge(pending) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Computer")
            .accessibilityIdentifier("dock.computer")
            .accessibilityValue(DuetFloatingTabBar.pendingText(pending))
            .accessibilityAddTraits(selection == .sessions ? .isSelected : [])
        }
    }

    private func dockItem(_ tab: DuetTab, label: String) -> some View {
        DockTabButton(tab: tab, title: label, selection: $selection, badge: badge) { selected, count in
            DuetDockGlyph(tab: tab, selected: selected)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(selected ? palette.ink : palette.muted)
                .frame(width: 40, height: step - 2)
                .background(selected ? selectedFill : .clear, in: Capsule())
                .frame(width: 44, height: step)
                .overlay(alignment: .topTrailing) {
                    countBadge(count).offset(x: 0, y: 3)
                }
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func countBadge(_ count: Int) -> some View {
        if count > 0 {
            Text(count > 99 ? "99+" : String(count))
                .accessibilityHidden(true)
                .font(.caption2.bold().monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .fixedSize()
                .foregroundStyle(palette.badgeInk)
                .padding(.horizontal, 4)
                .frame(minWidth: 17, minHeight: 17)
                .background(palette.countFill, in: Capsule())
        }
    }
}

/// Compact phones keep identical destinations in a horizontal bar.
struct DuetFloatingTabBar: View {
    @Binding var selection: DuetTab
    let badge: (DuetTab) -> Int

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private static let pillTabs: [DuetTab] = [.chat, .tasks, .make]

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(Self.pillTabs) { tab in
                    tabButton(tab)
                }
            }
            .padding(5)
            .background(palette.surface.opacity(reduceTransparency ? 1 : colorScheme == .dark ? 0.95 : 0.97), in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 10, y: 3)

            Button {
                selection = .sessions
            } label: {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(selection == .sessions ? palette.ink : palette.muted)
                    .frame(width: 50, height: 50)
                    .background(
                        selection == .sessions ? palette.hover : palette.surface.opacity(reduceTransparency ? 1 : colorScheme == .dark ? 0.95 : 0.97),
                        in: Circle()
                    )
                    .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.75))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 10, y: 3)
                    .overlay(alignment: .topTrailing) {
                        countBadge(badge(.sessions), color: palette.countFill, offset: CGSize(width: 3, height: -3))
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Computer")
            .accessibilityIdentifier("dock.computer")
            .accessibilityValue(Self.pendingText(badge(.sessions)))
            .accessibilityAddTraits(selection == .sessions ? .isSelected : [])
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private func tabButton(_ tab: DuetTab) -> some View {
        DockTabButton(tab: tab, title: tab.title, selection: $selection, badge: badge) { isSelected, count in
            icon(for: tab, isSelected: isSelected)
                .overlay(alignment: .topTrailing) {
                    countBadge(count, color: palette.countFill, offset: CGSize(width: 8, height: -5))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(isSelected ? palette.selectedDock : .clear, in: Capsule())
                .contentShape(Capsule())
        }
    }

    private func icon(for tab: DuetTab, isSelected: Bool) -> some View {
        DuetDockGlyph(tab: tab, selected: isSelected)
            .font(.system(size: 18, weight: .regular))
            .foregroundStyle(isSelected ? palette.ink : palette.muted)
            .frame(width: 28, height: 28)
    }

    static func openTaskText(_ count: Int) -> String {
        count > 0 ? "\(count) open task\(count == 1 ? "" : "s")" : ""
    }

    /// VoiceOver always reads the exact count.
    static func pendingText(_ count: Int) -> String {
        count > 0 ? "\(count) need\(count == 1 ? "s" : "") you" : ""
    }

    @ViewBuilder
    private func countBadge(_ count: Int, color: Color, offset: CGSize) -> some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .accessibilityHidden(true)
                .font(.caption2.bold().monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .fixedSize()
                .foregroundStyle(palette.badgeInk)
                .padding(.horizontal, 4)
                .frame(minWidth: 18, minHeight: 18)
                .background(color, in: Capsule())
                .offset(offset)
        }
    }
}
