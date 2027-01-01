import SwiftUI

/// The limits OpenCode reports for a model. Zero means that it doesn't know one.
struct OCContextLimit: Sendable, Hashable {
    let context: Int
    let input: Int?
    let output: Int

    init?(native: OCValue) {
        guard let context = native["context"].int, context >= 0 else { return nil }
        self.context = context
        input = native["input"].int.flatMap { $0 > 0 ? $0 : nil }
        output = max(0, native["output"].int ?? 0)
    }

    /// OpenCode shortens a chat against the smaller of the two limits.
    var window: Int? {
        let window = context > 0 ? min(input ?? context, context) : input ?? 0
        return window > 0 ? window : nil
    }
}

/// One model's window in the main settings or in one project. OpenCode applies it to every chat there that uses the model.
struct OCContextWindow: Sendable, Equatable {
    static let allowed = 16_000...10_000_000

    let model: OCModelReference
    private let reported: OCContextLimit?
    private let mainReported: OCContextLimit?
    private let hidesReported: Bool
    private let restored: OCContextLimit?
    /// The file that is edited here.
    var configured: OCValue
    /// The main settings, when that file belongs to a project. Nil for the main settings themselves.
    let main: OCValue?
    /// The window this model has here without the project's own amount.
    let full: Int?

    init(option: OCModelOption, configured: OCValue, main: OCValue? = nil, full: Int? = nil,
         mainReported: OCContextLimit? = nil, hidesReported: Bool = false, restored: OCContextLimit? = nil) {
        model = option.reference
        reported = option.limit
        self.mainReported = mainReported
        self.hidesReported = hidesReported
        self.restored = restored
        self.configured = configured
        self.main = main
        self.full = main.flatMap { Self.savedLimit(in: $0, for: option.reference, reported: mainReported)?.window }
            ?? mainReported?.window ?? full
    }

    /// A saved amount does not depend on the catalog having caught up.
    var limit: OCContextLimit? {
        Self.savedLimit(in: configured, for: model, reported: reported)
            ?? main.flatMap { Self.savedLimit(in: $0, for: model, reported: mainReported ?? reported) }
            ?? (hidesReported ? restored ?? mainReported : reported ?? mainReported)
    }

    private static func savedLimit(in configuration: OCValue, for model: OCModelReference,
                                   reported: OCContextLimit?) -> OCContextLimit? {
        let saved = configuration["providers"][model.providerID]["models"][model.modelID]["limit"]
        guard saved["context"].int != nil || saved["input"].int != nil else { return nil }
        return OCContextLimit(native: [
            "context": saved["context"].int.map(number) ?? 0,
            "input": saved["input"],
            "output": saved["output"].int.map(number) ?? number(reported?.output ?? 0)
        ])
    }

    private var provider: OCValue { configured["providers"][model.providerID] }
    private var configuredLimit: [String: OCValue] { provider["models"][model.modelID]["limit"].object }
    var projectOnly: Bool { main != nil && main?["providers"][model.providerID] == .null && provider["package"] != .null }
    /// An amount in the main settings can hide what the model has, so a project offers the usual amounts then.
    var mainIsSet: Bool {
        let limit = limitPath.reduce(main ?? .null) { $0[$1] }
        return limit["context"] != .null || limit["input"] != .null
    }
    private var limitPath: [String] { ["providers", model.providerID, "models", model.modelID, "limit"] }

    var isLocal: Bool { OCProviderName.isLocal(model.providerID) }
    var isSet: Bool { configuredLimit["context"] != nil || configuredLimit["input"] != nil }
    /// OpenCode asks these for their models and windows itself, wherever they run.
    private static let discovered: Set<String> = ["lmstudio", "ollama"]
    /// A provider the owner added has no catalog behind it, so removing the amount would leave the model without one.
    var canReset: Bool {
        // A project always has the main settings to go back to.
        if main != nil { return true }
        guard provider["package"] == .null else { return false }
        if Self.discovered.contains(model.providerID) { return true }
        return !isLocal && provider["settings"]["baseURL"] == .null
    }

