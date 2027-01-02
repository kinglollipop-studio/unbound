import Foundation
import SwiftUI

// MARK: - Shared Helpers

struct OCLearnTopBar: View {
    enum Leading: Equatable, Sendable { case none, back, menu, close }

    let title: String
    var crumb: String? = nil
    var leading: Leading = .none
    var onLeading: (() -> Void)? = nil
    var onHelp: (() -> Void)? = nil
    var onLater: (() -> Void)? = nil
    var laterTitle: String = "Later"

    @Environment(\.duetPalette) private var palette

    private var leadingSpec: (symbol: String, label: String, id: String)? {
        switch leading {
        case .none: nil
        case .back: ("chevron.left", String(localized: "Back"), "learn.back")
        case .menu: ("line.3.horizontal", String(localized: "Menu"), "learn.menu")
        case .close: ("xmark", String(localized: "Close"), "learn.close")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let onLeading, let spec = leadingSpec {
                    Button(action: onLeading) {
                        Image(systemName: spec.symbol).font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(palette.ink).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(spec.label).accessibilityIdentifier(spec.id)
                    .layoutPriority(1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.headline.weight(.semibold)).foregroundStyle(palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    if let crumb, !crumb.isEmpty {
                        Text(verbatim: crumb).font(.footnote).foregroundStyle(palette.muted)
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                if let onHelp {
                    Button(action: onHelp) {
                        Image(systemName: "questionmark.circle").font(.system(size: 19, weight: .regular))
                            .foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Help").accessibilityIdentifier("learn.help")
                    .layoutPriority(1)
                }
                if let onLater {
                    Button(action: onLater) {
                        Text(verbatim: laterTitle).font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(laterTitle).accessibilityIdentifier("learn.later")
                    .layoutPriority(1)
                }
            }
            .padding(.leading, leading != .none && onLeading != nil ? 8 : 16)
            .padding(.trailing, 12).padding(.vertical, 5).frame(minHeight: 54)
            Divider().overlay(palette.border).accessibilityHidden(true)
        }
        .background(palette.background)
    }
}

struct OCLearnScene: View {
    let place: OCLearnPlace
    var hidden: Bool = false

    @Environment(\.duetPalette) private var palette

    var body: some View {
        Color.clear
            .aspectRatio(400.0 / 216.0, contentMode: .fit)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: 230)
            .background(palette.subtle)
            .overlay { Image(place.sceneAsset, bundle: .module).resizable().scaledToFill() }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(hidden ? "" : place.sceneLabel)
            .accessibilityAddTraits(hidden ? [] : .isImage)
            .accessibilityHidden(hidden)
    }
}

struct OCLearnAuthorLine: View {
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            UnboundEmblemMedallion(size: 30).accessibilityHidden(true)
            Text("Unbound").font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
        }
        .accessibilityElement(children: .combine)
    }
}

struct OCLearnPrimaryButton: View {
    let label: String
    let systemImage: String?
    let identifier: String?
    let action: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ label: String, systemImage: String? = "arrow.right", identifier: String? = nil, action: @escaping () -> Void) {
        self.label = label; self.systemImage = systemImage; self.identifier = identifier; self.action = action
    }

    private var trailingIcon: Bool {
        systemImage == "arrow.right" || systemImage == "arrow.up.right" || systemImage == "chevron.right"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage, !trailingIcon {
                    Image(systemName: systemImage).font(.system(size: 16, weight: .semibold)).accessibilityHidden(true)
                }
                Text(verbatim: label).font(.body.weight(.semibold))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
                if let systemImage, trailingIcon {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .semibold)).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(isEnabled ? palette.primaryButtonForeground : palette.muted)
            .background(isEnabled ? palette.primaryButtonBackground : palette.subtle, in: Capsule())
            .overlay {
                if !isEnabled { Capsule().strokeBorder(palette.border).allowsHitTesting(false) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(OCReadableButtonStyle()).accessibilityLabel(label).learnIdentifier(identifier)
    }
}

struct OCLearnGhostButton: View {
    let title: String
    let identifier: String?
    let action: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ title: String, identifier: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.identifier = identifier; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.body.weight(.semibold))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(palette.ink)
                .background(palette.subtle, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel(title).learnIdentifier(identifier)
    }
}

struct OCLearnLinkButton: View {
    let title: String
    let identifier: String?
    let action: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ title: String, identifier: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.identifier = identifier; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
                .foregroundStyle(palette.accent)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).learnIdentifier(identifier)
    }
}

