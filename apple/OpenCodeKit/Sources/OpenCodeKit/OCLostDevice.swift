import SwiftUI

struct OCLostDevice: View {
    let server: OCServerSelection
    let workspace: OCWorkspace

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(\.calendar) private var calendar
    @State private var activity = OCLostDeviceActivity()
    @State private var visible = false
    @State private var inventory: OCLostDeviceInventory?
    @State private var selectedID: String?
    @State private var confirmation: Confirmation?
    @State private var stopTask: Task<Void, Never>?
    @State private var loading = true
    @State private var refresh = 0
    @State private var showSignIns = false
    @State private var notice: String?
    @State private var problem: String?

    private static let tailscale = URL(string: "https://console.tailscale.com/admin/machines")!
    private static let findMy = URL(string: "https://www.icloud.com/find")!

    private var api: OCAPI { workspace.api }
    private var client: OCLostDeviceClient { OCLostDeviceClient(api: api) }
    private var isCurrent: Bool { server.api?.scopeID == api.scopeID && workspace.isOnline }
    private var canRead: Bool { isCurrent && phase == .active }
    private var selected: OCLostDeviceRegistration? {
        guard canRead, let inventory, let row = inventory.rows.first(where: { $0.id == selectedID }),
              inventory.canStop(row, calendar: calendar) else { return nil }
        return row
    }
    private var canSelect: Bool { canRead && activity.generation != nil && !loading && stopTask == nil }
    private var alertsNote: String {
        String(localized: "Stops new alerts. It doesn’t sign this device out.")
    }
    private var renewalNote: String {
        String(localized: "If the device is still signed in, it can turn alerts on again.")
    }
    private var serverLabel: String {
        let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = api.baseURL.host ?? server.title(of: api.baseURL)
        let address = api.baseURL.port.map { "\(host):\($0)" } ?? host
        return name.isEmpty || name == address ? address : "\(name) (\(address))"
    }

    private struct Load: Equatable {
        let generation: UUID?
        let revision: Int
    }

    private struct Confirmation {
        let target: OCLostDeviceRegistration
        let server: String
        let generation: UUID
    }

    var body: some View {
        let load = Load(generation: activity.generation, revision: refresh)
        OCSettingsScroll(title: String(localized: "Lost device")) {
            notifications.id("lost-device.alerts")
            OCSettingsGroup(String(localized: "Network access"),
                            note: String(localized: "In Tailscale, verify the lost device in Machines. Open its menu, choose Remove, then Remove machine. This blocks its route through your private network, not other routes to the server.")) {
                externalLink(String(localized: "Tailscale devices"), to: Self.tailscale)
            }
            .id("lost-device.network")
            OCSettingsGroup(note: String(localized: "Mark the device as lost in Find My to lock it.")) {
                externalLink(String(localized: "Find My"), to: Self.findMy)
            }
            .id("lost-device.find-my")
            OCSettingsGroup(note: String(localized: "Resetting sign-ins requires pairing all your devices again.")) {
                Button { showSignIns.toggle() } label: {
                    OCSettingsLine(title: String(localized: "How to reset all sign-ins"),
                                   indicator: showSignIns ? "chevron.down" : "chevron.forward", destructive: true)
                }
                .buttonStyle(.plain)
                .accessibilityValue(showSignIns ? String(localized: "Expanded") : String(localized: "Collapsed"))
                if showSignIns {
                    OCSettingsLine(title: String(localized: "Change the OpenCode server password where the server runs."),
                                   note: String(localized: "This invalidates all existing OpenCode sign-ins. Create a new pairing link for each device you still have. No password has been changed here."),
                                   indicator: nil)
                }
            }
            .id("lost-device.sign-ins")
        }
        .onAppear { visible = true; setActive(canRead) }
        .onChange(of: canRead) { _, ready in setActive(visible && ready) }
        .onDisappear { visible = false; setActive(false) }
        .task(id: load) {
            if let generation = load.generation { await read(generation) }
        }
    }

