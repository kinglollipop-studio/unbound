import SwiftUI
import CoreImage.CIFilterBuiltins

struct OCServerView: View {
    let selection: OCServerSelection
    var connecting: OCPairingReview?
    /// A page inside Settings, which already has a way back.
    var isPage = false
    var update: OCServerUpdateController?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @State private var text = ""
    @FocusState private var editingLink: Bool
    @State private var pairing: OCPairingReview?
    @State private var listID = UUID()
    @State private var issue: String?
    @State private var scanning = false
    @State private var removing: (server: URL, deletesDictation: Bool)?
    @State private var renaming: URL?
    @State private var newName = ""
    @State private var showLink = false
    @State private var disconnecting = false

    var body: some View {
        let preview = selection.currentReview(pairing ?? connecting)
        Group {
            OCEntryScroll(focusedControl: editingLink ? "server.link" : nil) { compact in
                let beside = compact && selection.api == nil && selection.servers.isEmpty
                let layout = beside ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
                layout {
                    serverChoices(preview)
                        .frame(maxWidth: beside ? 280 : .infinity)
                    pairingForm(preview)
                }
                .padding(.horizontal, 22).padding(.bottom, 32)
                .frame(maxWidth: beside ? 850 : 520).frame(maxWidth: .infinity)
                .disabled(selection.loading)
            }
            .background(palette.background)
            .navigationTitle(isPage ? "Servers" : "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if selection.api != nil, !isPage {
                    OCFinishToolbarItem { Button("Done") { dismiss() }.ocCancelKey { dismiss() } }
                }
            }
        }
        .ocStack(unless: isPage)
        .ocServerUpdateSheet(update, serverName: selection.name, place: .servers)
        .onDisappear { selection.stay(in: listID) }
        .onChange(of:text) { _, _ in
            if issue != nil && editingLink { issue = nil }
        }
        .confirmationDialog(selection.local ? "Stop the server on this Mac?" : "Disconnect from this server?",
                            isPresented: $disconnecting, titleVisibility: .visible) {
            Button(selection.local ? "Stop" : "Disconnect", role: .destructive) { selection.disconnect() }
        } message: {
            Text(selection.local ? "Work running on this Mac stops. Your projects and conversations are kept."
                 : "This device stays paired, and work on the server keeps running. Choose the server again to reconnect.")
        }
        .alert("Rename server", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { server in
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { selection.rename(server, to: newName) }
        } message: { _ in
            Text("Only on this device. Leave it empty to use the server’s own name.")
        }
        .confirmationDialog(
            removing?.deletesDictation == true ? "Forget this server and delete unfinished dictation?"
                : "Forget this server on this device?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { removal in
            Button("Forget on this device", role:.destructive) {
                selection.forget(removal.server, deletingDictation: removal.deletesDictation)
            }
            .disabled(selection.loading)
        } message: { _ in
            Text("This removes the local pairing. Projects and history stay on the server.")
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            OCPairScanner { link in scanning = false; review(link) }
        }
        #endif
        #if os(macOS)
        .frame(minWidth: isPage ? nil : 510, minHeight: isPage ? nil : 620)
        #endif
    }