    var presets: [Int] {
        guard let window = limit?.window else { return isLocal ? [65_536, 131_072, 262_144] : [200_000, 1_000_000] }
        if isLocal { return [65_536, 131_072, 262_144].filter { $0 != window || isSet && canReset } }
        // A smaller window than this is usually all that the model has.
        return [200_000, 1_000_000].filter { $0 != window && (isSet || mainIsSet || window > 200_000) || $0 == window && isSet }
    }

    var amounts: [Int] {
        var offered: Set<Int> = if let full {
            Set([full] + (isLocal ? [131_072, 65_536] : [400_000, 200_000]).filter { $0 < full })
        } else {
            Set(isLocal ? [262_144, 131_072, 65_536] : [1_000_000, 400_000, 200_000])
        }
        if let current = limit?.window { offered.insert(current) }
        return offered.sorted(by: >)
    }

    func amountTitle(_ tokens: Int) -> String {
        let title = Self.short(tokens)
        return amounts.contains { $0 != tokens && Self.short($0) == title } ? tokens.formatted() : title
    }

    /// Where OpenCode starts to shorten a chat, unless the owner set a different reserve.
    func shortensAt(_ window: Int) -> Int? {
        let own = configured["compaction"], inherited = main?["compaction"] ?? .null
        guard own["buffer"] == .null, inherited["buffer"] == .null,
              (own["auto"].bool ?? inherited["auto"].bool) != false else { return nil }
        return window - max(window * 15 / 100, window >= 32_000 ? 16_000 : 0)
    }

    /// The one place in the configuration to write. A nil value removes it.
    func edit(_ window: Int?) -> (path: [String], value: OCValue?) {
        var updated = configuredLimit
        if let window {
            // The reply also has to fit in the context limit when the model has a separate input limit.
            if limit?.input != nil || reported?.input != nil || updated["input"] != nil {
                updated["input"] = Self.number(window)
                let reserve = max(0, updated["output"]?.int ?? limit?.output ?? reported?.output ?? 0)
                updated["context"] = Self.number(window + reserve)
            } else {
                updated["context"] = Self.number(window)
            }
            return (limitPath, .object(updated))
        }
        updated["context"] = nil
        updated["input"] = nil
        guard updated.isEmpty else { return (limitPath, .object(updated)) }
        // Leave no empty entries behind for a model that has no other settings.
        return (OCJSONDocument.removal(of: limitPath, in: configured), nil)
    }

    func matches(_ window: Int?, in configuration: OCValue) -> Bool {
        let saved = limitPath.reduce(configuration) { $0[$1] }
        guard let window else { return saved["context"] == .null && saved["input"] == .null }
        return OCContextLimit(native: saved)?.window == window
    }

    private static func number(_ value: Int) -> OCValue { .number(Decimal(value)) }

    static func short(_ tokens: Int) -> String {
        let binary = tokens > 0 && tokens % 1_000 != 0 && tokens % 1_024 == 0
        let kilo = binary ? 1_024 : 1_000
        let mega = kilo * kilo
        return tokens >= mega
            ? (Double(tokens) / Double(mega)).formatted(.number.precision(.fractionLength(0...1))) + "M"
            : (Double(tokens) / Double(kilo)).formatted(.number.precision(.fractionLength(0))) + "K"
    }

    /// Accepts 131072, 131,072, 128K and 1M.
    static func parse(_ text: String) -> Int? {
        var digits = text.uppercased().filter { !$0.isWhitespace }
        var scale = Decimal(1)
        if digits.hasSuffix("K") { scale = 1_000; digits.removeLast() }
        else if digits.hasSuffix("M") { scale = 1_000_000; digits.removeLast() }
        if scale == 1 { digits.removeAll { ",.".contains($0) } }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              digits.filter({ $0 == "." }).count <= 1,
              let number = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let value = OCValue.number(number * scale).int
        return value.flatMap { allowed.contains($0) ? $0 : nil }
    }
}

struct OCContextWindowFiles: Sendable {
    let file: OCFile
    let configured: OCValue
    let main: OCFile?
    let inherited: OCValue?

