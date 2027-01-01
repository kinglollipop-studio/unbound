import Dispatch
import Foundation
import Observation
import Synchronization

/// The draft still uses its original inline JSON. Only scheduling and the in-process snapshot comparison change.
@Observable @MainActor final class OCDraftWriter {
    struct Opening {
        let draft: OCDraftFile?
        let awaitingDisk: Bool
    }

    struct WriteResult: Sendable {
        let saved: Result<Void, any Error>
        let archiveFailed: Bool
    }

    typealias Completion = @MainActor @Sendable (WriteResult) -> Void

    private struct WeakScope { weak var writer: OCDraftWriter? }
    @Observable @MainActor fileprivate final class FailedScopes {
        var writers: [URL: OCDraftWriter] = [:]
    }
    private static var scopes: [URL: WeakScope] = [:]
    /// Only a failed accepted write survives the last chat reference. Retry or a newer successful write releases it.
    private static let failedScopes = FailedScopes()

    static func scoped(to path: URL, profile: String? = nil,
                       store: @escaping @Sendable (OCDraftFile, URL) throws -> Void = { try $0.store(at: $1) }) -> OCDraftWriter {
        if let writer = scopes[path]?.writer {
            if let profile { writer.profile = profile }
            return writer
        }
        scopes = scopes.filter { $0.value.writer != nil }
        let writer = OCDraftWriter(path: path, store: store)
        writer.profile = profile
        scopes[path] = WeakScope(writer: writer)
        return writer
    }

    static func failedDraftProfiles(excluding path: URL) -> Set<String> {
        Set(failedScopes.writers.values.filter { $0.path != path }.compactMap(\.profile))
    }

    static func retryFailed() {
        // Reconcile failures even if the worker has finished but the main-actor result hasn't arrived.
        for writer in scopes.values.compactMap(\.writer) {
            writer.retryFailedCheckpoint()
        }
    }

    /// Quit is a synchronous boundary, including saves from chats already closed or removed from the workspace.
    static func finishWrites() {
        let writers = scopes.values.compactMap(\.writer)
        for writer in writers { writer.drain() }
        for writer in writers where writer.retryFailedCheckpoint() { writer.drain() }
    }

    private let queue = DispatchQueue(label: "Unbound.unsent-draft", qos: .userInitiated)
    private let disk: Disk
    private let path: URL
    var file: URL { path }
    @ObservationIgnored private var profile: String?
    @ObservationIgnored private var pending: Batch?
    @ObservationIgnored private var latest: Request?
    private(set) var checkpointFailed = false
    #if os(iOS)
    @ObservationIgnored private var outstandingBatches = 0
    @ObservationIgnored private var backgroundTime: OCBackgroundTime?
    #endif

    init(path: URL, store: @escaping @Sendable (OCDraftFile, URL) throws -> Void = { try $0.store(at: $1) }) {
        self.path = path
        disk = Disk(path: path, store: store)
    }

    func open() throws -> Opening {
        // A reopened chat can show accepted local edits even while the disk worker is encoding them.
        reconcileCheckpoint()
        if let latest { return .init(draft: latest.draft, awaitingDisk: true) }
        return .init(draft: try load(), awaitingDisk: false)
    }

    func load() throws -> OCDraftFile? {
        let result: Result<OCDraftFile?, any Error> = barrier { [disk] in Result { try disk.load() } }
        return try result.get()
    }

    func keepUnreadableDraft() throws -> URL {
        reconcileCheckpoint()
        guard latest == nil else { throw CocoaError(.fileWriteUnknown) }
        let result: Result<URL, any Error> = barrier { [disk] in Result { try disk.keepUnreadableDraft() } }
        return try result.get()
    }

    func drain() {
        barrier {}
        reconcileCheckpoint()
    }

    func writeVisitorFeedback(_ text: String) throws {
        try writeVisitorFeedback { try $0.prepareVisitorFeedback(text) }
    }

    func writeVisitorFeedback(_ batch: OCVisitorFeedbackBatch) throws {
        try writeVisitorFeedback { try $0.prepareVisitorFeedback(batch) }
    }