struct OCLearnHeroIcon: View {
    let systemImage: String
    @Environment(\.duetPalette) private var palette
    init(_ systemImage: String) { self.systemImage = systemImage }

    var body: some View {
        Image(systemName: systemImage).font(.system(size: 30, weight: .medium))
            .foregroundStyle(palette.accent).frame(width: 64, height: 64)
            .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct OCLearnSuccess: View {
    let text: String
    @Environment(\.duetPalette) private var palette
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark").accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ok)
        .accessibilityElement(children: .combine)
    }
}

struct OCLearnListRow: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    var ticked: Bool? = nil
    var chevron: Bool = false
    var endLabel: String? = nil
    var endColor: Color? = nil
    var showDivider: Bool = false
    var identifier: String? = nil
    var action: (() -> Void)? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            if showDivider { Divider().overlay(palette.border).accessibilityHidden(true) }
            if let action {
                Button(action: action) { rowContent }
                    .buttonStyle(.plain).accessibilityLabel(accessibilityText)
                    .accessibilityAddTraits(ticked == true ? .isSelected : [])
                    .learnIdentifier(identifier)
            } else {
                rowContent.accessibilityElement(children: .combine)
                    .accessibilityLabel(accessibilityText).learnIdentifier(identifier)
            }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            if let icon {
                Image(systemName: icon).font(.system(size: 18, weight: .medium)).foregroundStyle(palette.accent)
                    .frame(width: 36, height: 36)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
            }
            if let ticked { tickCircle(ticked) }
            let layout = dynamicTypeSize.isAccessibilitySize && endLabel != nil
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail, !detail.isEmpty {
                        Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let endLabel, !endLabel.isEmpty {
                    Text(verbatim: endLabel).font(.subheadline.weight(.semibold))
                        .foregroundStyle(endColor ?? palette.accent).fixedSize(horizontal: false, vertical: true)
                }
            }
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
    }

    @ViewBuilder
    private func tickCircle(_ ticked: Bool) -> some View {
        ZStack {
            if ticked {
                Circle().fill(palette.ok)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(palette.background)
            } else {
                Circle().strokeBorder(palette.muted, lineWidth: 1.5)
            }
        }
        .frame(width: 24, height: 24).accessibilityHidden(true)
    }

    private var accessibilityText: String {
        ([title, detail, endLabel] as [String?]).compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct OCLearnComposer: View {
    @Binding var text: String
    var placeholder: String = "Message General"
    let onSend: () -> Void
    var tip: String? = nil
    var onSkipTip: (() -> Void)? = nil
    var onTools: (() -> Void)? = nil
    var onMic: (() -> Void)? = nil
    var onVoice: (() -> Void)? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var trimmedEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var showsTipLine: Bool { (tip?.isEmpty == false) || onSkipTip != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsTipLine { tipLine }
            VStack(alignment: .leading, spacing: 4) {
                TextField(placeholder, text: $text, prompt: palette.composerPrompt(placeholder), axis: .vertical)
                    .font(.body).foregroundStyle(palette.ink).textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                    .tint(palette.accent).accessibilityIdentifier("learn.composer")
                    .onSubmit { if !trimmedEmpty { onSend() } }

                HStack(spacing: 2) {
                    if let onTools { iconButton("plus", label: String(localized: "Chat tools"), id: "learn.tools", action: onTools) }
                    Spacer(minLength: 0)
                    if let onMic { iconButton("mic", label: String(localized: "Dictate a message"), id: "learn.mic", action: onMic) }
                    if let onVoice { iconButton("waveform", label: String(localized: "Talk live"), id: "learn.voice", action: onVoice) }
                    Button(action: onSend) {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(trimmedEmpty ? palette.muted : palette.primaryButtonForeground)
                            .frame(width: 40, height: 40)
                            .background(trimmedEmpty ? palette.subtle : palette.primaryButtonBackground, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .buttonStyle(.plain).disabled(trimmedEmpty)
                    .accessibilityLabel("Send").accessibilityIdentifier("learn.send")
                }
                .padding(.horizontal, 6).padding(.bottom, 6)
            }
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 23, style: .continuous).strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false) }
            .shadow(color: palette.nightInk ? palette.background.opacity(0.35) : palette.ink.opacity(0.06), radius: 12, y: 3)
        }
        .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 15)
        .frame(maxWidth: 650).frame(maxWidth: .infinity).background(palette.background)
    }

    private var tipLine: some View {
        VStack(alignment: .trailing, spacing: 0) {
            if let tip, !tip.isEmpty {
                Text(verbatim: tip).font(.caption).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let onSkipTip {
                Button(action: onSkipTip) {
                    Text("Skip step").font(.caption.weight(.semibold)).foregroundStyle(palette.accent)
                        .fixedSize().padding(.vertical, 4).frame(minHeight: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Skip step").accessibilityIdentifier("learn.skip")
            }
        }
        .padding(.horizontal, 2)
    }

    private func iconButton(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                .foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityIdentifier(id)
    }
}

// MARK: - Private Visual Primitives

private extension View {
    @ViewBuilder
    func learnIdentifier(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}

private struct OCLearnHeading: View {
    let text: String
    @Environment(\.duetPalette) private var palette
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text).font(.system(.title, weight: .semibold)).tracking(-0.6)
            .foregroundStyle(palette.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct OCLearnMutedCopy: View {
    let text: String
    var font: Font = .body
    @Environment(\.duetPalette) private var palette
    init(_ text: String, font: Font = .body) { self.text = text; self.font = font }
    var body: some View {
        Text(verbatim: text).font(font).foregroundStyle(palette.muted)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }
}

private struct OCLearnSpinner: View {
    let label: String?
    @Environment(\.duetPalette) private var palette
    init(_ label: String? = nil) { self.label = label }
    var body: some View {
        Group { if let label { ProgressView(label) } else { ProgressView().accessibilityLabel("Working") } }
            .font(.subheadline).foregroundStyle(palette.muted).tint(palette.accent).frame(maxWidth: .infinity)
    }
}

private struct OCLearnCard<Content: View>: View {
    @Environment(\.duetPalette) private var palette
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false) }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct OCLearnNoteCard<Content: View>: View {
    @Environment(\.duetPalette) private var palette
    @ViewBuilder let content: Content
    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct OCLearnIssueLabel: View {
    let message: String
    @Environment(\.duetPalette) private var palette
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline).foregroundStyle(palette.warn).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityIdentifier("learn.issue")
    }
}

private struct OCLearnOwnerBubble: View {
    let text: String
    var selectable: Bool = false
    @Environment(\.duetPalette) private var palette
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: rowWidth > 0 ? rowWidth * 0.12 : 40)
            bubbleText.font(.body).foregroundStyle(palette.userBubbleInk)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 12).padding(.horizontal, 16)
                .background(
                    palette.userBubble,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 20, bottomLeadingRadius: 20,
                        bottomTrailingRadius: 4, topTrailingRadius: 20, style: .continuous
                    )
                )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(rowWidth - width) > 0.5 { rowWidth = width }
        }
    }

    @ViewBuilder
    private var bubbleText: some View {
        if selectable { Text(verbatim: text).textSelection(.enabled) } else { Text(verbatim: text) }
    }
}