    init(file: OCFile, main: OCFile?) throws {
        self.file = file
        configured = try file.document.value
        self.main = main
        inherited = try main?.document.value
    }
}

/// Display the verified file to every open picker without waiting for their catalog reads.
@MainActor @Observable
final class OCContextWindowChanges {
    private(set) var globalDirectory: String?
    private(set) var revision = 0
    private struct Clear {
        let stale: Set<Int>
        var resolved: OCContextLimit?
    }
    private var configurations: [String: OCValue] = [:]
    private var removed: [String: [String: Clear]] = [:]

    func rememberReported(_ options: [OCModelOption], in directory: String, readAt started: Int) {
        guard revision == started, var resets = removed[directory] else { return }
        for option in options {
            // A catalog-wide event can't prove that this particular model was rebuilt.
            guard var reset = resets[option.id], let size = option.limit?.window,
                  !reset.stale.contains(size) else { continue }
            reset.resolved = option.limit
            resets[option.id] = reset
        }
        removed[directory] = resets
    }

    func refresh(using client: OCModelClient, project: String?) async {
        let started = revision
        guard let files = try? await client.contextWindowFiles(project: project), !Task.isCancelled else { return }
        remember(files, readAt: started)
    }

    func remember(_ files: OCContextWindowFiles, readAt started: Int) {
        guard revision == started else { return }
        globalDirectory = files.main?.directory ?? files.file.directory
        configurations[files.file.directory] = files.configured
        if let main = files.main { configurations[main.directory] = files.inherited }
    }

    func remember(_ preferences: OCModelPreferences, readAt started: Int) {
        guard revision == started, !preferences.file.displayOnly else { return }
        globalDirectory = preferences.main?.directory ?? preferences.file.directory
        configurations[preferences.file.directory] = preferences.configured
        if let main = preferences.main { configurations[main.directory] = main.configured }
    }

    func saved(_ file: OCFile, replacing before: OCContextWindow, option: OCModelOption) {
        guard let configured = try? file.document.value else { return }
        revision += 1
        configurations[file.directory] = configured
        if before.main == nil { globalDirectory = file.directory }
        let after = OCContextWindow(option: option, configured: configured, main: before.main)
        if after.isSet {
            removed[file.directory]?[option.id] = nil
        } else if before.isSet {
            // The catalog may still reflect either a previous read or the amount just removed.
            removed[file.directory, default: [:]][option.id] = Clear(
                stale: Set([option.limit?.window, before.limit?.window].compactMap { $0 })
            )
        }
    }

    func settings(for option: OCModelOption, project: String?, fallback: OCModelPreferences? = nil,
                  mainReported: OCModelOption? = nil, reviewed: OCContextWindowFiles? = nil) -> OCContextWindow? {
        let global = reviewed?.main?.directory ?? globalDirectory ?? fallback?.main?.directory ?? fallback?.file.directory
        guard let directory = reviewed?.file.directory ?? project ?? global,
              let configured = reviewed?.configured ?? configurations[directory] ?? fallback?.configured else { return nil }
        let inherited: OCValue? = if let reviewed { reviewed.inherited }
            else { global.flatMap { directory == $0 ? nil : configurations[$0] ?? fallback?.main?.configured } }
        let main = mainReported ?? fallback?.main?.catalog.option(option.reference)
        let globalClear = global.flatMap { removed[$0]?[option.id] }
        let ownClear = removed[directory]?[option.id]
        let sameProvider = global == directory || (inherited?["providers"][option.reference.providerID] != .null
            || configured["providers"][option.reference.providerID]["package"] == .null)
        let appliedClear = ownClear ?? (sameProvider ? globalClear : nil)
        let hide = option.limit?.window.map { appliedClear?.stale.contains($0) == true } ?? false
        let hideMain = main?.limit?.window.map { globalClear?.stale.contains($0) == true } ?? false
        return OCContextWindow(option: option, configured: configured, main: inherited,
                               mainReported: hideMain ? globalClear?.resolved : main?.limit,
                               hidesReported: hide, restored: appliedClear?.resolved)
    }
}

