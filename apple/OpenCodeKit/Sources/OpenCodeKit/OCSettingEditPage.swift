import Foundation
import SwiftUI

/// One setting as text, for what the controls can't say.
struct OCSettingEditPage: View {
    let api: OCAPI
    let project: String?
    let edit: OCSettingsEdit
    let schema: OCSettingsSchema
    let onSave: (OCFile, String?) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var busy = false
    @State private var issue: String?
    @State private var conflict = false

    init(api: OCAPI, project: String?, edit: OCSettingsEdit, schema: OCSettingsSchema, onSave: @escaping (OCFile, String?) -> Void) {
        self.api = api
        self.project = project
        self.edit = edit
        self.schema = schema
        self.onSave = onSave
        _text = State(initialValue: Self.json(edit.visibleValue))
    }

    private var title: String { OCSettingIndex.label(edit.key).1 }
    private var definition: OCValue { schema.properties[edit.key] ?? .null }
    private var readOnly: Bool { definition["readOnly"].bool == true }
    private var invalid: Bool { !isEmpty && parsed == nil }
    private var changed: Bool { invalid || parsed != edit.visibleValue }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                        .font(.footnote).accessibilityIdentifier("native-setting.issue")
                }
                editor.disabled(busy || readOnly)
                if !readOnly && edit.original != nil && !edit.hasProtectedValues {
                    Button("Remove from this file", role: .destructive) { text = "" }.disabled(busy)
                }
            }
            .padding(20).frame(maxWidth: 700, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(palette.background)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !readOnly {
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(!changed || invalid || conflict || busy)
                        .accessibilityIdentifier("native-setting.save")
                }
            }
        }
        .ocEditingPage(changed: changed, busy: busy)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(edit.file.name + "  ·  " + edit.key).font(.footnote.monospaced()).foregroundStyle(palette.accentInk)
            if let description = OCSettingIndex.summary(edit.key) ?? definition["description"].string {
                Text(verbatim: description).font(.callout).foregroundStyle(palette.ink)
            }
            if readOnly {
                Label("OpenCode looks after this one.", systemImage: "lock")
            } else if edit.hasProtectedValues {
                Label("Hidden values show as null. Leave them where they are.", systemImage: "lock.shield")
            }
        }
        .font(.footnote).foregroundStyle(palette.muted)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter one JSON value. Leave it empty for the default.")
                .font(.footnote).foregroundStyle(palette.muted)
            OCJSONEditor(text: $text)
                .frame(minHeight: 210, idealHeight: 342)
                .padding(14).duetCard(cornerRadius: 16)
            if invalid {
                Text("Enter valid JSON.").foregroundStyle(palette.warn).font(.footnote)
            }
            DisclosureGroup("Value format") {
                Text(verbatim: Self.json(schema.format(for: edit.key)))
                    .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var parsed: OCValue? {
        isEmpty ? nil : try? JSONDecoder().decode(OCValue.self, from: Data(text.utf8))
    }

    private func save() async {
        guard !busy, !conflict, changed, !invalid else { return }
        busy = true
        issue = nil
        defer { busy = false }
        let value = parsed
        let bytes: Data
        do {
            guard let proposed = try edit.updatedBytes(value, schema: schema) else {
                dismiss()
                return
            }
            bytes = proposed
        } catch {
            issue = (error as? OCError)?.errorDescription ?? "Check the setting before saving."
            return
        }
        do {
            let result = try await Self.save(bytes, value: value, edit: edit, api: api, project: project)
            guard let saved = result.file else {
                issue = result.issue
                return
            }
            onSave(saved, result.issue)
            dismiss()
        } catch let failure as OCError where failure.status == 409 {
            conflict = true
            issue = "This configuration changed on the host. Go back and open this setting again before saving."
        } catch {
            issue = "OpenCode could not confirm a save. Refresh the configuration to check it."
        }
    }

    @MainActor
    static func save(_ bytes: Data, value: OCValue?, edit: OCSettingsEdit, api: OCAPI, project: String?) async throws
        -> (file: OCFile?, issue: String?) {
        guard edit.key == "timezone", project == nil else {
            return (try await edit.save(bytes, api: api, project: project), nil)
        }
        var written: Result<OCFile, Error>?
        let result = await OCServerPage.saveTimeZone(value?.string, api: api) {
            do {
                written = .success(try await edit.save(bytes, api: api, project: project))
                return true
            } catch {
                written = .failure(error)
                return false
            }
        }
        return (try written?.get(), result.issue)
    }

    private static func json(_ value: OCValue?) -> String { (try? value?.json(pretty: true)) ?? "" }
}