private struct OCLearnSetupScaffold<Content: View>: View {
    let topBar: OCLearnTopBar
    var maxWidth: CGFloat = 600
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 28)
                    .frame(maxWidth: maxWidth, alignment: .leading).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.background.ignoresSafeArea())
    }
}

// MARK: - 1. Start Screen

struct OCLearnStartScreen: View {
    let place: OCLearnPlace
    @Binding var draft: String
    let onPlace: (OCLearnPlace) -> Void
    let onSkip: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void
    let onMenu: () -> Void
    let onSend: () -> Void
    let onTools: () -> Void
    let onMic: () -> Void
    let onVoice: () -> Void
    var issue: String? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(
                title: String(localized: "General"), crumb: String(localized: "First conversation"),
                leading: .menu, onLeading: onMenu, onHelp: onHelp, onLater: onLater
            )
            GeometryReader { space in
                let roomy = space.size.width >= 720 && !dynamicTypeSize.isAccessibilitySize
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            opening
                                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
                            if roomy { composer.padding(.bottom, 16) }
                        }
                        .frame(maxWidth: roomy ? 650 : 548, alignment: .leading).frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize).frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !roomy { composer }
                }
            }
            OCPrivacyPolicyLink(identifier: "learn.privacy")
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 4)
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var opening: some View {
        VStack(alignment: .leading, spacing: 14) {
            OCLearnScene(place: place)
            OCLearnAuthorLine().padding(.top, 4)
            OCLearnHeading(String(localized: "Let’s plan a day out."))
            OCLearnMutedCopy(String(localized: "Pick a place, then send the message below. Or type your own question."))
            placePicker.padding(.top, 2)
            if let issue, !issue.isEmpty { OCLearnIssueLabel(message: issue) }
        }
    }

    private var composer: some View {
        OCLearnComposer(
            text: $draft, onSend: onSend,
            tip: String(localized: "Unbound needs a connected computer and AI. Your AI plan may charge."),
            onSkipTip: onSkip, onTools: onTools, onMic: onMic, onVoice: onVoice
        )
    }

    private var placePicker: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            ForEach(OCLearnPlace.allCases) { option in
                let selected = option == place
                Button { onPlace(option) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: option.symbol)
                            .font(.subheadline.weight(selected ? .semibold : .regular)).accessibilityHidden(true)
                        Text(verbatim: option.title)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.85)
                            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                    }
                    .foregroundStyle(selected ? palette.accent : palette.ink)
                    .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(selected ? palette.accent : palette.border, lineWidth: 1).allowsHitTesting(false)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
                .buttonStyle(.plain).accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("learn.place." + option.rawValue)
            }
        }
    }
}

