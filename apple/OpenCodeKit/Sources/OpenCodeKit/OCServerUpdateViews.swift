import Foundation
import SwiftUI

struct OCServerUpdateBadge: View {
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Text("Update")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.accentInk)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(palette.accentSoft, in: Capsule())
            .fixedSize()
    }
}

/// A thin row above the composer. It appears once for each available version.
struct OCServerUpdateNotice: View {
    let review: () -> Void
    let dismiss: () -> Void
    @Environment(\.duetPalette) private var palette

    init(review: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.review = review
        self.dismiss = dismiss
    }

    var body: some View {
        HStack(spacing: 2) {
            Button(action: review) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.muted)
                        .accessibilityHidden(true)
                    Text("Server update available")
                        .font(.footnote)
                        .foregroundStyle(palette.muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text("Review")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.accentInk)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens what’s new and the update")
            .accessibilityIdentifier("serverUpdate.review")
            .help("Review the server update")

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss this version")
            .accessibilityIdentifier("serverUpdate.dismiss")
            .help("Dismiss this version")
        }
        .padding(.leading, 10)
        .frame(minHeight: 44)
    }
}

/// The server update line in Settings, or the update's current status once known.
struct OCServerUpdateSettingsRow: View {
    let title: String
    let detail: String?
    let version: String?
    let icon: String
    let action: (() -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var symbol: CGFloat = 17

    init(title: String, detail: String? = nil, version: String? = nil, icon: String,
         action: (() -> Void)? = nil) {
        self.title = title
        self.detail = detail
        self.version = version
        self.icon = icon
        self.action = action
    }

    var body: some View {
        if let action {
            Button(action: action) { row(opens: true) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens server update")
                .accessibilityIdentifier("serverUpdate.settings.row")
        } else {
            row(opens: false)
                .accessibilityIdentifier("serverUpdate.settings.static")
        }
    }

    private func row(opens: Bool) -> some View {
        let checked = icon == "checkmark.circle" || icon == "checkmark.circle.fill"
        let ink = opens ? palette.accentInk : palette.ink
        let glyph = opens ? palette.accentInk : checked ? palette.ok : palette.muted
        let note = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = version?.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: min(symbol, 30)))
                .foregroundStyle(glyph)
                .frame(width: Self.iconWidth(for: symbol))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if !typeSize.isAccessibilitySize, let number, !number.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            name(ink).fixedSize()
                            Spacer(minLength: 0)
                            versionText(number).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            name(ink)
                            versionText(number)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    name(ink)
                    if let number, !number.isEmpty { versionText(number) }
                }
                if let note, !note.isEmpty {
                    Text(verbatim: note)
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if opens {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.faint)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func name(_ tint: Color) -> some View {
        Text(verbatim: title)
            .font(.body)
            .foregroundStyle(tint)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func versionText(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.callout)
            .foregroundStyle(palette.muted)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func iconWidth(for symbol: CGFloat) -> CGFloat {
        min(max(symbol * 1.5, 26), 44)
    }
}

struct OCServerUpdateTaskRow: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String?
}

/// The complete server update flow: what's new, running work, progress, and the result.
struct OCServerUpdateSheet: View {
    let phase: OCServerUpdatePhase
    let serverName: String
    let installedVersion: String?
    let release: OCServerUpdateRelease?
    let activity: [String: Int]
    let runningTasks: [OCServerUpdateTaskRow]
    let interruptedTitles: [String]
    let message: String?
    let update: () -> Void
    let cancel: () -> Void
    let done: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var waitingTasks: [OCServerUpdateTaskRow] = []
    @State private var showsHelp = false

    init(phase: OCServerUpdatePhase, serverName: String, installedVersion: String? = nil,
         release: OCServerUpdateRelease? = nil, activity: [String: Int] = [:],
         runningTasks: [OCServerUpdateTaskRow] = [],
         interruptedTitles: [String] = [], message: String? = nil,
         update: @escaping () -> Void, cancel: @escaping () -> Void, done: @escaping () -> Void) {
        self.phase = phase
        self.serverName = serverName
        self.installedVersion = installedVersion
        self.release = release
        self.activity = activity
        self.runningTasks = runningTasks
        self.interruptedTitles = interruptedTitles
        self.message = message
        self.update = update
        self.cancel = cancel
        self.done = done
    }

