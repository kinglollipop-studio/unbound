import Foundation
import SwiftUI

/// One setting while it is being changed, in the main settings or in one project.
@MainActor @Observable
final class OCSettingDraft {
    let api: OCAPI
    /// The project whose file this is. Nil for the main settings.
    let project: String?
    let key: String
    let schema: OCSettingsSchema
    private(set) var edit: OCSettingsEdit
    /// What the main settings say, for a project. Hidden values stay hidden here too.
    let main: OCSettingsEdit?
    var value: OCValue?
    private(set) var catalog: OCModelCatalog?
    private(set) var loadingCatalog = false
    private(set) var catalogIssue: String?
    private(set) var searchServices: [String: String] = [:]
    private(set) var busy = false
    private(set) var issue: String?
    private(set) var conflict = false
    /// Goes up with every save, so an open page knows what it shows is safe.
    private(set) var revision = 0
    private struct Unfinished: Equatable {
        let problem: String
        let text: String?
    }

    /// Text that isn't a value yet, by the place it was typed in.
    private var unfinished: [[String]: Unfinished] = [:]
    @ObservationIgnored private let onSave: (OCFile, String?) -> Void

    init(api: OCAPI, project: String?, edit: OCSettingsEdit, main: OCSettingsEdit?, schema: OCSettingsSchema,
         onSave: @escaping (OCFile, String?) -> Void) {
        self.api = api
        self.project = project
        self.edit = edit
        self.main = project == nil ? nil : main
        self.schema = schema
        self.onSave = onSave
        key = edit.key
        value = edit.controlValue
    }

    var definition: OCValue { schema.properties[key] ?? .null }
    var inherited: OCValue? { main?.controlValue }
    var readOnly: Bool { definition["readOnly"].bool == true }
    var changed: Bool { value != edit.controlValue || !unfinished.isEmpty }

    var canReset: Bool { value != resetValue || (key == "experimental" && !unfinished.isEmpty) }

    private var resetValue: OCValue? {
        guard key == "experimental" else { return nil }
        let managed = edit.controlValue?.object.filter { OCExperimentMeta.catalog[$0.key]?.isReadOnly == true } ?? [:]
        return managed.isEmpty ? nil : .object(managed)
    }

    func reset() {
        forget(below: [])
        value = resetValue
    }

    /// Why this can't be saved yet.
    var problem: String? {
        if let first = unfinished.values.map(\.problem).min() { return first }
        guard let value else { return nil }
        return schema.problem(value, at: definition, named: OCSettingIndex.label(key).1)
    }

    /// The name for "nothing is set here".
    var followsTitle: String { project == nil ? String(localized: "Default") : String(localized: "Main setting") }

    func note(_ problem: String?, at path: [String], text: String? = nil) {
        let next = problem.map { Unfinished(problem: $0, text: text) }
        if unfinished[path] != next { unfinished[path] = next }
    }

    func unfinishedText(at path: [String]) -> String? { unfinished[path]?.text }

    func nameEntry(_ text: String, at path: [String]) {
        note(text.isEmpty ? nil : String(localized: "Add the name or clear it before saving."), at: path, text: text)
    }

    /// Text typed somewhere below this place no longer matters.
    func forget(below path: [String]) {
        unfinished = unfinished.filter { !$0.key.starts(with: path) }
    }