// MARK: - 2. Pair Screen

struct OCLearnPairScreen: View {
    @Binding var link: String
    let deviceLabel: String
    var canScan: Bool = true
    let busy: Bool
    var initiallyUsingLink = false
    var issue: String? = nil
    var onScan: (() -> Void)? = nil
    let onReview: () -> Void
    let onNewServer: () -> Void
    let onSample: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void

    @Environment(\.duetPalette) private var palette
    @State private var usingLink = false
    private var linkEmpty: Bool { link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        OCLearnSetupScaffold(
            topBar: OCLearnTopBar(title: String(localized: "Set up Unbound"), onHelp: onHelp, onLater: onLater)
        ) {
            OCLearnHeroIcon("desktopcomputer")
            OCLearnHeading(String(localized: "Connect your computer"))
            OCLearnMutedCopy(String(localized: "Unbound does the work on your computer. Use this \(deviceLabel) to send messages and see the results."))
            OCLearnNoteCard {
                OCLearnMutedCopy(
                    String(localized: "The computer shows a code and a link after setup. Or, on a device already connected, open Unbound’s Settings → Server → Pair another device."),
                    font: .subheadline
                )
            }
            if canScan, let onScan {
                OCLearnPrimaryButton(String(localized: "Scan the code"), systemImage: "qrcode", identifier: "learn.scan", action: onScan)
                    .disabled(busy)
                Button {
                    usingLink.toggle()
                } label: {
                    Label(usingLink ? "Hide link field" : "Use a link instead", systemImage: usingLink ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.accent)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(busy)
                .accessibilityIdentifier("learn.useLink")
            }
            if !canScan || usingLink {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pairing link").font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                    TextField("Pairing link", text: $link, prompt: palette.composerPrompt(String(localized: "Paste the full link")))
                        .font(.callout.monospaced()).foregroundStyle(palette.ink).textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .padding(.horizontal, 14).padding(.vertical, 12).frame(minHeight: 46)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false) }
                        .tint(palette.accent).accessibilityLabel("Pairing link").accessibilityIdentifier("learn.link")
                        .onSubmit { if !linkEmpty && !busy { onReview() } }
                    OCLearnMutedCopy(String(localized: "Copy the full link from either screen. Keep it private."), font: .footnote)
                    OCLearnPrimaryButton(String(localized: "Continue"), identifier: "learn.reviewLink", action: onReview)
                        .disabled(linkEmpty || busy)
                }
            }
            if busy { OCLearnSpinner(String(localized: "Connecting to your computer…")) }
            if let issue, !issue.isEmpty { OCLearnIssueLabel(message: issue) }
            OCLearnGhostButton(String(localized: "I haven’t set up a computer yet"), identifier: "learn.newServer", action: onNewServer)
            OCLearnLinkButton(String(localized: "Try the sample page"), identifier: "learn.sample", action: onSample)
        }
        .onAppear { usingLink = initiallyUsingLink }
    }
}