    private var notifications: some View {
        OCSettingsGroup(String(localized: "Stop alerts to a device"), note: alertsNote) {
            if !isCurrent {
                OCSettingsLine(title: String(localized: "Reconnect to see your devices."), indicator: nil)
            } else if canRead, let inventory {
                if inventory.rows.isEmpty {
                    OCSettingsLine(title: String(localized: "No devices get alerts"), indicator: nil)
                } else {
                    ForEach(inventory.rows) { row in
                        registration(row, in: inventory)
                    }
                    if let selected {
                        Button(role: .destructive) {
                            guard canSelect, let generation = activity.generation else { return }
                            confirmation = Confirmation(target: selected, server: serverLabel, generation: generation)
                        } label: {
                            Text("Stop alerts to this \(selected.label)")
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .padding(.horizontal, 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSelect)
                        .confirmationDialog("Stop alerts to this \(selected.label)?",
                                            isPresented: Binding(get: { confirmation != nil },
                                                                 set: { if !$0 { confirmation = nil } }),
                                            titleVisibility: .visible, presenting: confirmation) { request in
                            Button("Stop alerts", role: .destructive) { stop(request) }
                            Button("Cancel", role: .cancel) { }
                        } message: { request in
                            Text("Server: \(request.server). Registered \(request.target.registeredAt, format: .dateTime.year().month(.abbreviated).day()). \(alertsNote) \(renewalNote)")
                        }
                    }
                    if stopTask != nil {
                        ProgressView("Checking…")
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                }
            } else if loading {
                ProgressView("Loading devices…")
                    .frame(maxWidth: .infinity, minHeight: 50)
            } else if canRead {
                Button { refresh += 1 } label: {
                    OCSettingsLine(title: String(localized: "Refresh devices"), icon: "arrow.clockwise",
                                   indicator: nil)
                }
                .buttonStyle(.plain)
            }
            if canRead, let problem {
                Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.circle") }
                    .font(.subheadline).foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 11)
            } else if canRead, let notice {
                OCSettingsLine(title: notice, indicator: nil)
            }
        }
    }

    @ViewBuilder private func registration(_ row: OCLostDeviceRegistration, in inventory: OCLostDeviceInventory) -> some View {
        let own = inventory.localIDs.contains(row.id)
        let permitted = inventory.canStop(row, calendar: calendar)
        let note = own ? String(localized: "This device") :
            String(localized: "Registered \(row.registeredAt, format: .dateTime.year().month(.abbreviated).day())")
        let line = OCSettingsLine(title: row.label, icon: row.icon, note: note,
                                  warning: !own && !permitted ? String(localized: "More than one device has this name and date.") : nil,
                                  indicator: selectedID == row.id ? "checkmark.circle.fill" : nil,
                                  indicatorTint: palette.accent)
        if permitted {
            Button { selectedID = selectedID == row.id ? nil : row.id } label: { line }
                .buttonStyle(.plain)
                .disabled(!canSelect)
                .accessibilityAddTraits(selectedID == row.id ? .isSelected : [])
        } else { line }
    }

    private func externalLink(_ title: String, to url: URL) -> some View {
        Link(destination: url) {
            HStack {
                Text(verbatim: title)
                Spacer()
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .foregroundStyle(palette.accent)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func setActive(_ active: Bool) {
        guard active != (activity.generation != nil) else { return }
        // Revoke the old operation synchronously; a suspended preflight must not
        // wait for a replacement .task to run, even if the scene becomes active again.
        activity.setActive(active)
        stopTask?.cancel()
        stopTask = nil
        confirmation = nil
        selectedID = nil
        inventory = nil
        notice = nil
        problem = nil
        loading = true
    }

    private func accepts(_ generation: UUID) -> Bool {
        !Task.isCancelled && isCurrent && activity.generation == generation
    }

    private func read(_ generation: UUID) async {
        guard accepts(generation) else { return }
        loading = true
        notice = nil
        problem = nil
        do {
            let fresh = try await client.inventory()
            guard accepts(generation) else { return }
            inventory = fresh
        } catch {
            guard accepts(generation) else { return }
            problem = String(localized: "Couldn’t load your devices from OpenCode.")
        }
        loading = false
    }

    private func stop(_ request: Confirmation) {
        let generation = request.generation
        guard canSelect, accepts(generation), selected == request.target else { return }
        notice = nil
        problem = nil
        stopTask = Task {
            do {
                let result = try await client.stopAlerts(to: request.target, calendar: calendar) { accepts(generation) }
                guard accepts(generation) else { return }
                inventory = result.inventory
                switch result.status {
                case .absentWhenChecked: notice = String(localized: "Alerts to this device have stopped. If it’s still signed in, it can turn them on again.")
                case .changed: problem = String(localized: "Your devices changed. Check the list and choose again.")
                case .stillRegistered: problem = String(localized: "Alerts to this device couldn’t be stopped. Try again.")
                }
            } catch {
                guard accepts(generation) else { return }
                inventory = nil
                problem = String(localized: "Couldn’t check whether alerts stopped. Refresh the list, then try again.")
            }
            selectedID = nil
            stopTask = nil
        }
    }
}

private extension OCLostDeviceRegistration {
    var label: String {
        switch kind {
        case .iPhone: String(localized: "iPhone")
        case .iPad: String(localized: "iPad")
        case .apple: String(localized: "Apple device")
        case .android: String(localized: "Android device")
        case .other: String(localized: "Device")
        }
    }

    var icon: String {
        switch kind {
        case .iPad: "ipad"
        case .iPhone, .android: "iphone"
        case .apple, .other: "bell"
        }
    }
}
