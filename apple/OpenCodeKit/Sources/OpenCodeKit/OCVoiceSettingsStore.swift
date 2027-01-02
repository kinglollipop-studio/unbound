import Foundation
import Observation

/// The stock file lives beside `watch-address`, not in OpenCode's configuration.
@MainActor @Observable
final class OCVoiceSettingsStore {
    static let shared = OCVoiceSettingsStore(defaults: .standard)
    private static let fileName = "unbound-voice.json"
    private typealias Fields = [String: OCValue]

    private let defaults: UserDefaults
    private var documents: [String: Fields] = [:]
    @ObservationIgnored private var reading: [String: (id: UUID, task: Task<Bool, Never>, legacy: String?)] = [:]
    @ObservationIgnored private var saving: Set<String> = []
    @ObservationIgnored private var saveWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(defaults: UserDefaults) { self.defaults = defaults }

    func snapshot(api: OCAPI) -> OCVoiceSettings {
        let fields = cached(api.pendingTaskScope) ?? [:]
        return .init(voice: fields["voice"]?.string,
                     speed: fields["speed"]?.string.flatMap(OCVoiceSettings.Speed.init(rawValue:)) ?? .normal,
                     replyTiming: fields["replyTiming"]?.string.flatMap(OCVoiceSettings.ReplyTiming.init(rawValue:)) ?? .normal,
                     style: OCVoiceSettings.boundedStyle(fields["style"]?.string ?? ""),
                     callFeedback: fields["callFeedback"]?.bool ?? true)
    }

    func startIn(api: OCAPI) -> String? { Self.destination(cached(api.pendingTaskScope)?["startIn"]?.string) }

    #if !os(watchOS)
    func dictation(api: OCAPI) throws -> OCDictationChoice? {
        guard let value = cached(api.pendingTaskScope)?["dictation"], value != .null else { return nil }
        guard let choice = try? JSONDecoder().decode(OCDictationChoice.self, from: JSONEncoder().encode(value)) else {
            throw OCError("The saved dictation model couldn’t be read. Choose a model again in Dictation settings.")
        }
        return choice
    }

    func saveDictation(_ choice: OCDictationChoice, api: OCAPI) async throws {
        let value = try JSONDecoder().decode(OCValue.self, from: JSONEncoder().encode(choice))
        try await saveFields(api: api) { $0["dictation"] = value }
    }
    #endif

    /// Unknown on a cold device until the sidecar is read. A call can start silently meanwhile.
    func resolvedCallFeedback(api: OCAPI) -> Bool? {
        cached(api.pendingTaskScope).map { $0["callFeedback"]?.bool ?? true }
    }