struct OCContextWindowConflict: LocalizedError {
    var errorDescription: String? { "These settings changed. Try again to refresh." }
}

struct OCContextWindowPage: View {
    let api: OCAPI
    let option: OCModelOption
    /// The folder of the project whose own amount this is. Nil for the main settings.
    var project: String?
    let requiresModelCheck: Bool
    let close: () -> Void

    private enum Choice: Hashable { case automatic, amount(Int), other }

    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var file: OCFile?
    @State private var loaded: OCContextWindowFiles?
    @State private var settings: OCContextWindow?
    @State private var reported: OCModelOption?
    @State private var modelRemoved = false
    @State private var modelReadError: String?
    @State private var modelReadAttempt = 0
    @State private var original: Choice?
    @State private var choice: Choice = .automatic
    @State private var amount = ""
    @State private var originalAmount = ""
    @State private var saving = false
    @State private var error: String?
    @State private var failedSave: (window: Int?, file: OCFile)?
    @FocusState private var editing: Bool

    init(api: OCAPI, option: OCModelOption, project: String? = nil, preview: OCContextWindow? = nil,
         requiresModelCheck: Bool = false, close: @escaping () -> Void) {
        self.api = api
        self.option = option
        self.project = project
        self.requiresModelCheck = requiresModelCheck
        self.close = close
        _settings = State(initialValue: preview)
        if let preview {
            let (choice, amount) = Self.selection(in: preview)
            _choice = State(initialValue: choice)
            _amount = State(initialValue: amount)
        }
    }

