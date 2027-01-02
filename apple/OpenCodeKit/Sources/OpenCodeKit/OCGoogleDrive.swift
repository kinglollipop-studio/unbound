import SwiftUI
import UniformTypeIdentifiers

/// Google Drive, through the plugin on the server that saves and opens files there.
struct OCGoogleDrive: Sendable {
    static let pluginID = "unbound.drive"
    static let main = "main"
    static let summary = String(localized: "Where agents keep finished files")
    static let heldWarning = String(localized: "This upload may already be in Google Drive. It won't be sent again automatically.")
    let api: OCAPI
    let directory: String

    struct Status: Identifiable, Equatable, Sendable {
        enum State: String, Sendable { case setup, signIn, connected }
        var id: String { OCGoogleDrive.pluginID }
        let state: State
        /// The name of the connection the plugin adds to OpenCode.
        let server: String?
        let integrationID: String?
        let keyPage: URL?
        let savesFinished: Bool
        let waiting: Int
        let held: Int
        let reason: String?

        var automaticallyWaiting: Int { max(waiting - held, 0) }

        init?(_ value: OCValue) {
            guard let state = value["state"].string.flatMap(State.init) else { return nil }
            self.state = state
            server = value["server"].string
            integrationID = value["integrationID"].string.flatMap { OCIntegrationAuth.validID($0) ? $0 : nil }
            keyPage = OCIntegrationAuth.httpsURL(value["keyPage"].string)
            savesFinished = value["saveFinished"].bool != false
            waiting = max(value["waiting"].int ?? 0, 0)
            held = max(value["held"].int ?? 0, 0)
            reason = OCIntegrationAuth.display(value["reason"].string, limit: 600)
        }

        /// Whether the directory of connections shows it. It belongs with Notion and the other places for documents.
        func fits(_ category: OCConnectionCategory, search: String, statusLabel: String? = nil) -> Bool {
            [.all, .productivity].contains(category)
                && OpenCodeMCPPreset.matches(search, preset: nil, labels: ["Google Drive", OCGoogleDrive.summary, statusLabel ?? label])
        }

        var label: String {
            switch state {
            case .setup: String(localized: "Set up")
            case .signIn: String(localized: "Sign in")
            case .connected: String(localized: "Connected")
            }
        }
    }

    enum UploadOutcome: Equatable, Sendable {
        case waiting, held(String?), saved(OCDriveFile), discarded, gone

        init?(_ value: OCValue) {
            switch value["state"].string {
            case "waiting": self = .waiting
            case "held": self = .held(OCIntegrationAuth.display(value["reason"].string, limit: 600))
            case "saved":
                guard let file = OCDriveFile(value["file"]), file.action == .saved else { return nil }
                self = .saved(file)
            case "discarded": self = .discarded
            case "gone": self = .gone
            default: return nil
            }
        }
    }

    enum UploadDecision: String, Sendable { case retry, discard }

    struct Folder: Identifiable, Hashable, Sendable {
        let id: String
        let name: String

        init(id: String, name: String) { (self.id, self.name) = (id, name) }

        init?(_ value: OCValue) {
            guard let id = value["id"].string, !id.isEmpty, let name = value["name"].string else { return nil }
            self.init(id: id, name: name)
        }
    }

    /// The folder that something saves to.
    enum Place: Equatable, Sendable {
        /// Made the first time something is saved.
        case later
        case ready(Folder)
        /// It was deleted, or is in the trash.
        case lost(String)

        init?(_ value: OCValue) {
            switch value["state"].string {
            case "none": self = .later
            case "ready":
                guard let folder = Folder(value) else { return nil }
                self = .ready(folder)
            case "lost": self = .lost(value["name"].string ?? "")
            default: return nil
            }
        }

        var folder: Folder? { if case .ready(let folder) = self { folder } else { nil } }
    }

    /// Nil when the server doesn't have the plugin.
    func status() async throws -> Status? {
        do {
            guard let status = Status(try await call("status")) else {
                throw OCError("Google Drive didn’t return its status.")
            }
            return status
        } catch let error as OCError where error.rpcUnavailable {
            return nil
        }
    }

