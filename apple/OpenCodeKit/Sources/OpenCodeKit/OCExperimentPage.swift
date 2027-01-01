import Foundation
import SwiftUI

/// OpenCode's experiments, with its own words for each one.
struct OCExperimentPage: View {
    @Binding var values: OCValue?
    @State private var query = ""
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let fields = draft.definition["properties"].object
        let found = fields.keys.filter { key in
            let meta = OCExperimentMeta.catalog[key]
            return OCSettingIndex.matches(query, key: key, field: fields[key], definitions: draft.schema.definitions)
                || (!query.isEmpty && [meta?.title, meta?.description].compactMap { $0 }.contains { $0.localizedStandardContains(query) })
        }
        VStack(alignment: .leading, spacing: 20) {
            OCSettingsSearchField(prompt: String(localized: "Search experiments"), query: $query, id: "experiments.search")
            if found.isEmpty { ContentUnavailableView.search(text: query) }
            ForEach(Self.groups(keys: Set(found))) { group in
                OCSettingsGroup(group.title) {
                    ForEach(group.keys, id: \.self) { row($0, schema: fields[$0] ?? .null) }
                }
            }
        }
    }

    static func place(for key: String, in settingKey: String = "experimental") -> OCSettingPlace {
        var place = OCSettingPlace(key: settingKey).field(key)
        place.title = OCExperimentMeta.catalog[key]?.title ?? OCSettingWords.plain(key)
        return place
    }

    @ViewBuilder private func row(_ key: String, schema: OCValue) -> some View {
        let meta = OCExperimentMeta.catalog[key]
        let place = Self.place(for: key, in: draft.key)
        let main = draft.inherited?.object[key]
        if meta?.isReadOnly == true {
            OCSettingsLine(title: place.title, note: Self.note(meta, String(localized: "OpenCode looks after this one.")),
                           value: OCSettingSummary.text(values?.object[key] ?? main, at: place), indicator: nil)
        } else {
            OCSettingRow(place: place, schema: schema, inherited: main,
                         value: Binding(get: { values?.object[key] }, set: { new in
                             var map = values?.object ?? [:]
                             map[key] = new
                             values = map.isEmpty ? nil : .object(map)
                         }),
                         about: Self.note(meta, meta?.requiresRestart == true ? String(localized: "Works after OpenCode restarts.") : nil))
        }
    }

    private static func note(_ meta: OCExperimentMeta?, _ more: String?) -> String? {
        let parts = [meta?.description, more].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private struct Group: Identifiable {
        let title: String
        let keys: [String]
        var id: String { title }
    }

    private static func groups(keys: Set<String>) -> [Group] {
        let sections: [Group] = [
            Group(title: "General", keys: ["all_flags", "todo", "project_overlay", "policies"]),
            Group(title: "Code Mode", keys: [
                "full_codemode", "codemode_repl", "codemode_shell_timeout",
                "codemode_agents", "subagent_join", "subagent_depth"
            ]),
            Group(title: "Sessions and Storage", keys: [
                "home_memory", "compaction_jobs", "sqlite_fts", "media_blob",
                "session_asset", "artifacts", "location_idle_timeout"
            ]),
            Group(title: "Models and Media", keys: [
                "model_promotions", "model_speeds", "portkey", "bifrost", "image_generate", "video_generate", "rich_media"
            ]),
            Group(title: "Machines and Connections", keys: [
                "machines", "machine_relays", "console_watches", "browser_stream_tunnel"
            ]),
            Group(title: "Interface", keys: ["mcp_apps", "no_project", "sidebar_multi_select"]),
            Group(title: "Advanced", keys: ["opencode_api", "portable_shell_scanner", "codemode_vm", "session_tools", "part_rows"])
        ]
        var remaining = keys
        let groups = sections.compactMap { section -> Group? in
            let included = section.keys.filter { remaining.remove($0) != nil }
            return included.isEmpty ? nil : Group(title: section.title, keys: included)
        }
        return remaining.isEmpty ? groups : groups + [Group(title: "Other experiments", keys: remaining.sorted())]
    }
}

struct OCExperimentMeta: Decodable, Sendable {
    let title: String
    let description: String
    let readOnly: Bool?
    let reload: String?

    var isReadOnly: Bool { readOnly == true }
    var requiresRestart: Bool { reload == "restart" }

    enum CodingKeys: String, CodingKey {
        case title, description, readOnly
        case reload = "x-reload"
    }

    static let catalog: [String: Self] = {
        guard let url = Bundle.module.url(forResource: "opencode-experiments", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Self].self, from: data) else { return [:] }
        return decoded
    }()
}
