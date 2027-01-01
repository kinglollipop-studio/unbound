#if os(macOS)
import AVFoundation
import SwiftUI

/// What macOS lets Unbound do on this Mac, on the Permissions page.
struct OCMacPermissions: View {
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Environment(\.openURL) private var openURL
    private let access = OCMacAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OCSettingsGroup(String(localized: "This Mac")) {
                OCSettingsSwitch(title: String(localized: "Allow Mac access"), note: access.status == .enabled
                                     ? String(localized: "Contacts, Messages and other apps")
                                     : String(localized: "While this is off, Unbound can’t use this Mac or your messages"),
                                 isOn: Binding { access.status == .enabled } set: { on in
                                     if on { access.turnOn() } else { Task { await access.turnOff() } }
                                 }, id: "access.background")
                    .disabled(access.busy)
                if access.status == .enabled {
                    row(String(localized: "Contacts"), String(localized: "Find people by name"), ["contacts"], id: "contacts")
                    row(String(localized: "Messages"), String(localized: "Read, and send what you approve"),
                        ["messages-automation", "full-disk-access"], id: "messages")
                }
                Button { askForMicrophone() } label: {
                    OCSettingsLine(title: String(localized: "Microphone"), note: String(localized: "Dictation and calls"),
                                   value: OCMacAccess.summary([microphone == .authorized]))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("access.microphone")
                if access.status == .enabled {
                    row(String(localized: "Screen and other apps"), String(localized: "See, click and type"),
                        ["screen-recording", "accessibility"], id: "screen")
                }
            }
            if let issue = access.issue { OCSettingsProblem(text: issue) }
        }
        .task { await access.watch() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        }
    }

    /// Opens what is still missing. With everything allowed it opens the page in System Settings, where it can be changed.
    private func row(_ title: String, _ note: String, _ names: [String], id: String) -> some View {
        let missing = names.first { access.state(of: $0) != .granted }
        return Button {
            if let missing {
                Task { await access.allow(missing) }
            } else if let name = names.first, let page = OCMacAccess.settings(name) {
                openURL(page)
            }
        } label: {
            OCSettingsLine(title: title, note: note, value: OCMacAccess.summary(names.map { access.state(of: $0) == .granted }))
        }
        .buttonStyle(.plain)
        .disabled(access.busy)
        .accessibilityIdentifier("access." + id)
    }

    private func askForMicrophone() {
        guard microphone == .notDetermined else {
            if let page = OCMacAccess.settings("microphone") { openURL(page) }
            return
        }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        }
    }
}

extension OCMacAccess {
    /// One row can need more than one macOS permission.
    nonisolated static func summary(_ granted: [Bool]) -> String {
        if granted.allSatisfy({ $0 }) { return String(localized: "Allowed") }
        return granted.contains(true) ? String(localized: "Needs one more") : String(localized: "Not yet")
    }
}
#endif