    var body: some View {
        NavigationStack {
            GeometryReader { space in
                ScrollView {
                    content
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                        .frame(maxWidth: 430)
                        .frame(maxWidth: .infinity, minHeight: space.size.height, alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
                .background(palette.background)
            }
            .background(palette.background)
            .foregroundStyle(palette.ink)
            .navigationTitle(showsHelp ? String(localized: "Get help") : String(localized: "Server update"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: backAction) { Label("Back", systemImage: "chevron.left") }
                        .accessibilityLabel("Back")
                        .accessibilityIdentifier("serverUpdate.back")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { done() }
                        .accessibilityIdentifier("serverUpdate.done")
                }
            }
        }
        .background(palette.background)
        .onChange(of: runningTasks, initial: true) { _, tasks in
            if phase == .waiting || phase == .busy { rememberWaitingTasks(tasks) }
        }
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .waiting || phase == .busy { rememberWaitingTasks(runningTasks) }
            else { waitingTasks = [] }
        }
        .interactiveDismissDisabled(isWorking)
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 420, idealWidth: 468, maxWidth: 468,
               minHeight: 560, idealHeight: 668, maxHeight: 720)
        #endif
    }

    private var isWorking: Bool {
        phase == .requesting || phase == .staging || phase == .restarting || phase == .reconnecting
    }

    /// Back leaves the pre-queue work check for What's new; elsewhere it closes the sheet.
    private var backAction: () -> Void {
        if showsHelp { return { showsHelp = false } }
        return phase == .busy ? cancel : done
    }

    @ViewBuilder private var content: some View {
        if showsHelp && (phase == .rolledBack || phase == .failed) {
            helpContent
        } else {
            switch phase {
            case .available: availableContent
            case .requesting, .staging, .restarting, .reconnecting: progressContent
            case .busy: busyContent
            case .waiting: waitingContent
            case .installed: installedContent
            case .rolledBack: rolledBackContent
            case .failed: failedContent
            case .current: currentContent
            case .unsupported, .unmanaged: unavailableContent
            }
        }
    }

    // MARK: What's new

