import SwiftUI

struct OCMockupReviewDock: View {
    let version: OCMockupReview.Version
    let latest: Int
    let current: Bool
    let changing: Bool
    let choice: String?
    let verified: Bool
    let sending: Bool
    let problem: String?
    var hasComments = false
    let change: () -> Void
    let requestChanges: () -> Void
    let approve: () -> Void
    let backToLatest: () -> Void
    let select: (OCMockupReview.Option) -> Void

    @Environment(\.duetPalette) private var palette
    @AccessibilityFocusState private var focusPrompt: Bool

    private var picked: OCMockupReview.Option? {
        version.options.first { $0.label == choice }
    }

    private var needsChoice: Bool { !version.options.isEmpty && picked == nil }

    var body: some View {
        OCArtifactDock {
            VStack(spacing: 8) {
                if let problem {
                    Text(problem).font(.subheadline).foregroundStyle(palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !current || version.number != latest {
                    if version.status == .approved { approved }
                    else { Text("Earlier version · v\(version.number)") }
                    OCMockupDockButton("Back to version \(latest)", style: .main, action: backToLatest)
                } else if version.status == .changes {
                    Text("Changes requested · v\(version.number)").fontWeight(.semibold)
                    if hasComments {
                        OCMockupDockButton("Review comments", action: requestChanges).disabled(sending)
                    }
                } else if version.status == .approved && !changing && !hasComments {
                    OCMockupDockRow {
                        approved.frame(maxWidth: .infinity, alignment: .leading)
                        OCMockupDockButton("Change", expands: false, action: change).disabled(sending)
                    }
                } else {
                    decision
                }
            }
        }
        .accessibilityIdentifier("artifacts.mockup.review")
        .onChange(of: changing, initial: true) { _, opened in
            if opened { focusPrompt = true }
        }
        .onChange(of: problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }

    private var approved: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "checkmark").accessibilityHidden(true)
            if let saved = version.choice {
                Text("Approved · v\(version.number) · \(saved)")
            } else {
                Text("Approved · v\(version.number)")
            }
        }
        .fontWeight(.semibold)
        .foregroundStyle(palette.ok)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var decision: some View {
        VStack(spacing: 8) {
            if !version.options.isEmpty {
                options.disabled(sending)
            }
            Text(needsChoice ? "Choose a layout to approve." : "Build version \(version.number) as shown?")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($focusPrompt)
            if sending {
                ProgressView("Sending approval…").font(.subheadline)
            } else if !verified && !needsChoice && problem == nil {
                ProgressView("Checking version…").font(.subheadline)
            }
            OCMockupDockRow {
                OCMockupDockButton(hasComments ? "Review comments" : "Ask for changes", action: requestChanges)
                    .disabled(sending)
                    .accessibilityIdentifier("artifacts.review.changes")
                OCMockupDockButton(approveTitle, style: .main, action: approve)
                    .disabled(!verified || needsChoice || sending || hasComments)
                    .accessibilityIdentifier("artifacts.review.approve")
            }
        }
    }

    private var approveTitle: LocalizedStringKey {
        if let picked { return "Approve \(picked.label)" }
        return "Approve"
    }

    private var options: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 3) {
                ForEach(version.options) { option in
                    let selected = option == picked
                    OCMockupDockButton(Text(verbatim: option.label), style: .option(selected)) { select(option) }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(palette.subtle, in: .capsule)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Choose a layout")

            // Long names (or a narrow window) need a single control that can wrap.
            Menu {
                ForEach(version.options) { option in
                    Button { select(option) } label: {
                        if option == picked { Label(option.label, systemImage: "checkmark") }
                        else { Text(verbatim: option.label) }
                    }
                    .accessibilityAddTraits(option == picked ? .isSelected : [])
                }
            } label: {
                HStack(spacing: 8) {
                    if let picked { Text(verbatim: picked.label) }
                    else { Text("Choose a layout") }
                    Image(systemName: "chevron.down").accessibilityHidden(true)
                }
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .background(palette.subtle, in: .capsule)
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel("Choose a layout")
            .accessibilityValue(Text(verbatim: picked?.label ?? String(localized: "No layout selected")))
        }
    }
}

/// The review dock keeps its actions together but stacks them before any label clips.
struct OCMockupDockRow<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize { stacked }
        else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { content }
                stacked
            }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 6) { content }
    }
}

struct OCMockupDockButton: View {
    enum Style: Equatable { case secondary, main, text, option(Bool) }

    let title: Text
    let style: Style
    let role: ButtonRole?
    let expands: Bool
    let action: () -> Void

    @Environment(\.duetPalette) private var palette

    init(_ title: LocalizedStringKey, style: Style = .secondary, role: ButtonRole? = nil,
         expands: Bool = true, action: @escaping () -> Void) {
        self.init(Text(title), style: style, role: role, expands: expands, action: action)
    }

    init(_ title: Text, style: Style = .secondary, role: ButtonRole? = nil,
         expands: Bool = true, action: @escaping () -> Void) {
        (self.title, self.style, self.role, self.expands, self.action) = (title, style, role, expands, action)
    }

    private var ink: Color {
        switch style {
        case .main: palette.primaryButtonForeground
        case .text, .option(true): palette.accentInk
        default: role == .destructive ? .red : palette.ink
        }
    }

    private var fill: Color {
        switch style {
        case .main: palette.primaryButtonBackground
        case .secondary: palette.subtle
        case .option(true): palette.surface
        case .text, .option(false): .clear
        }
    }

    var body: some View {
        Button(role: role, action: action) {
            title.fontWeight(style == .option(false) ? .medium : .semibold)
                .foregroundStyle(ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, style == .text ? 4 : 10).padding(.vertical, 6)
                .frame(minWidth: 44, maxWidth: expands ? .infinity : nil, minHeight: 44)
                .background(fill, in: .capsule)
                .overlay {
                    if style == .option(true) {
                        Capsule().strokeBorder(palette.accentInk, lineWidth: 1).allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(OCDockButton())
    }
}