    func refreshedStatus(previous: Status?) async -> Status? {
        do { return try await status() }
        catch { return previous }
    }

    func setKey(file: String) async throws { try await ask("setKey", ["file": .string(file)]) }
    func setKey(id: String, secret: String) async throws {
        try await ask("setKey", ["client_id": .string(id), "client_secret": .string(secret)])
    }
    func removeKey() async throws {
        try await ask("removeKey")
        await OCDriveCache.shared.clear()
    }
    func setSavesFinished(_ on: Bool) async throws { try await ask("setSaveFinished", ["on": .bool(on)]) }

    /// `owner` is `main`, or the conversation at the top of a project or channel.
    func place(of owner: String) async throws -> Place {
        guard let place = Place(try await ask("getFolder", ["owner": .string(owner)])) else {
            throw OCError("Google Drive didn’t return the folder.")
        }
        return place
    }

    func refreshedPlace(of owner: String, previous: Place?) async -> Place? {
        do {
            guard try await status()?.state == .connected else { return nil }
            return try await place(of: owner)
        } catch let error as OCError where error.rpcUnavailable {
            return nil
        } catch { return previous }
    }

    func choose(_ folder: Folder, for owner: String, gather: Bool) async throws {
        try await ask("setFolder", ["owner": .string(owner), "id": .string(folder.id), "gather": .bool(gather)])
    }

    func folders(in parent: String) async throws -> (parent: String?, folders: [Folder]) {
        let answer = try await ask("listFolders", ["parent": .string(parent)])
        return (answer["parent"]["name"].string, answer["folders"].array.compactMap(Folder.init))
    }

    func makeFolder(_ name: String, in parent: String) async throws -> Folder {
        guard let folder = Folder(try await ask("makeFolder", ["parent": .string(parent), "name": .string(name)])["folder"]) else {
            throw OCError("Google Drive didn’t confirm the new folder.")
        }
        return folder
    }

    func outcome(_ id: String) async throws -> UploadOutcome {
        try await uploadOutcome("outcome", ["id": .string(id)])
    }

    func resolveUpload(_ id: String, decision: UploadDecision) async throws -> UploadOutcome {
        try await uploadOutcome("resolveUpload", ["id": .string(id), "decision": .string(decision.rawValue)])
    }

    // MARK: Showing a file inside Unbound

    /// What Google Drive says about a file. An older plugin has no such method.
    func fileInfo(_ id: String) async throws -> OCDriveInfo {
        let answer = try await inlineAnswer("fileInfo", ["id": .string(id)])
        guard let info = OCDriveInfo(answer), info.id == id else {
            throw OCError(String(localized: "Google Drive didn’t describe this file."))
        }
        return info
    }

    /// Starts a copy on the server, ready to be read in chunks.
    func startFile(_ id: String) async throws -> OCDriveStart {
        let answer = try await inlineAnswer("fileStart", ["id": .string(id)])
        guard let started = OCDriveStart(answer) else {
            throw OCError(String(localized: "Google Drive didn’t start sending this file."))
        }
        return started
    }

    func readChunk(token: String, offset: Int64, length: Int) async throws -> Data {
        let answer = try await inlineAnswer("fileChunk", [
            "token": .string(token), "offset": .number(Decimal(Int(offset))), "length": .number(Decimal(length))
        ])
        guard let encoded = answer["base64"].string, let data = Data(base64Encoded: encoded),
              answer["length"].int == data.count else {
            throw OCError(String(localized: "Google Drive sent an unreadable part of this file."))
        }
        return data
    }

    func finishFile(_ token: String) async {
        await Task.detached { [self] in
            _ = try? await call("fileFinish", ["token": .string(token)])
        }.value
    }

    private func inlineAnswer(_ method: String, _ input: OCValue) async throws -> OCValue {
        let answer = try await call(method, input)
        guard answer["ok"].bool == true else {
            throw OCError(OCIntegrationAuth.display(answer["message"].string, limit: 600)
                ?? String(localized: "Google Drive didn’t answer."))
        }
        return answer
    }

