import SwiftUI

struct OCTaskSchedule: Identifiable {
    let schedule: OCScheduleItem
    let session: OCSession
    let channel: OCSession
    var id: String { schedule.id }

    static func rows(_ schedules: [OCScheduleItem], in directory: OCTaskDirectory,
                     channelID: String?, search: String) -> [Self] {
        var conversations = Dictionary(uniqueKeysWithValues: directory.channels.map {
            ($0.id, (session: $0, channel: $0))
        })
        for task in directory.tasks {
            conversations[task.id] = (session: task.session, channel: task.channel)
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return schedules.compactMap { schedule in
            guard let owner = schedule.sessionID, let conversation = conversations[owner],
                  channelID == nil || conversation.channel.id == channelID else { return nil }
            let fields = [schedule.name, schedule.detail, schedule.trigger, schedule.status,
                          conversation.channel.sidebarTitle, conversation.session.displayName]
            guard query.isEmpty || fields.contains(where: { $0.localizedStandardContains(query) }) else { return nil }
            return Self(schedule: schedule, session: conversation.session, channel: conversation.channel)
        }
    }
}

struct OCTaskSchedules: View {
    let rows: [OCTaskSchedule]
    let showChannel: Bool
    let searching: Bool
    let open: (OCSession) -> Void
    @Environment(\.duetPalette) private var palette
    @State private var expanded = true

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button { expanded.toggle() } label: {
                    OCTaskGroupHeading(title: "Scheduled", count: rows.count, expanded: expanded || searching,
                                       icon: "calendar")
                }
                .buttonStyle(.plain)
                .disabled(searching)
                .accessibilityIdentifier("tasks.scheduled")
                if expanded || searching {
                    ForEach(rows) { row in scheduleLink(row) }
                }
            }
        }
    }

    private func scheduleLink(_ row: OCTaskSchedule) -> some View {
        let item = row.schedule
        let scope = [showChannel ? row.channel.sidebarTitle : nil,
                     row.session.id != row.channel.id ? row.session.displayName : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return Button {
            open(row.session)
        } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: symbol(for: item.status))
                    .font(.body.weight(.medium)).foregroundStyle(palette.muted)
                    .frame(width: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
                    Text(verbatim: [item.status.capitalized, item.trigger].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(palette.muted)
                    if !scope.isEmpty {
                        Text(verbatim: scope).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.faint).accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tasks.schedule." + row.id)
    }

    private func symbol(for status: String) -> String {
        switch status {
        case "paused": "pause.circle"
        case "done": "checkmark.circle"
        default: "clock"
        }
    }
}