// MARK: - 3. Pair Review Screen

struct OCLearnPairReviewScreen: View {
    let address: String
    let busy: Bool
    var needsNewLink = false
    var issue: String? = nil
    let onPair: () -> Void
    let onChangeLink: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void

    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCLearnSetupScaffold(
            topBar: OCLearnTopBar(title: String(localized: "Set up Unbound"), onHelp: onHelp, onLater: onLater)
        ) {
            OCLearnHeroIcon("qrcode")
            OCLearnHeading(String(localized: "Is this your computer?"))
            OCLearnNoteCard {
                Text(verbatim: address).font(.callout.monospaced()).foregroundStyle(palette.ink)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("learn.reviewAddress")
            }
            OCLearnMutedCopy(String(localized: "Check that the address matches the other screen. Anyone using this device can open the chats and files Unbound can reach on that computer."))
            OCAIConsentNotice()
            if needsNewLink, !busy {
                OCLearnPrimaryButton(String(localized: "Use a new link"), action: onChangeLink)
            } else {
                OCLearnPrimaryButton(OCAIConsent.buttonTitle, identifier: "learn.pair", action: onPair)
                    .disabled(busy)
            }
            if busy { OCLearnSpinner(String(localized: "Connecting to your computer…")) }
            if let issue, !issue.isEmpty { OCLearnIssueLabel(message: issue) }
            if !needsNewLink {
                OCLearnLinkButton(String(localized: "Use another link"), action: onChangeLink).disabled(busy)
            }
        }
    }
}

// MARK: - 4. New Server Screen

struct OCLearnNewServerScreen: View {
    var initialOption: String? = nil
    let onLater: () -> Void
    let onBack: () -> Void
    let onHelp: () -> Void
    @Environment(\.duetPalette) private var palette
    @State private var expanded: String?