    private func uploadOutcome(_ method: String, _ input: OCValue) async throws -> UploadOutcome {
        guard let outcome = UploadOutcome(try await ask(method, input)) else {
            throw OCError(String(localized: "The server didn’t return the upload status."))
        }
        return outcome
    }

    func signOut(_ status: Status) async throws {
        guard let id = status.integrationID else { return }
        let auth = OCIntegrationAuth(api: api, directory: directory)
        for connection in try await auth.integration(id).connections { try await auth.changeCredential(connection, remove: true) }
        await OCDriveCache.shared.clear()
    }

    /// The plugin explains what went wrong in words for the owner.
    @discardableResult private func ask(_ method: String, _ input: OCValue = [:]) async throws -> OCValue {
        let answer = try await call(method, input)
        guard answer["ok"].bool == true else {
            throw OCError(OCIntegrationAuth.display(answer["message"].string, limit: 600) ?? String(localized: "Google Drive didn’t answer."))
        }
        return answer
    }

    private func call(_ method: String, _ input: OCValue = [:]) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}

/// Google Drive in Connections: three steps once, then what it does.
struct OCGoogleDrivePage: View {
    let drive: OCGoogleDrive
    @State private var status: OCGoogleDrive.Status?
    let onChange: (OCGoogleDrive.Status?) -> Void
    @State private var place: OCGoogleDrive.Place?
    @State private var openedGoogle = false
    @State private var choosingFile = false
    @State private var clientID = ""
    @State private var secret = ""
    @State private var signingIn = false
    @State private var disconnecting = false
    @State private var picker: OCDriveFolderChoice?
    @State private var working = false
    @State private var error: String?
    @State private var attempt = 0
    @State private var readID: UUID?
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase

    private struct Reading: Hashable {
        let active: Bool
        let attempt: Int
    }

    init(drive: OCGoogleDrive, status: OCGoogleDrive.Status, onChange: @escaping (OCGoogleDrive.Status?) -> Void) {
        self.drive = drive
        _status = State(initialValue: status)
        self.onChange = onChange
    }

    var body: some View {
        OCSettingsScroll(title: "Google Drive") {
            HStack(spacing: 14) {
                ConnectionLogo(service: "google-drive", title: "Google Drive", size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Google Drive").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    if let status {
                        Text(status.state == .connected ? "Connected" : "Not connected").font(.subheadline).foregroundStyle(palette.muted)
                    }
                }
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            if let error { OCSettingsProblem(text: error) { attempt += 1 } }
            if let status {
                if status.held > 0 {
                    OCSettingsGroup(note: String(localized: "Use the file card in its original conversation to retry or discard the waiting copy.")) {
                        OCSettingsLine(title: String(localized: "Uploads on hold"), note: status.reason ?? OCGoogleDrive.heldWarning,
                                       value: status.held.formatted(), dot: palette.warn, indicator: nil)
                    }
                }
                if status.state == .connected { connected(status) } else { steps(status) }
            }
        }
        .disabled(working)
        .task(id: Reading(active: phase == .active, attempt: attempt)) {
            if phase == .active, !working {
                error = nil
                await read()
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            perform { try await drive.setKey(file: Self.text(of: result.get())) }
        }
        .sheet(isPresented: $signingIn, onDismiss: { attempt += 1 }) {
            if let id = status?.integrationID {
                OCSignIn(api: drive.api, directory: drive.directory, integrationID: id, onChange: { attempt += 1 },
                         automatic: true, serviceName: "Google Drive", verifiedLogo: "google-drive")
            }
        }
        .confirmationDialog("Disconnect Google Drive?", isPresented: $disconnecting, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                guard let status else { return }
                perform {
                    try await drive.signOut(status)
                    updateStatus(nil, afterMutation: true)
                }
            }
        } message: {
            Text("Your files stay in Drive. You can sign in again at any time.")
        }
        .ocPage($picker, onClose: { attempt += 1 }) { choice in OCDriveFolderPage(choice: choice, done: { picker = nil }) }
    }

    // MARK: Setting up