    /// A cold call can give the existing refresh a little longer without delaying a call with cached settings.
    func pendingCallSnapshot(api: OCAPI, until deadline: ContinuousClock.Instant,
                             sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
                                 try await Task.sleep(until: $0)
                             }) -> Task<OCVoiceSettings, Never>? {
        let key = api.pendingTaskScope
        guard let refresh = reading[key]?.task, cached(key) == nil else { return nil }
        return Task { [self] in
            let (snapshots, result) = AsyncStream.makeStream(of: OCVoiceSettings.self)
            // Waiting on Task.value doesn't respond to cancellation. Don't put the shared read in a task group.
            let read = Task { [weak self] in
                _ = await refresh.value
                if !Task.isCancelled, ContinuousClock.now < deadline, let self {
                    result.yield(snapshot(api: api))
                }
                result.finish()
            }
            let timeout = Task {
                try? await sleepUntil(deadline)
                result.finish()
            }
            defer { read.cancel(); timeout.cancel() }
            for await settings in snapshots { return settings }
            return .init()
        }
    }

    /// True when the server's settings were actually read (or the missing file means defaults).
    @discardableResult
    func refresh(api: OCAPI, migratingStartIn legacy: String? = nil) -> Task<Bool, Never>? {
        let key = api.pendingTaskScope
        if let current = reading[key] {
            if let legacy = Self.destination(legacy) { reading[key]?.legacy = legacy }
            return current.task
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return false }
            await waitForSave(key)
            guard !Task.isCancelled else { return false }
            defer { if reading[key]?.id == id { reading[key] = nil } }
            var loaded = false
            do {
                let file = try await Self.read(api: api)
                try Task.checkCancellation()
                let existing = Self.validFields(file.original)
                if let existing { remember(existing, key: key) }
                else if file.original == nil, cached(key) == nil { remember([:], key: key) }
                loaded = existing != nil || file.original == nil
                // Migrate only an actual saved widget choice, and never overwrite a damaged file.
                if let destination = reading[key]?.legacy, existing?["startIn"] == nil,
                   file.original == nil || existing != nil {
                    var fields = existing ?? [:]
                    fields["startIn"] = .string(destination)
                    saving.insert(key)
                    defer { saving.remove(key) }
                    // Another device might have already migrated or saved this while we were reading.
                    try await OCAPI.$readTimeout.withValue(6) { _ = try await file.verifyUnchanged(api: api) }
                    try await Self.write(fields, file: file, api: api)
                    remember(fields, key: key)
                }
            } catch {
                // A failed, missing or partial read leaves the last known local choice in place.
            }
            return loaded
        }
        reading[key] = (id, task, Self.destination(legacy))
        return task
    }

    func save(_ settings: OCVoiceSettings, api: OCAPI, startIn: String? = nil) async throws {
        try await saveFields(api: api) { fields in
            fields["voice"] = settings.voice.flatMap { $0.isEmpty ? nil : .string($0) }
            fields["speed"] = settings.speed == .normal ? nil : .string(settings.speed.rawValue)
            fields["replyTiming"] = settings.replyTiming == .normal ? nil : .string(settings.replyTiming.rawValue)
            let style = OCVoiceSettings.boundedStyle(settings.style)
            fields["style"] = style.isEmpty ? nil : .string(style)
            fields["callFeedback"] = settings.callFeedback ? nil : .bool(false)
            if let startIn = Self.destination(startIn) { fields["startIn"] = .string(startIn) }
        }
    }

    private func saveFields(api: OCAPI, update: (inout Fields) -> Void) async throws {
        let key = api.pendingTaskScope
        guard saving.insert(key).inserted else { throw OCError("Voice settings are already being saved. Try again.") }
        defer { finishSaving(key) }
        reading.removeValue(forKey: key)?.task.cancel()

        let file = try await Self.read(api: api)
        guard (file.original?.count ?? 0) <= 65_536 else {
            throw OCError("The shared voice settings file is too large to save.")
        }
        var fields = Self.fields(file.original) ?? cached(key) ?? [:]
        update(&fields)
        try await Self.write(fields, file: file, api: api)
        remember(fields, key: key)
    }

    private static func read(api: OCAPI) async throws -> OCFile {
        try await OCAPI.$readTimeout.withValue(6) {
            let directory = try await OCGlobalConfig(api: api).globalDirectory()
            return try await OCFile.read(api: api, directory: directory, name: fileName)
        }
    }

    private static func write(_ fields: Fields, file: OCFile, api: OCAPI) async throws {
        let payload = try JSONEncoder().encode(fields)
        guard payload.count <= 65_536 else { throw OCError("The shared voice settings file is too large to save.") }
        try Task.checkCancellation()
        // The native endpoint replaces bytes in one request, without changing or reloading configuration.
        // It has no compare-and-swap: nearly simultaneous saves on different devices are best effort.
        let query = OCAPI.location(file.directory).merging(["path": file.name]) { _, name in name }
        try await api.upload(payload, to: "/api/experimental/fs/write", query: query)
        let confirmed = try? await OCAPI.$readTimeout.withValue(6) {
            try await OCFile.read(api: api, directory: file.directory, name: file.name)
        }
        guard Self.fields(confirmed?.original) == fields else {
            throw OCError("OpenCode couldn’t confirm your voice settings were saved. Try again.")
        }
    }

    private func waitForSave(_ key: String) async {
        guard saving.contains(key) else { return }
        await withCheckedContinuation { continuation in
            saveWaiters[key, default: []].append(continuation)
        }
    }

    private func finishSaving(_ key: String) {
        saving.remove(key)
        let waiters = saveWaiters.removeValue(forKey: key) ?? []
        for waiter in waiters { waiter.resume() }
    }

    private func cached(_ key: String) -> Fields? {
        documents[key] ?? Self.validFields(defaults.data(forKey: Self.cacheKey(key)))
    }

    private func remember(_ fields: Fields, key: String) {
        guard documents[key] != fields else { return }
        documents[key] = fields
        if let data = try? JSONEncoder().encode(fields) { defaults.set(data, forKey: Self.cacheKey(key)) }
    }

    private static func cacheKey(_ key: String) -> String { "unbound.voice.settings." + key }

    private static func fields(_ data: Data?) -> Fields? {
        guard let data, data.count <= 65_536 else { return nil }
        return try? JSONDecoder().decode(Fields.self, from: data)
    }

    private static func validFields(_ data: Data?) -> Fields? {
        guard let result = fields(data),
              ["voice", "speed", "replyTiming", "style", "startIn"].allSatisfy({ key in
                  result[key].map { $0 == .null || $0.string != nil } ?? true
              }),
              result["callFeedback"].map({ $0 == .null || $0.bool != nil }) ?? true else { return nil }
        return result
    }

    private static func destination(_ name: String?) -> String? {
        guard let name, name == "everything" || name == "lastVoice" else { return nil }
        return name
    }
}