    private var chosen: Int? {
        switch choice {
        case .automatic: nil
        case .amount(let tokens): tokens
        case .other: OCContextWindow.parse(amount)
        }
    }
    private var changed: Bool { original != nil && (choice != original || choice == .other && amount != originalAmount) }
    private var ready: Bool {
        file != nil && canUseModel && (changed || canRetrySave) && !saving
            && catalogs?.reloading != true && (choice == .automatic || chosen != nil)
    }
    private var canUseModel: Bool { !modelRemoved && (!requiresModelCheck || reported != nil) }
    private var canRetrySave: Bool {
        guard let failedSave else { return false }
        return failedSave.window == chosen && (choice == .automatic || chosen != nil)
    }
    private var providerName: String { OCProviderName.title(option.reference.providerID) }
    private var currentOption: OCModelOption { reported ?? option }
    private struct ModelRead: Equatable {
        let directory: String
        let attempt: Int
    }
    private var catalogRead: OCCatalogRead<ModelRead>? {
        guard let directory = loaded?.file.directory, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: ModelRead(directory: directory, attempt: modelReadAttempt),
                             revision: catalogs?.revision(.models, in: directory, including: loaded?.main?.directory))
    }

    private func window(in files: OCContextWindowFiles) -> OCContextWindow {
        catalogs?.contextWindows.settings(for: currentOption, project: project, reviewed: files)
            ?? OCContextWindow(option: currentOption, configured: files.configured, main: files.inherited)
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Context window")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: option.name).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("How much of a chat this model reads at once. When it is nearly full, OpenCode shortens the earlier messages.")
                    .font(.subheadline).foregroundStyle(palette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            if let settings {
                choices(settings)
                    .disabled(file == nil || !canUseModel)
            } else if error == nil {
                ProgressView("Loading…").frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if let error, failedSave == nil || canRetrySave {
                OCSettingsProblem(text: error) { Task { await retry() } }
                    .accessibilityIdentifier("context.error")
            }
            if modelRemoved {
                OCSettingsProblem(text: String(localized: "This model is no longer available here.")) { modelReadAttempt += 1 }
            } else if let modelReadError {
                OCSettingsProblem(text: modelReadError) { modelReadAttempt += 1 }
            }
        }
        .disabled(saving)
        .ocEditingPage(changed: changed, busy: saving)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView().controlSize(.small) } else {
                    Button("Save") { Task { await save() } }.disabled(!ready)
                        .accessibilityIdentifier("context.save")
                }
            }
        }
        .task { await load() }
        .task(id: catalogRead) { [catalogRead] in
            guard let catalogRead else { return }
            let windows = catalogs?.contextWindows
            let stamp = windows?.revision
            let directory = catalogRead.scope.directory
            do {
                let latest = try await OCModelClient(api: api).reportedContextModel(option.id, in: directory)
                guard !Task.isCancelled, catalogRead == self.catalogRead, let loaded else { return }
                modelReadError = nil
                modelRemoved = latest == nil
                reported = latest
                if let stamp, let latest { windows?.rememberReported([latest], in: directory, readAt: stamp) }
                // Keep the owner's draft and the exact file they reviewed.
                settings = window(in: loaded)
            } catch {
                if requiresModelCheck, reported == nil, !Task.isCancelled, catalogRead == self.catalogRead {
                    modelReadError = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func choices(_ settings: OCContextWindow) -> some View {
        OCSettingsGroup(note: note(settings)) {
            if settings.canReset {
                row(.automatic, title: project == nil ? String(localized: "OpenCode’s choice") : String(localized: "Same as main Settings"),
                    detail: settings.isSet ? String(localized: "Removes your amount") : described(settings))
            } else if let window = settings.limit?.window, !settings.presets.contains(window) {
                row(.amount(window), title: String(localized: "As it is set up now"), detail: described(settings))
            }
            if settings.canReset, case .amount(let tokens) = choice, !settings.presets.contains(tokens) {
                row(.amount(tokens), title: OCContextWindow.short(tokens), detail: detail(tokens, settings))
            }
            ForEach(settings.presets, id: \.self) { tokens in
                row(.amount(tokens), title: OCContextWindow.short(tokens), detail: detail(tokens, settings))
            }
            row(.other, title: String(localized: "Other amount"), detail: nil)
            if choice == .other {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Tokens", text: $amount, prompt: Text(verbatim: "128000").foregroundStyle(palette.muted))
                        .monospacedDigit().autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.characters).keyboardType(.numbersAndPunctuation)
                        #endif
                        .focused($editing)
                        .ocField(needsAttention: !amount.isEmpty && chosen == nil)
                        .accessibilityLabel("Tokens")
                        .accessibilityIdentifier("context.amount")
                    if !amount.isEmpty, chosen == nil {
                        Text("Enter a number from 16,000 to 10 million, such as 128000 or 128K.")
                            .font(.footnote).foregroundStyle(palette.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
            }
        }
        if let warning = warning(settings) {
            Label(warning, systemImage: "exclamationmark.circle").font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("context.warning")
        }
    }

    private func note(_ settings: OCContextWindow) -> String {
        let scope = project == nil ? String(localized: "Applies to every chat that uses this model on this server.")
            : String(localized: "Applies to every chat here that uses this model.")
        guard let chosen, let start = settings.shortensAt(chosen) else { return scope }
        return String(localized: "Shortens at about \(OCContextWindow.short(start)) tokens.") + " " + scope
    }

    private func row(_ value: Choice, title: String, detail: String?) -> some View {
        OCSettingsChoice(title: title, note: detail, selected: choice == value) {
            choice = value
            editing = value == .other
        }
    }

    private func described(_ settings: OCContextWindow) -> String {
        guard let window = settings.limit?.window else { return String(localized: "OpenCode doesn’t know this model’s limit") }
        let size = String(localized: "\(OCContextWindow.short(window)) tokens")
        guard let start = settings.shortensAt(window) else { return size }
        return size + ". " + String(localized: "Shortens at about \(OCContextWindow.short(start)).")
    }

    private func detail(_ tokens: Int, _ settings: OCContextWindow) -> String? {
        if tokens >= 1_000_000 { return String(localized: "Only for models that accept this much") }
        guard let window = settings.limit?.window, tokens < window else { return nil }
        return settings.isLocal ? String(localized: "Uses less memory") : String(localized: "Uses less of your plan in long chats")
    }

    private func warning(_ settings: OCContextWindow) -> String? {
        guard let chosen, changed, chosen > settings.limit?.window ?? 0 else { return nil }
        return settings.isLocal
            ? String(localized: "\(providerName) has its own limit. A larger number here does not raise it, and messages above that limit fail.")
            : String(localized: "Long chats use your plan faster at this size, because every step sends the whole chat again. Messages above the model’s own limit fail.")
    }

    private func load(keepingChoice: Bool = false) async {
        let (wanted, typed) = (choice, amount)
        error = nil
        do {
            let readAt = catalogs?.contextWindows.revision
            let files = try await OCModelClient(api: api).contextWindowFiles(project: project)
            try Task.checkCancellation()
            if let readAt { catalogs?.contextWindows.remember(files, readAt: readAt) }
            loaded = files
            let file = files.file
            self.file = file
            let settings = window(in: files)
            self.settings = settings
            (choice, amount) = Self.selection(in: settings)
            original = choice
            originalAmount = amount
            if keepingChoice {
                switch wanted {
                case .automatic where !settings.canReset: break
                case .amount(let tokens) where !settings.presets.contains(tokens) && choice != wanted:
                    choice = .other
                    amount = String(tokens)
                default: (choice, amount) = (wanted, typed)
                }
                if choice == .automatic || chosen != nil {
                    failedSave = Self.retryAfterRefresh(chosen, file: file, settings: settings)
                }
            }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private static func selection(in settings: OCContextWindow) -> (Choice, String) {
        if settings.canReset, !settings.isSet { return (.automatic, "") }
        let limit = settings.limit?.window
        if let limit, settings.presets.contains(limit) || !settings.canReset { return (.amount(limit), "") }
        return (.other, limit.map(String.init) ?? "")
    }

    nonisolated static func retryAfterRefresh(_ window: Int?, file: OCFile, settings: OCContextWindow) -> (window: Int?, file: OCFile)? {
        // The project file can match while its task overlays still need the change.
        guard settings.main != nil, settings.matches(window, in: settings.configured) else { return nil }
        return (window, file)
    }

    private func retry() async {
        guard !saving, catalogs?.reloading != true else { return }
        guard let failedSave else {
            saving = true
            defer { saving = false }
            await load(keepingChoice: original != nil)
            return
        }
        guard canRetrySave else { return }
        await save(failedSave.window, reviewed: failedSave.file, retrying: true)
    }

    private func save() async {
        guard ready, let file else { return }
        if canRetrySave { await retry() }
        else { await save(chosen, reviewed: file, retrying: false) }
    }

    private func save(_ window: Int?, reviewed file: OCFile, retrying: Bool) async {
        guard !saving, canUseModel, catalogs?.reloading != true, let settings else { return }
        editing = false
        error = nil
        failedSave = nil
        saving = true
        defer { saving = false }
        do {
            let client = OCModelClient(api: api)
            let option = currentOption
            let windows = catalogs?.contextWindows
            let publish: OCModelClient.ContextReceipt = { saved, before in
                windows?.saved(saved, replacing: before, option: option)
            }
            if retrying {
                try await client.retryContextWindow(window, option: option, project: project, reviewed: file, didSave: publish)
            } else {
                try await client.setContextWindow(window, settings: settings, file: file, didSave: publish)
            }
            close()
        } catch {
            if error is OCContextWindowConflict { self.file = nil }
            else { failedSave = (window, file) }
            let detail = error.localizedDescription
            self.error = detail
            let readAt = catalogs?.contextWindows.revision
            if let actual = try? await OCAPI.$readTimeout.withValue(5, operation: {
                try await OCModelClient(api: api).contextWindowFiles(project: project)
            }) {
                if let readAt { catalogs?.contextWindows.remember(actual, readAt: readAt) }
                let now = self.window(in: actual)
                let value = now.limit?.window.map(OCContextWindow.short)
                    ?? (now.canReset && !now.isSet ? String(localized: "OpenCode’s choice") : String(localized: "Unknown"))
                self.error = detail + "\n" + String(localized: "Saved setting: \(value)")
            }
        }
    }
}