    @ViewBuilder private func steps(_ status: OCGoogleDrive.Status) -> some View {
        Text("Agents can find, open and save files in your Drive.").padding(.horizontal, 4)
        let hasKey = status.state == .signIn
        step("1. Make your own key", done: hasKey || openedGoogle) {
            Text("Check that the type is Desktop app, press Create, then download the file Google gives you. It’s free.")
                .font(.subheadline).foregroundStyle(palette.muted)
            Button("Open Google") {
                guard let page = status.keyPage else { return }
                openedGoogle = true
                openURL(page)
            }
            .buttonStyle(OCWideButtonStyle(.primary)).disabled(status.keyPage == nil)
            .accessibilityIdentifier("drive.key.open")
            // Someone who made it earlier only needs the next step.
            Button("I have the file") { openedGoogle = true }.buttonStyle(OCWideButtonStyle(.ghost))
        }
        step("2. Add the file", done: hasKey, waits: !openedGoogle && !hasKey) {
            Text("Choose the file you just downloaded. It’s kept on your server.")
                .font(.subheadline).foregroundStyle(palette.muted)
            Button("Choose file") { choosingFile = true }.buttonStyle(OCWideButtonStyle(.primary))
                .accessibilityIdentifier("drive.key.choose")
            DisclosureGroup("Paste it instead") {
                VStack(spacing: 10) {
                    TextField("Client ID", text: $clientID).textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("Client secret", text: $secret).textFieldStyle(.roundedBorder)
                    Button("Add") {
                        perform {
                            try await drive.setKey(id: clientID, secret: secret)
                            (clientID, secret) = ("", "")
                        }
                    }
                    .buttonStyle(OCWideButtonStyle(.secondary)).disabled(clientID.isEmpty || secret.isEmpty)
                    .accessibilityIdentifier("drive.key.add")
                }
                .padding(.top, 8)
            }
            .tint(palette.accentInk)
            if let page = status.keyPage { Link("Open Google again", destination: page).frame(minHeight: 44) }
        }
        step("3. Sign in", done: false, waits: !hasKey) {
            Button("Sign in with Google") { signingIn = true }.buttonStyle(OCWideButtonStyle(.primary))
                .disabled(status.integrationID == nil)
                .accessibilityIdentifier("drive.signin")
            Button("Use a different key") {
                openedGoogle = false
                perform { try await drive.removeKey() }
            }
            .buttonStyle(OCWideButtonStyle(.ghost))
        }
    }

