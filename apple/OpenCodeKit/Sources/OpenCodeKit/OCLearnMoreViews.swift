import Foundation
import SwiftUI

// MARK: - 1. Goals Screen

struct OCLearnGoalsScreen: View {
    let items: [OCLearnGoalItem]
    let startTitle: String
    let onToggle: (String) -> Void
    let onStart: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(title: String(localized: "Getting started"), onHelp: onHelp)
            GeometryReader { space in
                let roomy = space.size.width >= 720 && !dynamicTypeSize.isAccessibilitySize
                VStack(spacing: 0) {
                    LearnMoreScroll(maxWidth: roomy ? 760 : 560) {
                        LearnMoreHeading(String(localized: "What do you want it to do?"))
                        Text("Pick what you want to try. Each guide tells you what you need.")
                            .font(.body).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                        if roomy {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12, alignment: .top),
                                                GridItem(.flexible(), alignment: .top)], spacing: 12) {
                                ForEach(items) { item in LearnMoreCard { goalRow(item, showDivider: false) } }
                            }
                        } else if !items.isEmpty {
                            LearnMoreCard {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    goalRow(item, showDivider: index > 0)
                                }
                            }
                        }
                        Text("You can try any of these later in Help.")
                            .font(.footnote).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                        if roomy { actions }
                    }
                    if !roomy {
                        LearnMoreBottomBar(maxWidth: 560, spacing: 6) { actions }
                    }
                }
            }
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var actions: some View {
        VStack(spacing: 6) {
            OCLearnPrimaryButton(startTitle, identifier: "learn.startGuides", action: onStart)
                .disabled(!items.contains(where: \.selected))
            OCLearnLinkButton(String(localized: "Go to chat"), identifier: "learn.goalsChat", action: onLater)
        }
    }

    private func goalRow(_ item: OCLearnGoalItem, showDivider: Bool) -> some View {
        let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = item.status?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasStatus = status?.isEmpty == false
        let layout = dynamicTypeSize.isAccessibilitySize && hasStatus
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        let label = ([item.title, detail, status] as [String?])
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")

        return VStack(spacing: 0) {
            if showDivider { Divider().overlay(palette.border).accessibilityHidden(true) }
            Button { onToggle(item.id) } label: {
                HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
                    LearnMoreCheckbox(selected: item.selected)
                        .padding(.top, dynamicTypeSize.isAccessibilitySize ? 2 : 0)
                    layout {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if let detail, !detail.isEmpty {
                                Text(verbatim: detail).font(.footnote).foregroundStyle(palette.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let status, !status.isEmpty {
                            Text(verbatim: status).font(.footnote.weight(.medium))
                                .foregroundStyle(learnGoalStatusIsReady(status) ? palette.ok : palette.muted)
                                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityValue(item.selected ? Text("Selected") : Text("Not selected"))
            .accessibilityIdentifier("learn.goal." + item.id)
        }
    }
}

// MARK: - 2. Guide Screen

struct OCLearnGuideScreen: View {
    let content: OCLearnGuideContent
    let busy: Bool
    let onAction: () -> Void
    let onSkip: () -> Void
    let onHelp: () -> Void
    var onLater: (() -> Void)? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progressFraction: CGFloat {
        guard content.stepCount > 0 else { return 1 }
        return CGFloat(min(1, max(0, Double(content.stepIndex + 1) / Double(content.stepCount))))
    }

    private var progressAccessibilityValue: String {
        let total = max(1, content.stepCount)
        let current = min(total, max(1, content.stepIndex + 1))
        return String(localized: "Step \(current) of \(total)")
    }

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(
                title: String(localized: "Setup guide"),
                crumb: content.stepCount > 1
                    ? String(localized: "Step \(content.stepIndex + 1) of \(content.stepCount)")
                    : nil,
                onHelp: onHelp,
                onLater: onLater
            )
            LearnMoreScroll(maxWidth: 600) {
                OCLearnHeroIcon(Self.heroSymbol(for: content.id))
                LearnMoreHeading(content.title)
                progressBar
                if let checkedNote = content.checkedNote, !checkedNote.isEmpty { OCLearnSuccess(checkedNote) }
                if !content.copy.isEmpty {
                    Text(verbatim: content.copy).font(.body).foregroundStyle(palette.ink)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
                if let note = content.note, !note.isEmpty {
                    LearnMoreNoteCard {
                        Text(verbatim: note).font(.subheadline).foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let footnote = content.footnote, !footnote.isEmpty {
                    Text(verbatim: footnote).font(.footnote).foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 8) {
                    if busy {
                        ProgressView().tint(palette.accent).frame(maxWidth: .infinity)
                            .accessibilityLabel(String(localized: "Working"))
                    }
                    OCLearnPrimaryButton(content.actionTitle, identifier: "learn.guideAction", action: onAction)
                        .disabled(busy)
                    OCLearnLinkButton(String(localized: "Skip this guide"), identifier: "learn.guideSkip", action: onSkip)
                }.padding(.top, 8)
            }
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var progressBar: some View {
        Capsule().fill(palette.subtle)
            .overlay(alignment: .leading) {
                GeometryReader { space in
                    Capsule().fill(palette.accent)
                        .frame(width: max(0, space.size.width * progressFraction))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: progressFraction)
                }
            }
            .clipShape(Capsule()).frame(height: 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "Guide progress"))
            .accessibilityValue(progressAccessibilityValue)
    }

    private static func heroSymbol(for id: String) -> String {
        switch id {
        case "worker": "wand.and.stars"
        case "voice": "waveform"
        case "alerts": "bell"
        case "phone": "iphone"
        case "mac": "desktopcomputer"
        case "share": "link"
        case "call": "phone"
        case "film": "film"
        case "mic": "mic"
        case "time": "clock"
        case "server": "server.rack"
        case "ai": "sparkles"
        default: "sparkles"
        }
    }
}

// MARK: - 3. Done Screen

struct OCLearnDoneScreen: View {
    /// True only when the app has really seen the result.
    let observed: Bool
    let proof: String
    let missing: String
    let primaryTitle: String
    let onPrimary: () -> Void
    let secondaryTitle: String
    let onSecondary: () -> Void
    let extraTitle: String?
    let onExtra: () -> Void
    let onHelp: () -> Void

    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(title: String(localized: "Setup guide"),
                          crumb: observed ? String(localized: "Result") : String(localized: "Next step"),
                          onHelp: onHelp)
            LearnMoreScroll(maxWidth: 520, bottomPadding: 28) {
                Image(systemName: observed ? "checkmark" : "clock")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(observed ? palette.ok : palette.muted).frame(width: 64, height: 64)
                    .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
                    .accessibilityHidden(true)
                LearnMoreHeading(observed ? String(localized: "It works.") : String(localized: "One more step"))
                Text(verbatim: observed ? proof : missing).font(.body).foregroundStyle(palette.ink)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 8) {
                    if !primaryTitle.isEmpty {
                        OCLearnPrimaryButton(primaryTitle, identifier: "learn.doneNext", action: onPrimary)
                    }
                    OCLearnLinkButton(secondaryTitle, identifier: "learn.doneBack", action: onSecondary)
                    if let extraTitle, !extraTitle.isEmpty {
                        OCLearnLinkButton(extraTitle, identifier: "learn.doneExtra", action: onExtra)
                    }
                }
                .padding(.top, 8)
            }
        }
        .background(palette.background.ignoresSafeArea())
    }
}

// MARK: - 4. Help Screen

struct OCLearnHelpScreen: View {
    /// All shared features, for Full feature set and search.
    let features: [OCLearnHelpFeature]
    /// The seven plain guide rows for the Guides tab.
    let guides: [OCLearnHelpFeature]
    let faq: [OCLearnHelpFAQ]
    let canResume: Bool
    let resumeLabel: String
    let onAsk: () -> Void
    let onResume: () -> Void
    let onReplay: () -> Void
    let onStart: (String) -> Void
    let onClose: (() -> Void)?

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var tab: HelpTab = .guides
    @State private var openFAQ: Set<String> = []

    init(
        features: [OCLearnHelpFeature], guides: [OCLearnHelpFeature], faq: [OCLearnHelpFAQ],
        canResume: Bool, resumeLabel: String,
        onAsk: @escaping () -> Void, onResume: @escaping () -> Void,
        onReplay: @escaping () -> Void, onStart: @escaping (String) -> Void,
        onClose: (() -> Void)? = nil
    ) {
        self.features = features; self.guides = guides; self.faq = faq
        self.canResume = canResume; self.resumeLabel = resumeLabel
        self.onAsk = onAsk; self.onResume = onResume; self.onReplay = onReplay; self.onStart = onStart
        self.onClose = onClose
    }

    private enum HelpTab: String, CaseIterable, Identifiable, Equatable, Sendable {
        case guides, faq, full
        var id: String { rawValue }
        var identifier: String { "learn.help.tab." + rawValue }
        var title: String {
            switch self {
            case .guides: String(localized: "Guides")
            case .faq: String(localized: "FAQ")
            case .full: String(localized: "Full feature set")
            }
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private var matchedFeatures: [OCLearnHelpFeature] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        return features.filter { feature in
            feature.title.lowercased().contains(q)
                || feature.fullTitle.lowercased().contains(q)
                || feature.summary.lowercased().contains(q)
                || feature.status.lowercased().contains(q)
                || feature.ask.contains(where: { $0.lowercased().contains(q) })
                || feature.steps.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private var matchedFAQ: [OCLearnHelpFAQ] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        return faq.filter { $0.question.lowercased().contains(q) || $0.answer.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(
                title: String(localized: "Help"), crumb: String(localized: "Settings"),
                leading: onClose != nil ? .close : .none, onLeading: onClose,
                onHelp: nil, onLater: nil
            )
            LearnMoreScroll(maxWidth: 560, topPadding: 20, bottomPadding: 28) {
                searchField
                quickActionsCard
                tabBar
                if !trimmedQuery.isEmpty { searchResultsSection } else { tabContent }
            }
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.body).foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField(
                "Search guides and FAQ", text: $query,
                prompt: palette.composerPrompt(String(localized: "Search guides and FAQ"))
            )
            .font(.body).foregroundStyle(palette.ink).textFieldStyle(.plain)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .padding(.vertical, 10).tint(palette.accent)
            .accessibilityLabel(String(localized: "Search guides and FAQ"))
            .accessibilityIdentifier("learn.help.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.body).foregroundStyle(palette.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Clear search"))
                .accessibilityIdentifier("learn.help.search.clear")
            }
        }
        .padding(.leading, 14).padding(.trailing, query.isEmpty ? 14 : 4).frame(minHeight: 46)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false)
        }
    }

    private var quickActionsCard: some View {
        LearnMoreCard {
            OCLearnListRow(
                title: String(localized: "Ask in chat"),
                detail: String(localized: "Type or say a question about Unbound."),
                icon: "bubble.left.and.bubble.right", chevron: true,
                identifier: "learn.help.ask", action: onAsk
            )
            if canResume {
                OCLearnListRow(
                    title: String(localized: "Resume tutorial"),
                    detail: resumeLabel.isEmpty ? nil : resumeLabel,
                    icon: "play.circle", chevron: true, showDivider: true,
                    identifier: "learn.help.resume", action: onResume
                )
            }
            OCLearnListRow(
                title: String(localized: "Replay tutorial"),
                detail: String(localized: "Keep your connections."),
                icon: "arrow.counterclockwise", chevron: true, showDivider: true,
                identifier: "learn.help.replay", action: onReplay
            )
        }
    }

    private var tabBar: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            ForEach(HelpTab.allCases) { option in
                let selected = trimmedQuery.isEmpty && tab == option
                Button { selectTab(option) } label: {
                    Text(verbatim: option.title).font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.75)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                        .padding(.horizontal, 10).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(selected ? palette.primaryButtonForeground : palette.ink)
                        .background(selected ? palette.primaryButtonBackground : palette.surface, in: Capsule())
                        .overlay {
                            if !selected {
                                Capsule().strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain).accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(option.identifier)
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .guides: guidesSection(guides)
        case .faq: faqSection(faq)
        case .full: fullFeatureSection
        }
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        let featureHits = matchedFeatures
        let faqHits = matchedFAQ
        if featureHits.isEmpty && faqHits.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                LearnMoreSectionHeading(String(localized: "No matches"))
                Text(verbatim: String(localized: "Try “phone”, “voice” or “worker”."))
                    .font(.body).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                OCLearnPrimaryButton(String(localized: "Ask in chat"), identifier: "learn.help.noMatchesAsk", action: onAsk)
                OCLearnLinkButton(String(localized: "Clear search"), identifier: "learn.help.clearSearch", action: { query = "" })
            }
            .padding(.top, 4)
        } else {
            if !featureHits.isEmpty { guidesSection(featureHits) }
            if !faqHits.isEmpty { faqSection(faqHits) }
        }
    }

    private func guidesSection(_ list: [OCLearnHelpFeature]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            LearnMoreSectionHeading(String(localized: "Setup guides"))
            if !list.isEmpty {
                LearnMoreCard {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, feature in
                        guideFeatureRow(feature, showDivider: index > 0)
                    }
                }
            }
        }
    }

    private func guideFeatureRow(_ feature: OCLearnHelpFeature, showDivider: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return VStack(spacing: 0) {
            if showDivider { Divider().overlay(palette.border).accessibilityHidden(true) }
            Button { onStart(feature.id) } label: {
                layout {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: feature.title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if !feature.status.isEmpty {
                            Text(verbatim: feature.status).font(.footnote)
                                .foregroundStyle(feature.ready ? palette.ok : palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !feature.actionLabel.isEmpty {
                        Text(verbatim: feature.actionLabel).font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.accent).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([feature.title, feature.status, feature.actionLabel].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityHint(feature.fullTitle)
            .accessibilityIdentifier("learn.help.feature." + feature.id)
        }
    }

    private func faqSection(_ list: [OCLearnHelpFAQ]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            LearnMoreSectionHeading(String(localized: "Frequently asked questions"))
            if !list.isEmpty {
                LearnMoreCard {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                        faqRow(item, showDivider: index > 0)
                    }
                }
            }
        }
    }

    private func faqRow(_ item: OCLearnHelpFAQ, showDivider: Bool) -> some View {
        let isOpen = openFAQ.contains(item.id)
        return VStack(alignment: .leading, spacing: 0) {
            if showDivider { Divider().overlay(palette.border).accessibilityHidden(true) }
            Button { toggleFAQ(item.id) } label: {
                HStack(alignment: .center, spacing: 12) {
                    Text(verbatim: item.question).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold)).foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(item.question)
            .accessibilityValue(isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
            .accessibilityIdentifier("learn.help.faq." + item.id)

            if isOpen {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: item.answer).font(.subheadline).foregroundStyle(palette.muted)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    if !item.featureID.isEmpty {
                        let actionTitle = item.featureID == "sample"
                            ? String(localized: "Open the demo") : String(localized: "Read the guide")
                        Button { onStart(item.featureID) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(verbatim: actionTitle)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                Image(systemName: "arrow.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                            }
                            .font(.subheadline.weight(.semibold)).foregroundStyle(palette.accent)
                            .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(actionTitle)
                        .accessibilityIdentifier("learn.help.faq.guide." + item.id)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }

    private var fullFeatureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            LearnMoreSectionHeading(String(localized: "Full feature set"))
            if !features.isEmpty {
                LearnMoreCard {
                    ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                        fullFeatureRow(feature, showDivider: index > 0)
                    }
                }
            }
        }
    }

    private func fullFeatureRow(_ feature: OCLearnHelpFeature, showDivider: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return VStack(spacing: 0) {
            if showDivider { Divider().overlay(palette.border).accessibilityHidden(true) }
            Button { onStart(feature.id) } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: feature.ready ? "checkmark.circle.fill" : "info.circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(feature.ready ? palette.ok : palette.muted)
                        .padding(.top, 2).accessibilityHidden(true)
                    layout {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: feature.title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if !feature.summary.isEmpty {
                                Text(verbatim: feature.summary).font(.footnote).foregroundStyle(palette.muted)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if !feature.status.isEmpty {
                            Text(verbatim: feature.status).font(.footnote.weight(.medium))
                                .foregroundStyle(feature.ready ? palette.ok : palette.muted)
                                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([feature.title, feature.status, feature.summary].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityIdentifier("learn.help.full." + feature.id)
        }
    }

    private func selectTab(_ option: HelpTab) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            tab = option
            if !query.isEmpty { query = "" }
        }
    }

    private func toggleFAQ(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            if openFAQ.contains(id) { openFAQ.remove(id) } else { openFAQ.insert(id) }
        }
    }
}

// MARK: - Private Visual Primitives

private struct LearnMoreScroll<Content: View>: View {
    let maxWidth: CGFloat
    var topPadding: CGFloat = 24
    var bottomPadding: CGFloat = 24
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content }
                .padding(.horizontal, 20).padding(.top, topPadding).padding(.bottom, bottomPadding)
                .frame(maxWidth: maxWidth, alignment: .leading).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LearnMoreHeading: View {
    let text: String
    @Environment(\.duetPalette) private var palette
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text).font(.system(.title, weight: .semibold)).tracking(-0.6)
            .foregroundStyle(palette.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct LearnMoreSectionHeading: View {
    let text: String
    @Environment(\.duetPalette) private var palette
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text).font(.headline.weight(.semibold))
            .foregroundStyle(palette.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct LearnMoreCard<Content: View>: View {
    @Environment(\.duetPalette) private var palette
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct LearnMoreNoteCard<Content: View>: View {
    @Environment(\.duetPalette) private var palette
    @ViewBuilder let content: Content
    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct LearnMoreBottomBar<Content: View>: View {
    let maxWidth: CGFloat
    let spacing: CGFloat
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(palette.border).accessibilityHidden(true)
            VStack(spacing: spacing) { content }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 14)
                .frame(maxWidth: maxWidth).frame(maxWidth: .infinity)
                .background(palette.background)
        }
    }
}

private struct LearnMoreCheckbox: View {
    let selected: Bool
    @Environment(\.duetPalette) private var palette
    var body: some View {
        ZStack {
            if selected {
                RoundedRectangle(cornerRadius: 5).fill(palette.ok)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(palette.background)
            } else {
                RoundedRectangle(cornerRadius: 5).strokeBorder(palette.muted, lineWidth: 1.5)
            }
        }
        .frame(width: 24, height: 24).accessibilityHidden(true)
    }
}

private func learnGoalStatusIsReady(_ status: String) -> Bool {
    let s = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("not ") || s.contains("needs ") || s == "off" { return false }
    return s == "ready" || s.hasPrefix("ready") || s == "done" || s == "on"
        || s == "connected" || s == "tried" || s == "set up"
        || s.hasPrefix("already ") || s.contains("works right")
}