    var body: some View {
        OCLearnSetupScaffold(
            topBar: OCLearnTopBar(
                title: String(localized: "Set up Unbound"),
                leading: .back, onLeading: onBack, onHelp: onHelp, onLater: onLater
            )
        ) {
            OCLearnHeroIcon("desktopcomputer")
            OCLearnHeading(String(localized: "Set up your computer"))
            OCLearnMutedCopy(String(localized: "Unbound needs a computer that stays on. It does the work while you use your phone."))
            OCLearnMutedCopy(String(localized: "You’ll use Tailscale, a free app that connects your devices privately."), font: .subheadline)
            OCLearnCard {
                option("spare", title: String(localized: "Use a spare computer"),
                       detail: String(localized: "A Linux computer you can leave on. No rental fee."),
                       firstStep: String(localized: "Get a computer running Ubuntu 24.04 LTS or Debian 13. The guide lists which computers work."))
                Divider().overlay(palette.border).accessibilityHidden(true)
                option("rent", title: String(localized: "Rent a computer online"),
                       detail: String(localized: "Our DigitalOcean example is US$24/month. Check the price before renting."),
                       firstStep: String(localized: "Rent a computer with Ubuntu 24.04 LTS (Intel or AMD)."))
            }
            OCLearnMutedCopy(String(localized: "The install usually takes a few minutes. Allow extra time to connect your devices. Your AI plan is separate."), font: .footnote)
            OCLearnMutedCopy(String(localized: "Your phone can’t connect to the Mac app on its own."), font: .footnote)
        }
        .onAppear { expanded = initialOption }
    }

    private func option(_ id: String, title: String, detail: String, firstStep: String) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded == id }, set: { expanded = $0 ? id : nil })) {
            VStack(alignment: .leading, spacing: 10) {
                setupStep(1) { Text(verbatim: firstStep) }
                if let guide = OCBuildProfile.current.publicRepoFileURL("docs/first-server-setup.md") {
                    Link(destination: guide) {
                        setupStep(2) {
                            Text("Follow the setup guide on that computer. \(Image(systemName: "arrow.up.right"))")
                                .fontWeight(.semibold)
                        }
                        .padding(.vertical, 3)
                        .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .foregroundStyle(palette.accent).tint(palette.accent)
                    .accessibilityLabel("Step 2. Follow the setup guide on that computer.")
                } else {
                    setupStep(2) { Text("Follow the setup guide for your copy of Unbound.") }
                }
                setupStep(3) { Text("Scan the code it shows in Unbound, or paste the private link.") }
            }
            .foregroundStyle(palette.muted)
            .padding(.top, 10)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                OCLearnMutedCopy(detail, font: .footnote)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .padding(.horizontal, 16).padding(.vertical, 10).tint(palette.accent)
        .accessibilityIdentifier("learn.setup." + id)
    }

    private func setupStep<Copy: View>(_ number: Int, @ViewBuilder copy: () -> Copy) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).").monospacedDigit()
            copy().multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 5. Where Screen (macOS)

struct OCLearnWhereScreen: View {
    let busy: Bool
    var issue: String? = nil
    let onLocal: () -> Void
    let onRemote: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCLearnSetupScaffold(
            topBar: OCLearnTopBar(title: String(localized: "Set up Unbound"), onHelp: onHelp, onLater: onLater)
        ) {
            OCLearnHeroIcon("desktopcomputer")
            OCLearnHeading(String(localized: "Where should I work?"))
            OCLearnCard {
                OCLearnListRow(title: String(localized: "Use this Mac"),
                               detail: String(localized: "Work on this Mac while Unbound is open, without renting a computer."),
                               icon: "desktopcomputer", chevron: true, identifier: "learn.local", action: onLocal)
                OCLearnListRow(title: String(localized: "Another computer"),
                               detail: String(localized: "Connect to the computer that does the work so your devices can share the same chats and files."),
                               icon: "arrow.left.arrow.right", chevron: true, showDivider: true, identifier: "learn.remote", action: onRemote)
            }
            .disabled(busy)
            if busy { OCLearnSpinner(String(localized: "Getting this Mac ready…")) }
            if let issue, !issue.isEmpty { OCLearnIssueLabel(message: issue) }
            DisclosureGroup("Where are my chats kept?") {
                OCLearnMutedCopy(
                    String(localized: "Your chats are saved on the computer you choose. The AI you use receives what you send. On a new Mac setup, Unbound also keeps notes for future chats. Recent chat text may go to your AI provider to tidy the notes, and the provider may charge. Turn this off in Settings → Server → Advanced → Experiments → Shared home memory. This stops new recall; it doesn’t delete notes already saved."),
                    font: .subheadline
                ).padding(.top, 8)
            }
            .font(.subheadline.weight(.semibold)).tint(palette.accent)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - 6. Provider Screen

struct OCLearnProviderRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let detail: String
    let ready: Bool
}

struct OCLearnProviderScreen: View {
    let connectedNote: String?
    var serviceNames: [String] = []
    let providers: [OCLearnProviderRow]
    let busy: Bool
    let checking: Bool
    var issue: String? = nil
    let onChoose: (String) -> Void
    let onLocal: () -> Void
    let onOther: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void
    var failed: Bool = false
    var canChoose: Bool = true
    var onRetry: (() -> Void)? = nil

