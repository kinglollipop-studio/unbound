import SwiftUI

struct OCWatchSwitches {
    let name: String
    let count: Int
    let canCycle: Bool
    let attention: [String]
    let openAttention: () -> Void
    let choose: () -> Void
    let cycle: (Int) -> Void
}

struct OCWatchAttentionMark: View {
    var body: some View {
        Text("!")
            .font(.caption.weight(.heavy))
            .foregroundStyle(Color(red: 0.22, green: 0.09, blue: 0.03))
            .frame(width: 16, height: 16)
            .background(Color(red: 1, green: 0.69, blue: 0.38), in: Circle())
            .accessibilityHidden(true)
    }
}

struct OCWatchPickerPresentation: Identifiable {
    let id = UUID()
    let selected: String?

    init(displayed: String?, preferred: String?) {
        selected = displayed ?? preferred
    }
}

struct OCWatchChoice: Identifiable {
    let id: String
    let name: String
    let status: String
    let waiting: Bool
    var members: [OCWatchMember] = []
    var lastUsedBy: String?
}

struct OCWatchMember: Identifiable, Equatable {
    let id: String
    let name: String
    let waiting: Bool
    var task: String?

    var fullName: String { task.map { name + " · " + $0 } ?? name }
}

struct OCWatchAttribution: Equatable {
    let source: String
    let symbol: String
    let shared: Bool
    let lead: OCWatchMember?
    let recent: [OCWatchMember]

    var extra: Int { lead == nil ? 0 : max(0, recent.count - 1) }

    func members(in entry: OCWatchRoster.Entry, name: (String) -> String) -> [OCWatchMember] {
        let listed = Set(recent.map(\.id))
        // Keep outstanding requests reachable, without calling a request a screen action.
        return recent + entry.sessions.filter { entry.attention.contains($0) && !listed.contains($0) }
            .map { .init(id: $0, name: name($0), waiting: true) }
    }

    var spoken: String? {
        guard let lead else { return nil }
        if !shared { return "Screenshot from \(lead.fullName)" }
        let others = extra == 0 ? "" : (extra == 1 ? ", and 1 other conversation" : ", and \(extra) other conversations")
        return "Last used by \(lead.fullName)" + others
    }
}

extension OCWatch {
    func attribution(for entry: OCWatchRoster.Entry, at now: Date = .now) -> OCWatchAttribution {
        func member(_ id: String) -> OCWatchMember? {
            guard let owner = owners[id], let name = owner.watchTitle else { return nil }
            return .init(id: id, name: name, waiting: entry.attention.contains(id), task: owner.watchTask)
        }
        if let screen = entry.screen {
            let ids = log.recentUsers(at: now) { OCWatchSharedScreen($0) == screen }
            let symbol: String = screen == .chrome ? "globe" : "display"
            var roots: Set<String> = []
            let recent = ids.compactMap { id -> OCWatchMember? in
                guard let owner = owners[id], let named = member(id),
                      roots.insert(owner.rootID).inserted else { return nil }
                return named
            }
            return .init(source: screen.name, symbol: symbol, shared: true,
                         lead: ids.first.flatMap(member), recent: recent)
        }
        let hasStill = entry.use?.picture != nil
        let owner = hasStill ? entry.use.flatMap { member($0.id) } : nil
        let source = hasStill ? "Screenshot" : entry.use.map {
            OCWatchSharedScreen($0.place)?.name ?? "Chrome on your Mac"
        } ?? "Screen"
        return .init(source: source, symbol: hasStill ? "camera" : "display", shared: false,
                     lead: owner, recent: owner.map { [$0] } ?? [])
    }
}

struct OCWatchIdentityHeader: View {
    let identity: OCWatchAttribution
    let openChat: (String) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let lead = identity.lead {
            Button { openChat(lead.id) } label: {
                HStack(spacing: 8) {
                    Image(systemName: identity.symbol).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: lead.name).font(.headline)
                        Text(verbatim: [identity.source, lead.task].compactMap { $0 }.joined(separator: " · "))
                            .font(.footnote).foregroundStyle(palette.muted)
                    }
                    Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                        .foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                .lineLimit(1)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(identity.spoken ?? lead.fullName)
            .accessibilityHint(lead.task == nil ? "Opens conversation" : "Opens the worker’s conversation")
            .accessibilityIdentifier("watch.detail.owner")
        } else {
            Text(verbatim: identity.source).font(.headline).accessibilityAddTraits(.isHeader)
        }
    }
}

struct OCWatchPicker: View {
    let rows: [OCWatchChoice]
    let selected: String?
    let close: () -> Void
    let openChat: (String) -> Void
    let choose: (String) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Open screens").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(palette.surface, in: Circle())
                        .overlay { Circle().strokeBorder(palette.border, lineWidth: 1) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("watch.picker.close")
            }
            .padding(.leading, 6)
            ScrollView {
                VStack(spacing: 0) {
                    if rows.isEmpty {
                        Text("No conversations are using a screen.")
                            .foregroundStyle(palette.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { offset, row in
                        choice(row, position: offset + 1)
                        ForEach(row.members) { member in
                            OCWatchMemberButton(member: member, openChat: openChat)
                                .padding(.leading, 32)
                        }
                        if offset < rows.count - 1 { Divider().overlay(palette.border) }
                    }
                }
            }
        }
        .padding(12)
        .foregroundStyle(palette.ink)
        .background(palette.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch.picker")
        #if os(iOS)
        .presentationDetents([.height(min(520, preferredHeight)), .large])
        #else
        .frame(width: 480, height: min(520, preferredHeight))
        .ocCancelKey(perform: close)
        #endif
    }

    private var preferredHeight: CGFloat {
        82 + CGFloat(max(1, rows.count)) * 66 + CGFloat(rows.reduce(0) { $0 + $1.members.count }) * 44
    }

    private func choice(_ row: OCWatchChoice, position: Int) -> some View {
        let chosen = selected == row.id
        return Button { choose(row.id) } label: {
            HStack(spacing: 10) {
                Text("\(position)").font(.subheadline.weight(.semibold)).monospacedDigit().frame(minWidth: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.name).font(.body.weight(.semibold))
                    Text(verbatim: row.status).font(.footnote).foregroundStyle(palette.muted)
                    if row.waiting {
                        HStack(spacing: 4) {
                            OCWatchAttentionMark()
                            Text("Needs you").font(.footnote.weight(.semibold))
                        }
                    }
                }
                Spacer(minLength: 6)
                if chosen {
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.info).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
            .background(chosen ? palette.info.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityValue(row.lastUsedBy ?? "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("watch.choice." + row.id)
    }
}

struct OCWatchMemberButton: View {
    let member: OCWatchMember
    let openChat: (String) -> Void
    var alsoUsed = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button { openChat(member.id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if alsoUsed {
                        Text("Also used by \(member.name)").font(.subheadline).foregroundStyle(palette.muted)
                    } else {
                        Text(verbatim: member.name).font(.subheadline).foregroundStyle(palette.ink)
                    }
                    if let task = member.task {
                        Text(verbatim: task).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .lineLimit(1)
                if member.waiting { OCWatchAttentionMark() }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                    .foregroundStyle(palette.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((alsoUsed ? "Also used by " : "") + member.fullName + (member.waiting ? ", needs you" : ""))
        .accessibilityHint("Opens chat")
        .accessibilityIdentifier("watch.member." + member.id)
    }
}