    private func writeVisitorFeedback(_ prepare: @escaping @Sendable (inout OCDraftFile) throws -> Void) throws {
        reconcileCheckpoint()
        if let latest {
            var draft = latest.draft
            try prepare(&draft)
            try commit(draft, recovery: latest.recovery).saved.get()
            return
        }
        let result: Result<Void, any Error> = barrier { [disk] in
            Result {
                var draft = try disk.load() ?? OCDraftFile()
                try prepare(&draft)
                try disk.write(Request(draft: draft, recovery: nil)).saved.get()
            }
        }
        try result.get()
    }

    /// Once a batch starts its snapshot can't change. At most one replaceable batch waits behind it.
    func enqueue(_ draft: OCDraftFile, recovery: OCParkedTakeBack? = nil, completion: Completion? = nil) {
        let request = Request(draft: draft, recovery: recovery)
        latest = request
        if pending?.replace(with: request, completion: completion) == true { return }
        let batch = Batch(request, completion: completion)
        pending = batch
        #if os(iOS)
        if outstandingBatches == 0 { backgroundTime = OCBackgroundTime("Save unsent draft") }
        outstandingBatches += 1
        #endif
        // The queue retains this scope until the accepted work finishes, not the thread or its view.
        queue.async { [self, disk] in
            let work = batch.take()
            let result = disk.write(work.request)
            work.request.result.withLock { $0 = result }
            let completions = work.completions
            let id = work.request.id
            Task { @MainActor in
                self.finished(batch, id: id, result: result)
                for completion in completions { completion(result) }
            }
        }
    }

    func commit(_ draft: OCDraftFile, recovery: OCParkedTakeBack? = nil) -> WriteResult {
        let request = Request(draft: draft, recovery: recovery)
        let result = barrier { [disk] in disk.write(request) }
        // The caller hasn't published a failed transactional edit/send. Don't recover that proposal on reopen.
        if case .success = result.saved { clearCheckpoint() }
        return result
    }

    private func finished(_ batch: Batch, id: UUID, result: WriteResult) {
        if pending === batch { pending = nil }
        #if os(iOS)
        outstandingBatches -= 1
        if outstandingBatches == 0 {
            backgroundTime?.end()
            backgroundTime = nil
        }
        #endif
        finishCheckpoint(id: id, result: result)
    }

    private func reconcileCheckpoint() {
        // A worker may already be done even though its main-actor completion has not run.
        guard let latest, let result = latest.result.withLock({ $0 }) else { return }
        finishCheckpoint(id: latest.id, result: result)
    }

    @discardableResult
    private func retryFailedCheckpoint() -> Bool {
        reconcileCheckpoint()
        guard let latest, let result = latest.result.withLock({ $0 }), case .failure = result.saved else { return false }
        enqueue(latest.draft, recovery: latest.recovery)
        return true
    }

    private func finishCheckpoint(id: UUID, result: WriteResult) {
        guard latest?.id == id else { return }
        switch result.saved {
        case .success:
            clearCheckpoint()
        case .failure:
            checkpointFailed = true
            if Self.failedScopes.writers[path] == nil { Self.failedScopes.writers[path] = self }
        }
    }

    private func clearCheckpoint() {
        latest = nil
        checkpointFailed = false
        if Self.failedScopes.writers[path] != nil { Self.failedScopes.writers[path] = nil }
    }

    private func barrier<Value: Sendable>(_ work: @escaping @Sendable () -> Value) -> Value {
        // A later enqueue must not replace a batch on the older side of a read or commit.
        pending = nil
        let result = Mutex<Value?>(nil)
        let finished = DispatchSemaphore(value: 0)
        // async, not queue.sync: GCD must not run encoding or I/O on the waiting main thread.
        queue.async {
            let value = work()
            result.withLock { $0 = value }
            finished.signal()
        }
        finished.wait()
        return result.withLock { $0! }
    }

    private final class Request: Sendable {
        let id = UUID()
        let draft: OCDraftFile
        let recovery: OCParkedTakeBack?
        let result = Mutex<WriteResult?>(nil)