    @Environment(\.duetPalette) private var palette

    private var rowsEnabled: Bool { !busy && canChoose }

    var body: some View {
        OCLearnSetupScaffold(
            topBar: OCLearnTopBar(title: String(localized: "Set up Unbound"), onHelp: onHelp, onLater: onLater)
        ) {
            OCLearnHeroIcon("sparkles")
            OCLearnHeading(String(localized: "Choose your AI"))
            if let connectedNote, !connectedNote.isEmpty { OCLearnSuccess(connectedNote) }
            OCAIConsentServices(serviceNames: serviceNames)
            OCLearnMutedCopy(String(localized: "Run a model on your own computer or sign in to a provider."))
            if checking {
                OCLearnSpinner(String(localized: "Checking your AI providers…"))
            } else if busy {
                OCLearnSpinner()
            }
            if providers.isEmpty && !checking && !busy && !failed {
                if canChoose {
                    OCLearnMutedCopy(String(localized: "This server doesn’t list an AI provider yet. Open connections to add one."))
                } else {
                    OCLearnMutedCopy(String(localized: "Connect your computer to choose your AI."))
                }
            }
            OCLearnCard {
                OCLearnListRow(
                    title: String(localized: "Use a local model"), detail: String(localized: "No AI account needed"),
                    icon: "desktopcomputer", chevron: true, identifier: "learn.local-model", action: onLocal
                )
                .disabled(!rowsEnabled).opacity(rowsEnabled ? 1 : 0.45)
                ForEach(providers) { row in
                    OCLearnListRow(
                        title: row.name, detail: row.detail.isEmpty ? nil : row.detail,
                        endLabel: row.ready ? String(localized: "Ready") : String(localized: "Sign in"),
                        endColor: row.ready ? palette.ok : palette.accent,
                        showDivider: true, identifier: "learn.provider." + row.id,
                        action: { onChoose(row.id) }
                    )
                    .disabled(!rowsEnabled).opacity(rowsEnabled ? 1 : 0.45)
                }
                OCLearnListRow(
                    title: String(localized: "Other providers"),
                    chevron: true, showDivider: true, identifier: "learn.otherProviders", action: onOther
                )
                .disabled(!rowsEnabled).opacity(rowsEnabled ? 1 : 0.45)
            }
            if let issue, !issue.isEmpty { OCLearnIssueLabel(message: issue) }
            if failed, let onRetry {
                OCLearnLinkButton(String(localized: "Try again"), identifier: "learn.providerRetry", action: onRetry)
            }
            OCLearnMutedCopy(
                String(localized: "Online providers may charge for usage. Check their rates before sending."),
                font: .footnote
            )
            OCLearnLinkButton(String(localized: "Not now · keep my draft"), identifier: "learn.notNow", action: onLater)
        }
    }
}

// MARK: - 9. Sample Checklist Screen

struct OCLearnSampleChecklistScreen: View {
    let place: OCLearnPlace
    @Binding var people: Int
    let checks: Set<Int>
    let onToggle: (Int) -> Void
    let onChangePeople: (Int) -> Void
    let onConnect: () -> Void
    let onLater: () -> Void
    let onHelp: () -> Void
    let onMenu: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var items: [String] { place.checklist(people: people) }