    /// Reads what some rows offer to pick from. Without it they take typed text.
    func readChoices() async {
        let text = (try? definition.json()) ?? ""
        let formats = (try? schema.format(for: key).json()) ?? text
        let folder = project ?? edit.file.directory
        if catalog == nil, !loadingCatalog, formats.contains("Config.ModelShort") || key == "experimental" {
            loadingCatalog = true
            catalogIssue = nil
            defer { loadingCatalog = false }
            do {
                catalog = try await OCModelClient(api: api).catalog(directory: folder)
            } catch {
                if !Task.isCancelled { catalogIssue = OCServerSelection.explain(error) }
            }
        }
        if key == "websearch", searchServices.isEmpty,
           let found = try? await api.get("/api/websearch/provider", query: OCAPI.location(folder)) {
            searchServices = Dictionary(found["data"].array.compactMap { row in
                row["id"].string.map { ($0, row["name"].string ?? $0) }
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    func save() async -> Bool {
        guard !busy, !conflict, changed, problem == nil else { return false }
        busy = true
        issue = nil
        defer { busy = false }
        if key == "timezone", project == nil {
            let result = await OCServerPage.saveTimeZone(value?.string, api: api) { await saveValue() }
            if result.saved { onSave(edit.file, result.issue) }
            else if let warning = result.issue { issue = warning }
            return result.saved
        }
        let previous = edit.file
        let saved = await saveValue()
        if saved, edit.file != previous { onSave(edit.file, nil) }
        return saved
    }

    private func saveValue() async -> Bool {
        let bytes: Data
        do {
            guard let proposed = try edit.updatedBytes(value, schema: schema, from: .controls) else {
                value = edit.controlValue
                revision += 1
                return true
            }
            bytes = proposed
        } catch {
            issue = (error as? OCError)?.errorDescription ?? String(localized: "Check the setting before saving.")
            return false
        }
        do {
            let saved = try await edit.save(bytes, api: api, project: project)
            edit = try OCSettingsEdit(file: saved, key: key)
            value = edit.controlValue
            revision += 1
            return true
        } catch let failure as OCError where failure.status == 409 {
            conflict = true
            issue = String(localized: "This file changed on the server. Go back and open the setting again before saving.")
        } catch {
            issue = String(localized: "OpenCode couldn’t confirm the save. Go back and open the setting again to check it.")
        }
        return false
    }

    // MARK: Entries a project takes over from the main settings

    /// OpenCode reads an entry like this only when it is whole, so a project needs a copy of its own to change it.
    func needsCopy(_ schema: OCValue, entry: OCValue) -> Bool {
        switch self.schema.shape(schema) {
        case .fields(let fields): fields.contains(where: \.required)
        case .oneOf(let branches):
            self.schema.branch(of: entry, in: branches).map { $0.fixed == nil && needsCopy($0.schema, entry: entry) } ?? false
        default: true
        }
    }

    /// The project shows the main entry until it changes something in it.
    func shows(_ inherited: OCValue?, for schema: OCValue, value: OCValue?) -> Bool {
        value == nil && inherited.map { needsCopy(schema, entry: $0) } == true
    }

    func shown(_ value: Binding<OCValue?>, inherited: OCValue?, schema: OCValue) -> Binding<OCValue?> {
        guard shows(inherited, for: schema, value: value.wrappedValue), let inherited else { return value }
        let copy = Self.copy(inherited)
        return Binding(get: { value.wrappedValue ?? copy }, set: { value.wrappedValue = $0 })
    }

    /// The main entry without what is hidden in it.
    nonisolated static func copy(_ entry: OCValue) -> OCValue {
        switch entry {
        case .object(let map):
            return .object(map.filter { $0.value != .null }.mapValues(copy).filter { $0.value != .object([:]) })
        case .array, .settingRows:
            return .array(entry.array.filter { $0 != .null }.map(copy))
        default:
            return entry
        }
    }

    /// The shortest entry that keeps a connection from the main settings out of this project.
    func switchedOff(_ name: String) -> OCValue? {
        guard key == "mcp", let entry = main?.original?["servers"].object[name], entry["disabled"].bool != true else { return nil }
        return OCSettingsEdit.switchedOff(entry)
    }

    func disabledConnection(_ value: OCValue?, inherited: OCValue, off: OCValue, at path: [String]) -> OCValue {
        var fields = value?.object ?? [:]
        fields["disabled"] = true
        let disabled = value == Self.copy(inherited) ? off : .object(fields)
        if disabled == off { forget(below: path) }
        return disabled
    }
}