        init(draft: OCDraftFile, recovery: OCParkedTakeBack?) {
            self.draft = draft
            self.recovery = recovery
        }
    }

    private final class Batch: Sendable {
        struct Work: Sendable {
            var request: Request
            var completions: [Completion]
        }

        private let work: Mutex<Work?>

        init(_ request: Request, completion: Completion?) {
            work = Mutex(Work(request: request, completions: completion.map { [$0] } ?? []))
        }

        func replace(with request: Request, completion: Completion?) -> Bool {
            work.withLock { pending in
                guard let current = pending else { return false }
                // A recovery copy records where the held draft was found. Its write must stay
                // ahead of a later open instead of being replaced while it waits for the queue.
                guard current.request.recovery == nil, request.recovery == nil else { return false }
                pending?.request = request
                if let completion { pending?.completions.append(completion) }
                return true
            }
        }

        func take() -> Work {
            work.withLock { pending in
                let next = pending!
                pending = nil
                return next
            }
        }
    }

    private final class Disk: Sendable {
        private enum Stamp: Equatable, Sendable {
            case missing
            case file(inode: UInt64, modified: Date, size: UInt64)
        }

        private struct Saved: Sendable {
            var draft: (OCDraftFile, Stamp)?
            var archived: OCOutgoing?
        }

        private let path: URL
        private let store: @Sendable (OCDraftFile, URL) throws -> Void
        private let saved = Mutex(Saved())

        init(path: URL, store: @escaping @Sendable (OCDraftFile, URL) throws -> Void) {
            self.path = path
            self.store = store
        }

        func load() throws -> OCDraftFile? {
            if let (draft, written) = saved.withLock({ $0.draft }), stamp() == written {
                return written == .missing ? nil : draft
            }
            saved.withLock { $0.draft = nil }
            do {
                let draft = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: path))
                if let stamp = stamp() { saved.withLock { $0.draft = (draft, stamp) } }
                return draft
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                if stamp() == .missing { saved.withLock { $0.draft = (.init(), .missing) } }
                return nil
            }
        }

        func keepUnreadableDraft() throws -> URL {
            let fm = FileManager.default
            guard let original = stamp(), case .file = original else { throw CocoaError(.fileReadUnknown) }
            let bytes = try Data(contentsOf: path, options: .mappedIfSafe)
            guard (try? JSONDecoder().decode(OCDraftFile.self, from: bytes)) == nil else {
                throw CocoaError(.fileWriteUnknown)
            }
            let backup = path.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            // Keep the file's existing permissions and protection, and never clear the original
            // until the backup is readable and matches the same bytes.
            try fm.copyItem(at: path, to: backup)
            guard try Data(contentsOf: backup, options: .mappedIfSafe) == bytes,
                  stamp() == original, try Data(contentsOf: path, options: .mappedIfSafe) == bytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try fm.removeItem(at: path)
            saved.withLock { $0.draft = nil }
            return backup
        }

        func write(_ request: Request) -> WriteResult {
            saved.withLock { state in
                var archiveFailed = false
                if let recovery = request.recovery {
                    if state.archived != recovery.draft {
                        do {
                            try recovery.keep(for: path)
                            state.archived = recovery.draft
                        } catch { archiveFailed = true }
                    }
                } else {
                    state.archived = nil
                }
                let result = Result<Void, any Error> {
                    if let (previous, written) = state.draft, stamp() == written, previous == request.draft { return }
                    state.draft = nil
                    try store(request.draft, path)
                    if let written = stamp() { state.draft = (request.draft, written) }
                }
                return .init(saved: result, archiveFailed: archiveFailed)
            }
        }

        private func stamp() -> Stamp? {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
                guard attrs[.type] as? FileAttributeType == .typeRegular,
                      let inode = attrs[.systemFileNumber] as? NSNumber,
                      let modified = attrs[.modificationDate] as? Date,
                      let size = attrs[.size] as? NSNumber else { return nil }
                return .file(inode: inode.uint64Value, modified: modified, size: size.uint64Value)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                return .missing
            } catch { return nil }
        }
    }
}