    private func step(_ title: LocalizedStringKey, done: Bool, waits: Bool = false,
                      @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(done ? palette.muted : palette.ink)
                if done { Image(systemName: "checkmark").foregroundStyle(palette.ok).accessibilityLabel("Done") }
            }
            if !done, !waits { content() }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 18)
        .opacity(waits ? 0.5 : 1)
    }

    /// Google's file is under a kilobyte.
    private static func text(of url: URL) throws -> String {
        let authorized = url.startAccessingSecurityScopedResource()
        defer { if authorized { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 20_001), data.count <= 20_000, let text = String(data: data, encoding: .utf8) else {
            throw OCError("That isn’t the file Google gave you. It ends in .json.")
        }
        return text
    }

    // MARK: Connected

    @ViewBuilder private func connected(_ status: OCGoogleDrive.Status) -> some View {
        OCSettingsGroup(note: String(localized: "Finished reports, videos, recordings and app builds go to the project’s folder inside the main one. Rename or move folders in Drive whenever you like.")) {
            Button {
                picker = .init(drive: drive, owner: OCGoogleDrive.main, current: place?.folder,
                               at: .init(id: "root", name: String(localized: "My Drive")))
            } label: { OCDriveFolderLine(title: String(localized: "Main folder"), place: place, unmade: String(localized: "Not made yet")) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("drive.main")
            OCSettingsSwitch(title: String(localized: "Save finished work"), isOn: Binding {
                status.savesFinished
            } set: { on in
                perform { try await drive.setSavesFinished(on) }
            }, id: "drive.saves")
            OCSettingsLine(title: String(localized: "Can see"), value: String(localized: "Your whole Drive"), indicator: nil)
            if status.automaticallyWaiting > 0 {
                OCSettingsLine(title: String(localized: "Waiting to be sent"), note: status.held == 0 ? status.reason : nil,
                               value: status.automaticallyWaiting.formatted(), dot: palette.warn, indicator: nil)
            }
        }
        Button("Disconnect") { disconnecting = true }
            .buttonStyle(OCWideButtonStyle(.secondary))
            .accessibilityIdentifier("drive.disconnect")
    }

    // MARK: Reading

    nonisolated static func shouldPublishStatus(_ next: OCGoogleDrive.Status?, previous: OCGoogleDrive.Status?,
                                               afterMutation: Bool) -> Bool {
        !afterMutation && (next == nil || next != previous)
    }

    private func updateStatus(_ next: OCGoogleDrive.Status?, afterMutation: Bool) {
        let publish = Self.shouldPublishStatus(next, previous: status, afterMutation: afterMutation)
        if next != status { status = next }
        if next?.state != .connected {
            place = nil
            picker = nil
        }
        if publish { onChange(next) }
    }

    private func read(afterMutation: Bool = false) async {
        let ticket = UUID()
        readID = ticket
        do {
            let next = try await drive.status()
            guard !Task.isCancelled, readID == ticket else { return }
            updateStatus(next, afterMutation: afterMutation)
            guard let next else {
                error = String(localized: "Google Drive is unavailable.")
                return
            }
            guard next.state == .connected else { return }
            let main = try await drive.place(of: OCGoogleDrive.main)
            if !Task.isCancelled, readID == ticket { place = main }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, readID == ticket { self.error = OCServerSelection.explain(error) }
        }
    }

    private func perform(_ work: @escaping () async throws -> Void) {
        guard !working, status != nil else { return }
        working = true
        readID = nil
        error = nil
        Task {
            defer { working = false }
            do { try await work() } catch { self.error = OCServerSelection.explain(error) }
            await read(afterMutation: true)
            onChange(status)
        }
    }
}

/// A button as wide as the page, for the one thing to do next.
struct OCWideButtonStyle: ButtonStyle {
    let kind: DuetButtonKind

    init(_ kind: DuetButtonKind) { self.kind = kind }

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, kind: kind) }

    private struct Label: View {
        let configuration: Configuration
        let kind: DuetButtonKind
        @Environment(\.duetPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(.semibold)).multilineTextAlignment(.center)
                .foregroundStyle(kind == .primary ? palette.primaryButtonForeground : palette.ink)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: kind == .ghost ? 44 : 50)
                .background(kind == .primary ? palette.primaryButtonBackground : kind == .secondary ? palette.subtle : .clear, in: Capsule())
                .contentShape(Capsule())
                .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
        }
    }
}

/// A row that names the Drive folder something saves to.
struct OCDriveFolderLine: View {
    let title: String
    var icon: String?
    let place: OCGoogleDrive.Place?
    /// What it is called until it is made.
    let unmade: String
    @Environment(\.duetPalette) private var palette

    var body: some View {
        switch place {
        case .ready(let folder): OCSettingsLine(title: title, icon: icon, value: folder.name)
        case .lost(let name):
            OCSettingsLine(title: title, icon: icon, note: String(localized: "“\(name)” was deleted. Files wait until you choose another."),
                           value: String(localized: "Missing"), dot: palette.warn)
        case .later: OCSettingsLine(title: title, icon: icon, value: unmade)
        case nil: OCSettingsLine(title: title, icon: icon)
        }
    }
}

/// The folder being chosen, and for whom.
struct OCDriveFolderChoice: Identifiable {
    let drive: OCGoogleDrive
    let owner: String
    let current: OCGoogleDrive.Folder?
    /// The folder this page shows.
    let at: OCGoogleDrive.Folder
    var above: [String] = []
    var id: String { at.id }

    func inside(_ folder: OCGoogleDrive.Folder, parent: String) -> Self {
        .init(drive: drive, owner: owner, current: current, at: folder, above: above + [parent])
    }
}

