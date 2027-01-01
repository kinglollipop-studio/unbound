import SwiftUI

/// A page of settings the server keeps in its file, each with a control in its row.
struct OCSettingFilesPage<Content: View>: View {
    let title: String
    let content: (OCSettingFiles, Binding<OCSettingSelection?>) -> Content
    @State private var files: OCSettingFiles
    @State private var selection: OCSettingSelection?
    @State private var visits = 0
    @State private var left = false
    @Environment(\.scenePhase) private var phase

    private struct Read: Equatable {
        let active: Bool
        let open: Bool
        let visits: Int
    }

    init(api: OCAPI, title: String, @ViewBuilder content: @escaping (OCSettingFiles, Binding<OCSettingSelection?>) -> Content) {
        self.title = title
        self.content = content
        _files = State(initialValue: OCSettingFiles(api: api, project: nil))
    }

    var body: some View {
        OCSettingsScroll(title: title) {
            if let issue = files.saveIssue { OCSettingsProblem(text: issue) }
            content(files, $selection)
            if let issue = files.issue {
                OCSettingsProblem(text: issue) { files.refresh() }
            }
        }
        // An open setting keeps the file it started from; reload when returning from child pages.
        .task(id: Read(active: phase == .active, open: selection != nil, visits: visits)) {
            if phase == .active, selection == nil { await files.load() }
        }
        .onDisappear { left = true }
        .onAppear { if left { left = false; visits += 1 } }
        .ocSettingPages($selection, files: files)
    }
}

/// One setting from the file. It opens the page with everything the setting can do.
struct OCSettingFileRow: View {
    let key: String
    var title: String?
    var note: String?
    var value: String?
    let files: OCSettingFiles
    @Binding var selection: OCSettingSelection?

    var body: some View {
        Button { selection = files.open(key) } label: {
            OCSettingsLine(title: title ?? OCSettingIndex.label(key).1, note: note,
                           value: files.file == nil ? nil : value ?? files.value(key))
        }
        .buttonStyle(.plain)
        .disabled(!files.canEdit)
        .accessibilityIdentifier("native-settings.key.\(key)")
    }
}

/// One setting from the file that is on or off. With rules of its own it opens its page instead.
struct OCSettingFileSwitch: View {
    let key: String
    var note: String?
    let files: OCSettingFiles
    @Binding var selection: OCSettingSelection?

    var body: some View {
        if OCSettingIndex.isSwitch(key, files.fields[key]) {
            OCSettingsSwitch(title: OCSettingIndex.label(key).1, note: note,
                             isOn: Binding { files.file != nil && files.isOn(key) } set: { files.turn(key, on: $0) },
                             id: "native-settings.key.\(key)")
                .disabled(!files.canEdit || !files.pending.isEmpty)
        } else {
            OCSettingFileRow(key: key, note: note, files: files, selection: $selection)
        }
    }
}