    var body: some View {
        VStack(spacing: 0) {
            OCLearnTopBar(
                title: String(localized: "Try a sample"), crumb: String(localized: "No account needed"),
                leading: .menu, onLeading: onMenu, onHelp: onHelp, onLater: onLater
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    OCLearnScene(place: place)
                        .overlay(alignment: .topLeading) {
                            Text("Sample page").font(.footnote.weight(.semibold)).foregroundStyle(palette.ink)
                                .padding(.vertical, 5).padding(.horizontal, 10)
                                .background(palette.surface.opacity(0.92), in: Capsule())
                                .padding(12)
                        }
                    OCLearnHeading(place.pageTitle)
                    OCLearnMutedCopy(String(localized: "Add a friend and watch the list change. Tap an item as you pack it."))
                    peopleCounterRow
                    OCLearnCard {
                        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                            OCLearnListRow(
                                title: item, ticked: checks.contains(index),
                                showDivider: index > 0, identifier: "learn.tick.\(index)",
                                action: { onToggle(index) }
                            )
                        }
                    }
                    if checks.count == 4 { OCLearnSuccess(String(localized: "All packed.")) }
                    OCLearnMutedCopy(
                        String(localized: "To make your own list, connect your computer and AI. Your AI plan may charge."),
                        font: .footnote
                    )
                    OCLearnPrimaryButton(String(localized: "Back to connecting"), identifier: "learn.connectFromSample", action: onConnect)
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 28)
                .frame(maxWidth: 548, alignment: .leading).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var peopleCounterRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            Text("People").font(.body.weight(.semibold)).foregroundStyle(palette.ink)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: 12) {
                counterButton("minus", label: String(localized: "Fewer people"), id: "learn.people.less", disabled: people <= 1) {
                    let next = max(1, people - 1); people = next; onChangePeople(next)
                }
                Text(verbatim: String(people)).font(.body.weight(.bold)).monospacedDigit()
                    .foregroundStyle(palette.ink).frame(minWidth: 24).multilineTextAlignment(.center)
                    .accessibilityLabel(people == 1 ? String(localized: "1 person") : String(localized: "\(people) people"))
                counterButton("plus", label: String(localized: "More people"), id: "learn.people.more", disabled: people >= 12) {
                    let next = min(12, people + 1); people = next; onChangePeople(next)
                }
            }
        }
    }

    private func counterButton(_ symbol: String, label: String, id: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(disabled ? palette.muted : palette.ink)
                .frame(width: 44, height: 44).background(disabled ? palette.subtle : palette.surface, in: Circle())
                .overlay { Circle().strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(disabled)
        .accessibilityLabel(label).accessibilityIdentifier(id)
    }
}


// MARK: - First Reply Coach

/// Shown at the top of the real chat once the first reply has arrived.
struct OCLearnCoachBanner: View {
    let onGoals: () -> Void
    let onPause: () -> Void
    let onHelp: () -> Void

    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                OCLearnSuccess(String(localized: "First reply. You can ask a follow-up right here."))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Later", action: onPause)
                    .font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                    .frame(minHeight: 32).buttonStyle(.plain)
                    .accessibilityIdentifier("learn.later")
                Button(action: onHelp) {
                    Image(systemName: "questionmark.circle").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.muted).frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Help").accessibilityIdentifier("learn.help")
            }
            OCLearnPrimaryButton(String(localized: "Choose what to try next"), identifier: "learn.goals", action: onGoals)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .background(palette.surface)
    }
}