    private func serverChoices(_ preview: OCPairingReview?) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(spacing: 13) {
                UnboundEmblemMedallion(size: 63, isWorking: selection.loading)
                Text(selection.api == nil ? "Unbound" : "Servers")
                    .font(.largeTitle.weight(.semibold)).tracking(-0.8)
                if selection.api == nil && preview == nil {
                    Text("Connect to OpenCode to open your projects and conversations.")
                        .font(.body).multilineTextAlignment(.center).foregroundStyle(palette.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 18)
            #if os(macOS)
            if !selection.local && preview == nil {
                Button {
                    Task {
                        issue = nil
                        await selection.startMac()
                    }
                } label: {
                    serverButton("Run on this Mac", detail: "Start the included OpenCode server", icon: "desktopcomputer")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("server.local")
                if selection.isNewMacProfile {
                    Text("Unbound sets up its plugins for you. You can turn them off later in Settings.")
                        .font(.callout).foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    OCMacMemoryNotice()
                }
            }
            #endif
            if !selection.servers.isEmpty && preview == nil {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Saved servers").font(.headline)
                    ForEach(selection.servers, id:\.self) { server in
                        let current = server == selection.api?.baseURL && !selection.local
                        HStack(spacing: 10) {
                            Button {
                                issue = nil
                                Task { await selection.connect(server) }
                            } label: {
                                serverButton(selection.title(of: server),
                                             detail: serverAddress(server) + "\n" + lastUsed(server, current: current),
                                             icon: current ? "checkmark.circle.fill" : "server.rack")
                            }
                            .buttonStyle(.plain)
                            if current, let update, update.showsUpdateBadge {
                                Button { update.review(from: .servers) } label: { OCServerUpdateBadge() }
                                    .buttonStyle(.plain)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("Review server update")
                            }
                            Menu {
                                if server == selection.api?.baseURL && !selection.local {
                                    Button("Disconnect…", systemImage: "eject") { disconnecting = true }
                                }
                                Button("Rename", systemImage: "pencil") {
                                    newName = selection.title(of: server)
                                    renaming = server
                                }
                                Button("Forget on this device", systemImage: "trash", role: .destructive) {
                                    removing = (server, OCKeptRecording.hasRecordings(profile: server.absoluteString))
                                }
                            } label: {
                                Image(systemName: "ellipsis").font(.body).foregroundStyle(palette.muted)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("Server options")
                        }
                        if current, let update, let row = update.settingsRow {
                            OCServerUpdateSettingsRow(title: row.title, detail: row.detail, version: row.version,
                                                      icon: row.icon, action: row.opensUpdate ? { update.review(from: .servers) }
                                                        : row.retriesCheck ? { update.refreshSoon() } : nil)
                                .duetCard(cornerRadius: 18)
                                .accessibilityIdentifier("servers.update")
                        }
                    }
                }
            }
        }
    }

    private func pairingForm(_ preview: OCPairingReview?) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 14) {
                if let preview {
                    Label("Pair with OpenCode", systemImage: "server.rack").font(.headline)
                    Text(preview.server.absoluteString).font(.callout.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("server.review-address")
                    Text("This device will have full access to the server. Check the address before pairing.")
                        .font(.footnote).foregroundStyle(palette.muted)
                } else {
                    // A connected device mostly comes here to add another device.
                    if let api = selection.api, !selection.local {
                        Button("Pair another device", systemImage:"qrcode") { showLink = true }
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("server.invite")
                            .sheet(isPresented: $showLink) { OCPairCode(api:api) }
                        Divider()
                    }
                    Text("Pair with a server").font(.headline)
                    #if os(iOS)
                    Button("Scan pairing code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .ocProminent().controlSize(.large)
                    #endif
                    #if os(iOS)
                    Text("You can also paste a pairing link. A connected device makes one under Pair another device.")
                        .foregroundStyle(palette.muted).font(.subheadline)
                    #else
                    Text("Paste a pairing link. A connected device makes one under Pair another device.")
                        .foregroundStyle(palette.muted).font(.subheadline)
                    #endif
                    SecureField("Pairing link", text: $text)
                        .autocorrectionDisabled().ocField()
                        .focused($editingLink).privacySensitive().accessibilityIdentifier("server.link")
                        .id("server.link")
                        .submitLabel(.go)
                        .onSubmit { review(text) }
                }
                // The button appears once there is something to continue with.
                if preview != nil || !text.isEmpty {
                    Button(preview == nil ? "Continue" : "Pair with OpenCode") {
                        if let preview {
                            issue = nil
                            Task.immediate {
                                await selection.connect(preview.server, review: preview, owner: listID)
                            }
                        } else { review(text) }
                    }
                    .ocProminent().controlSize(.large)
                    .accessibilityIdentifier("server.confirm")
                }
                if preview != nil {
                    Button("Use another link") {
                        preview?.discard()
                        issue = nil
                    }
                    .buttonStyle(.borderless).frame(minHeight: 44)
                }
            }
            .padding(20).background(palette.surface, in: RoundedRectangle(cornerRadius:23))
            if selection.loading { ProgressView("Connecting to OpenCode…") }
            if let notice = issue ?? selection.error {
                Label(notice, systemImage:"exclamationmark.circle").font(.callout).foregroundStyle(palette.warn)
            }
            if selection.local && preview == nil {
                Button("Stop the server on this Mac…") { disconnecting = true }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func review(_ link: String) {
        editingLink = false
        do {
            pairing = try OCPairingReview(link)
            text = ""
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func serverAddress(_ server: URL) -> String {
        [server.host, server.port.map(String.init)].compactMap { $0 }.joined(separator: ":")
    }

    private func lastUsed(_ server: URL, current: Bool) -> String {
        if current { return String(localized: "Connected now") }
        guard let used = selection.known[server.absoluteString]?.used else { return String(localized: "Saved on this device") }
        return String(localized: "Last used \(used.formatted(.relative(presentation: .named)))")
    }

    private func serverButton(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName:icon).font(.title2).foregroundStyle(palette.accentInk)
            VStack(alignment:.leading, spacing:3) {
                Text(verbatim: title).font(.headline)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
                    .multilineTextAlignment(.leading)
            }
            Spacer()
            Image(systemName:"chevron.right").font(.footnote).foregroundStyle(palette.muted)
        }
        .padding(17).background(palette.surface, in:RoundedRectangle(cornerRadius:20))
        .contentShape(Rectangle())
    }
}

struct OCPairCode: View {
    let api: OCAPI
    @Environment(\.dismiss) private var dismiss
    @State private var invitation: (link:String, expiry:Date)?
    @State private var qr: CGImage?
    @State private var issue: String?
    @State private var refresh = UUID()

    var body: some View {
        NavigationStack {
            ScrollView {
                pairingTools
                    .multilineTextAlignment(.center).padding(24)
                    .frame(maxWidth:.infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Pair another device")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } } }
            .task(id:refresh) {
                invitation = nil
                issue = nil
                do {
                    let made = try await OCPairing.invitation(api)
                    // Drawn once: the countdown below redraws every second.
                    qr = code(made.link)
                    invitation = made
                }
                catch { issue = OCServerSelection.explain(error) }
            }
        }
        #if os(macOS)
        .frame(width:460,height:560)
        #endif
    }

    private var pairingTools: some View {
        VStack(spacing:16) {
            Text(api.baseURL.absoluteString).font(.headline)
            if let invitation {
                TimelineView(.periodic(from:.now, by:1)) { context in
                    if invitation.expiry > context.date {
                        VStack(spacing: 14) {
                            if let qr {
                                Image(decorative:qr, scale:1).interpolation(.none).resizable()
                                    .scaledToFit().frame(maxWidth:240,maxHeight:240)
                                    .padding(14).background(.white,in:RoundedRectangle(cornerRadius:20))
                                    .privacySensitive()
                            }
                            Text("Expires in \(invitation.expiry, style:.timer)").monospacedDigit()
                            Text("Scan with Unbound, or AirDrop the link to your other device. Only share with a device you trust. Pairing gives it full access to this server.")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal:false,vertical:true)
                            if let pairing = try? OCPairing(link:invitation.link), let url = pairing.appLink {
                                ShareLink(item:url,preview:SharePreview("Pair with OpenCode")) {
                                    Label("Share one-time link",systemImage:"square.and.arrow.up")
                                }
                                .accessibilityIdentifier("server.share-invitation")
                                .privacySensitive()
                            }
                        }
                    } else { Button("Get a new code") { refresh = UUID() } }
                }
            } else if let issue { Text(issue) }
            else { ProgressView("Creating pairing link…") }
        }
    }

    private func code(_ value: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from:image.extent)
    }
}