    private var availableContent: some View {
        let target = nonempty(release?.opencode)
        let title = target.map { String(localized: "Version \($0)") }
            ?? String(localized: "Server update available")
        let current = nonempty(installedVersion)
        let subtitle = current.map { "\(serverName) · \(String(localized: "Currently on \($0)"))" } ?? serverName
        let notes = (release?.notes ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        return VStack(spacing: 0) {
            intro(title: title, subtitle: subtitle, mark: true, badge: release?.securityUpdate == true)
            if notes.isEmpty {
                Text("Release notes weren’t provided for this version.")
                    .font(.callout)
                    .foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 18)
            } else {
                Text("What’s new")
                    .font(.headline)
                    .foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 4)
                    .padding(.bottom, 9)
                    .accessibilityAddTraits(.isHeader)
                OCSettingsGroup {
                    ForEach(Array(notes.enumerated()), id: \.offset) { index, note in
                        OCSettingsLine(title: note, icon: "sparkles", indicator: nil)
                            .accessibilityIdentifier("serverUpdate.note.\(index)")
                    }
                }
                .padding(.bottom, 16)
            }
            Text("Your chats and settings stay as they are. OpenCode restarts for a moment, then Unbound reconnects automatically.")
                .font(.callout)
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.bottom, 20)
            primaryButton("Update now", id: "serverUpdate.update", action: update)
            secondaryButton("Later", id: "serverUpdate.later", action: done)
                .padding(.top, 6)
        }
    }

    // MARK: Waiting for running work

    private func rememberWaitingTasks(_ tasks: [OCServerUpdateTaskRow]) {
        let seen = Set(waitingTasks.map(\.id))
        waitingTasks.append(contentsOf: tasks.filter { !seen.contains($0.id) })
    }

    private var busyContent: some View {
        let items = activityItems(activity, named: runningTasks.count)
        let total = activityTotal(activity)

        return VStack(spacing: 0) {
            intro(title: busyTitle(total), subtitle: busySubtitle(total), symbol: "clock")
            if !items.isEmpty || !runningTasks.isEmpty {
                activityGroup(items, tasks: runningTasks)
                    .padding(.bottom, 20)
            }
            primaryButton("Update when they’re done", id: "serverUpdate.update", action: update)
            secondaryButton("Cancel", id: "serverUpdate.cancel", action: cancel)
                .padding(.top, 6)
        }
    }

    private var waitingContent: some View {
        let items = activityItems(activity, named: runningTasks.count)
        let total = activityTotal(activity)
        let subtitle = total == 0
            ? String(localized: "The update will start as soon as \(serverName) is ready.")
            : String(localized: "The update will start when all work on \(serverName) is done.")

        return VStack(spacing: 0) {
            intro(title: String(localized: "Waiting for tasks"), subtitle: subtitle, symbol: "clock")
            let tasks = waitingTasks.isEmpty ? runningTasks : waitingTasks
            if !items.isEmpty || !tasks.isEmpty {
                activityGroup(items, tasks: tasks)
                    .padding(.bottom, 20)
            }
            secondaryButton("Cancel update", id: "serverUpdate.cancel", action: cancel)
        }
    }

    private func busyTitle(_ total: Int) -> String {
        switch total {
        case 0: String(localized: "Tasks are still working")
        case 1: String(localized: "1 task is still working")
        default: String(localized: "\(total) tasks are still working")
        }
    }

    private func busySubtitle(_ total: Int) -> String {
        switch total {
        case 0: String(localized: "The update can wait until the work on \(serverName) finishes. Nothing will be interrupted.")
        case 1: String(localized: "The update can wait until the task finishes. Nothing will be interrupted.")
        case 2: String(localized: "The update can wait until both tasks finish. Nothing will be interrupted.")
        default: String(localized: "The update can wait until all \(total) tasks finish. Nothing will be interrupted.")
        }
    }

    // MARK: Progress

    private var progressContent: some View {
        let stage = progressStage

        return VStack(spacing: 0) {
            intro(title: stage.title, subtitle: stage.label, mark: true)
            ProgressView(value: stage.progress, total: 1)
                .progressViewStyle(.linear)
                .tint(palette.accent)
                .frame(maxWidth: 320)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: stage.progress)
                .accessibilityLabel("Update progress")
                .accessibilityValue(Text(stage.progress, format: .percent.precision(.fractionLength(0))))
                .accessibilityIdentifier("serverUpdate.progress")
                .padding(.bottom, 16)
            Text("Unbound will reconnect automatically.")
                .font(.callout)
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var progressStage: (title: String, label: String, progress: Double) {
        switch phase {
        case .staging:
            let label = nonempty(release?.opencode).map { String(localized: "Installing version \($0)…") }
                ?? String(localized: "Installing the update…")
            return (String(localized: "Updating \(serverName)"), label, 0.47)
        case .restarting:
            return (String(localized: "Updating \(serverName)"), String(localized: "Restarting OpenCode…"), 0.72)
        case .reconnecting:
            return (String(localized: "Reconnecting…"), String(localized: "Reconnecting to \(serverName)…"), 0.92)
        default:
            return (String(localized: "Updating \(serverName)"), String(localized: "Preparing the update…"), 0.16)
        }
    }

    // MARK: Result

    private var installedContent: some View {
        let version = nonempty(installedVersion) ?? nonempty(release?.opencode)

        return VStack(spacing: 0) {
            intro(title: String(localized: "Server updated"),
                  subtitle: String(localized: "You’re connected to \(serverName) again."),
                  symbol: "checkmark", success: true)
            if let version {
                OCSettingsGroup {
                    OCSettingsLine(title: String(localized: "Server version"), value: version, indicator: nil)
                        .accessibilityIdentifier("serverUpdate.version")
                }
                .padding(.bottom, 16)
            }
            if let warning = nonempty(message) {
                Label {
                    Text(verbatim: warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.callout)
                .foregroundStyle(palette.warn)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .padding(.bottom, 16)
                .accessibilityIdentifier("serverUpdate.message")
            }
            if !interruptedNames.isEmpty {
                interruptedGroup
                    .padding(.bottom, 20)
            }
            primaryButton("Back to chat", id: "serverUpdate.backToChat", action: done)
        }
    }

    private var rolledBackContent: some View {
        let version = nonempty(installedVersion)
        let subtitle = version.map { "\(serverName) · \(String(localized: "Version \($0)"))" } ?? serverName
        // The boot recovery reports this message after a crash. In that
        // case the usual reassurance isn't safe for the last few seconds.
        let afterCrash = message == "The update was interrupted. OpenCode is starting on the previous version."
        let summary = afterCrash
            ? String(localized: "Your server is back on the previous version. Messages sent just before the crash might not have been kept.")
            : String(localized: "Your server is back on the previous version. Nothing was lost.")

        return VStack(spacing: 0) {
            intro(title: String(localized: "Update didn’t finish"), subtitle: subtitle,
                  symbol: "arrow.counterclockwise")
            Text(verbatim: summary)
                .font(.callout)
                .foregroundStyle(palette.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            if !afterCrash, let reason = nonempty(message) {
                Text(verbatim: reason)
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 14)
                    .accessibilityIdentifier("serverUpdate.message")
            }
            if !interruptedNames.isEmpty {
                interruptedGroup
                    .padding(.bottom, 20)
            }
            primaryButton("Try again", id: "serverUpdate.retry", action: update)
            secondaryButton("Get help", id: "serverUpdate.help") { showsHelp = true }
                .padding(.top, 6)
        }
    }

    private var failedContent: some View {
        let note = nonempty(message)
            ?? String(localized: "The update didn’t finish. Check the server and try again.")

        return VStack(spacing: 0) {
            intro(title: String(localized: "Update didn’t finish"), subtitle: serverName,
                  symbol: "exclamationmark.triangle")
            Text(verbatim: note)
                .font(.callout)
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.bottom, 20)
                .accessibilityIdentifier("serverUpdate.message")
            if !interruptedNames.isEmpty {
                interruptedGroup
                    .padding(.bottom, 20)
            }
            primaryButton("Try again", id: "serverUpdate.retry", action: update)
            secondaryButton("Get help", id: "serverUpdate.help") { showsHelp = true }
                .padding(.top, 6)
        }
    }

    private var helpContent: some View {
        let versions = installedVersion.flatMap { old in release.map { "\(old) → \($0.opencode)" } }
        let subtitle = versions.map { "\(serverName) · \($0)" } ?? serverName
        return VStack(spacing: 0) {
            intro(title: String(localized: "Update help"), subtitle: subtitle, symbol: "questionmark.circle")
            VStack(alignment: .leading, spacing: 12) {
                if phase == .rolledBack {
                    Text("The new version didn’t start, so \(serverName) restored the previous version.")
                } else {
                    Text("Unbound couldn’t confirm that OpenCode is running again.")
                }
                Text("Check that the server has enough free space, then try again. If it still won’t start, ask for help with the update.")
            }
            .font(.callout)
            .foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 20)
            primaryButton("Try again", id: "serverUpdate.retry") { showsHelp = false; update() }
            secondaryButton("Back to update", id: "serverUpdate.helpBack") { showsHelp = false }
                .padding(.top, 6)
        }
    }

    private var currentContent: some View {
        let version = nonempty(installedVersion)
        let subtitle = version.map { "\(serverName) · \(String(localized: "Version \($0)"))" }
            ?? String(localized: "You’re using the newest version of OpenCode.")

        return VStack(spacing: 0) {
            intro(title: String(localized: "Up to date"), subtitle: subtitle,
                  symbol: "checkmark", success: true)
            if let version {
                OCSettingsGroup {
                    OCSettingsLine(title: String(localized: "Server version"), value: version, indicator: nil)
                        .accessibilityIdentifier("serverUpdate.version")
                }
                .padding(.bottom, 20)
            }
            primaryButton("Done", id: "serverUpdate.close", action: done)
        }
    }

    private var unavailableContent: some View {
        let unsupported = phase == .unsupported
        let title = unsupported ? String(localized: "Updates aren’t available")
            : String(localized: "Update this server yourself")
        let subtitle = nonempty(installedVersion)
            .map { "\(serverName) · \(String(localized: "Version \($0)"))" } ?? serverName
        let note = unsupported
            ? String(localized: "This server doesn’t support updates from Unbound yet. Update OpenCode on the server, then reconnect.")
            : String(localized: "This server is managed outside Unbound, so Unbound can’t update it. Update OpenCode where it runs, then reconnect.")

        return VStack(spacing: 0) {
            intro(title: title, subtitle: subtitle, symbol: "arrow.up.circle")
            Text(verbatim: note)
                .font(.callout)
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.bottom, 20)
            primaryButton("Done", id: "serverUpdate.close", action: done)
        }
    }

    // MARK: Shared pieces

    private var interruptedNames: [String] {
        interruptedTitles.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var interruptedGroup: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Chats interrupted")
                .font(.headline)
                .foregroundStyle(palette.ink)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            OCSettingsGroup {
                ForEach(Array(interruptedNames.enumerated()), id: \.offset) { index, name in
                    OCSettingsLine(title: name, icon: "pause.circle", indicator: nil)
                        .accessibilityIdentifier("serverUpdate.interrupted.\(index)")
                }
            }
        }
    }

    private func intro(title: String, subtitle: String? = nil, mark: Bool = false,
                       symbol: String? = nil, success: Bool = false, badge: Bool = false) -> some View {
        VStack(spacing: 7) {
            if mark {
                UnboundEmblemMedallion(size: 61)
                    .accessibilityHidden(true)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(success ? palette.ok : palette.accentInk)
                    .frame(width: 76, height: 76)
                    .background(success ? palette.ok.opacity(0.12) : palette.accentSoft, in: Circle())
                    .accessibilityHidden(true)
            }
            Text(verbatim: title)
                .font(.title.weight(.semibold))
                .tracking(-0.6)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if badge {
                Label("Security update", systemImage: "lock.shield")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.accentInk)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accentSoft, in: Capsule())
                    .accessibilityElement(children: .combine)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, mark ? 8 : 16)
        .padding(.bottom, 20)
    }

    private func primaryButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.callout.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .ocProminent()
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .accessibilityIdentifier(id)
    }

    private func secondaryButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .foregroundStyle(palette.ink)
        .accessibilityIdentifier(id)
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct OCServerUpdateActivityItem: Identifiable {
    let key: String
    let count: Int
    let title: String
    let symbol: String
    var id: String { key }
}