/// The folders in one Drive folder. Opening one shows what is in it, and it can be used from there.
struct OCDriveFolderPage: View {
    let choice: OCDriveFolderChoice
    var checkConnection: (@MainActor () async -> Void)? = nil
    let done: () -> Void
    @State private var name: String?
    @State private var folders: [OCGoogleDrive.Folder]?
    @State private var next: OCDriveFolderChoice?
    @State private var newName = ""
    @State private var naming = false
    @State private var gather = true
    @State private var working = false
    @State private var error: String?
    @State private var attempt = 0
    @FocusState private var typing: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase

    private var isMain: Bool { choice.owner == OCGoogleDrive.main }
    private var title: String { name ?? choice.at.name }
    /// My Drive itself can't be the main folder, and the main folder can't be a project's.
    private var isTop: Bool { choice.above.isEmpty }

    var body: some View {
        OCSettingsScroll(title: isMain ? String(localized: "Main folder") : String(localized: "Google Drive folder")) {
            Text(verbatim: (choice.above + [title]).joined(separator: " › "))
                .font(.subheadline).foregroundStyle(palette.muted).padding(.horizontal, 16)
            if let error { OCSettingsProblem(text: error) { attempt += 1 } }
            if let folders { list(folders) } else if error == nil { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24) }
            if isTop {
                Text("Open a folder to use it.").font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16)
            } else if choice.at.id == choice.current?.id {
                Text("This is the folder in use.").font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16)
            } else {
                if isMain {
                    OCSettingsGroup {
                        OCSettingsSwitch(title: String(localized: "Bring project folders along"), isOn: $gather, id: "drive.gather")
                    }
                }
                Button("Use “\(title)”", action: use)
                    .buttonStyle(OCWideButtonStyle(.primary))
                    .accessibilityIdentifier("drive.folder.use")
            }
        }
        .disabled(working)
        .ocEscapeGoesBack()
        .task(id: attempt) { await load() }
        .task(id: phase) { if phase == .active, let checkConnection { await checkConnection() } }
        // The page that opens is of the same kind as this one. A destination for a kind of value is only
        // looked up once on the way down, so each page has a destination of its own.
        .navigationDestination(isPresented: Binding { next != nil } set: { if !$0 { next = nil } }) {
            if let next { OCDriveFolderPage(choice: next, checkConnection: checkConnection, done: done).id(next.id) }
        }
    }

    private func list(_ folders: [OCGoogleDrive.Folder]) -> some View {
        OCSettingsGroup {
            ForEach(folders) { folder in
                Button { next = choice.inside(folder, parent: title) } label: {
                    OCSettingsLine(title: folder.name, icon: "folder",
                                   value: folder.id == choice.current?.id ? String(localized: "In use") : nil)
                }
                .buttonStyle(.plain)
            }
            if naming {
                HStack(spacing: 12) {
                    TextField("Folder name", text: $newName).textFieldStyle(.plain).focused($typing)
                        .submitLabel(.done).onSubmit(make)
                    Button("Make", action: make).buttonStyle(.plain).foregroundStyle(palette.accentInk)
                        .frame(minHeight: 44)
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 16).frame(minHeight: 50)
                .onAppear { typing = true }
            } else {
                Button { naming = true } label: {
                    Text("New folder").foregroundStyle(palette.accentInk).padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("drive.folder.new")
            }
        }
    }

    private func load() async {
        error = nil
        do {
            let found = try await choice.drive.folders(in: choice.at.id)
            guard !Task.isCancelled else { return }
            folders = found.folders
            name = found.parent
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { self.error = OCServerSelection.explain(error) }
        }
    }

    private func make() {
        let wanted = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return }
        perform {
            let folder = try await choice.drive.makeFolder(wanted, in: choice.at.id)
            (naming, newName) = (false, "")
            if folders?.contains(folder) == false { folders?.append(folder) }
            next = choice.inside(folder, parent: title)
        }
    }

    private func use() {
        perform {
            try await choice.drive.choose(choice.at, for: choice.owner, gather: isMain && gather)
            done()
        }
    }

    private func perform(_ work: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await work() } catch { self.error = OCServerSelection.explain(error) }
        }
    }
}