private extension OCServerUpdateSheet {
    func activityTotal(_ counts: [String: Int]) -> Int {
        counts.values.reduce(0) { $0 + max(0, $1) }
    }

    func activityItems(_ counts: [String: Int], named: Int) -> [OCServerUpdateActivityItem] {
        let order = ["sessions", "jobs", "queued", "terminals", "commands", "calls"]
        var unnamed = counts
        if let count = unnamed["sessions"] { unnamed["sessions"] = max(0, count - named) }
        let positive = unnamed.filter { $0.value > 0 }
        return positive.keys.sorted { first, second in
            let left = order.firstIndex(of: first) ?? order.count
            let right = order.firstIndex(of: second) ?? order.count
            if left != right { return left < right }
            return first.localizedStandardCompare(second) == .orderedAscending
        }.map { key in
            let count = positive[key] ?? 0
            switch key {
            case "sessions":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Active chats"), symbol: "bubble.left.and.bubble.right")
            case "jobs":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Running jobs"), symbol: "gearshape")
            case "queued":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Queued messages"), symbol: "tray.full")
            case "terminals":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Running terminals"), symbol: "terminal")
            case "commands":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Running commands"), symbol: "chevron.left.forwardslash.chevron.right")
            case "calls":
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: String(localized: "Live calls"), symbol: "phone")
            default:
                let title = key.replacingOccurrences(of: "_", with: " ").capitalized
                return OCServerUpdateActivityItem(key: key, count: count,
                    title: title, symbol: "ellipsis.circle")
            }
        }
    }

    func activityGroup(_ items: [OCServerUpdateActivityItem], tasks: [OCServerUpdateTaskRow]) -> some View {
        let activeIDs = Set(runningTasks.map(\.id))
        return VStack(spacing: 0) {
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                if index > 0 {
                    Divider().overlay(palette.border).padding(.leading, 16)
                }
                let active = activeIDs.contains(task.id)
                HStack(spacing: 12) {
                    Group {
                        if active {
                            if reduceMotion {
                                Image(systemName: "clock")
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        } else {
                            Image(systemName: "checkmark").foregroundStyle(palette.muted)
                        }
                    }
                    .frame(width: 26)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: task.title).foregroundStyle(palette.ink)
                        if let detail = task.detail {
                            Text(verbatim: detail).font(.footnote).foregroundStyle(palette.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(minHeight: 50)
                .accessibilityElement(children: .combine)
                .accessibilityValue(active ? Text("Working") : Text("Finished"))
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 || !tasks.isEmpty {
                    Divider().overlay(palette.border).padding(.leading, 16)
                }
                HStack(spacing: 12) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 17))
                        .foregroundStyle(palette.accentInk)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                    Text(verbatim: item.title)
                        .font(.body)
                        .foregroundStyle(palette.ink)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(verbatim: String(item.count))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(palette.muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(minHeight: 50)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(verbatim: "\(item.title), \(item.count)"))
                .accessibilityIdentifier("serverUpdate.activity.\(item.key)")
            }
        }
        .duetCard(cornerRadius: 18)
    }
}
