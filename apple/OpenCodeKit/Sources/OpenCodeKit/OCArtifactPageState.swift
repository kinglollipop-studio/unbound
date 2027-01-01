import Foundation
import Observation

/// One private workspace per paired server and publication, independent of its revision.
@MainActor @Observable final class OCArtifactPageState {
    enum Request: Equatable, Sendable {
        case load
        case save(String)

        init?(_ body: [String: Any]) {
            switch body["stateAction"] as? String {
            case "load" where body.count == 1: self = .load
            case "save" where body.count == 2:
                guard let json = body["json"] as? String else { return nil }
                self = .save(json)
            default: return nil
            }
        }
    }

    enum Reply: Equatable, Sendable {
        case loaded(String)
        case saved
    }

    private final class Reference {
        weak var value: OCArtifactPageState?
        init(_ value: OCArtifactPageState) { self.value = value }
    }

    private nonisolated static let limit = 4 * 1_024 * 1_024
    private static var opened: [URL: Reference] = [:]

    static func file(for item: OCArtifactItem, profile: String, in folder: URL? = nil) -> URL {
        let name = OCDraftFile.path(profile: profile, id: "artifact-page-state:" + item.pinID)
        let root = folder ?? name.deletingLastPathComponent()
        return root.appending(path: "ArtifactPageState").appending(path: name.lastPathComponent)
    }

    static func open(_ item: OCArtifactItem, profile: String) -> OCArtifactPageState {
        let file = file(for: item, profile: profile)
        if let state = opened[file]?.value { return state }
        opened = opened.filter { $0.value.value != nil }
        let state = OCArtifactPageState(file: file)
        opened[file] = Reference(state)
        return state
    }

    private let file: URL
    private let disk = DispatchQueue(label: "Unbound.ArtifactPageState", qos: .userInitiated)
    private(set) var generation = UUID()
    private(set) var previewGeneration = UUID()
    private(set) var hasSavedState: Bool
    private(set) var isResetting = false
    private(set) var isInUse = false

    init(file: URL) {
        self.file = file
        hasSavedState = FileManager.default.fileExists(atPath: file.path)
    }

    func receive(_ request: Request, generation: UUID,
                 reply: @escaping @MainActor @Sendable (Result<Reply, any Error>) -> Void) {
        guard !isResetting, generation == self.generation else {
            reply(.failure(OCError("This workspace has been reset. Reopen the page to keep editing.")))
            return
        }
        isInUse = true
        onDisk({ try Self.apply(request, at: $0) }) { result in
            if case .success(.saved) = result, generation == self.generation { self.hasSavedState = true }
            reply(result)
        }
    }

    private nonisolated static func apply(_ request: Request, at file: URL) throws -> Reply {
        switch request {
        case .load:
            let reader: FileHandle
            do { reader = try FileHandle(forReadingFrom: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return .loaded("null")
            }
            defer { try? reader.close() }
            let bytes = try reader.read(upToCount: limit + 1) ?? Data()
            return .loaded(try object(in: bytes))
        case .save(let json):
            guard json.utf8.count <= limit else { throw OCError("The workspace exceeds 4 MiB.") }
            let bytes = Data(json.utf8)
            _ = try object(in: bytes)
            try write(bytes, to: file)
            return .saved
        }
    }

    func reset() async throws {
        guard !isResetting else { return }
        isResetting = true
        generation = UUID()
        defer {
            // Replace the visible WebView only after earlier saves and the removal have finished.
            isResetting = false
            previewGeneration = UUID()
        }
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, any Error>) in
            onDisk({ file in
                do { try FileManager.default.removeItem(at: file) }
                catch let error as CocoaError where error.code == .fileNoSuchFile {}
            }, reply: { result.resume(with: $0) })
        }
        hasSavedState = false
    }

    // Enqueue synchronously in bridge receipt order; parse and write off the UI thread.
    private func onDisk<T: Sendable>(_ work: @escaping @Sendable (URL) throws -> T,
                                     reply: @escaping @MainActor @Sendable (Result<T, any Error>) -> Void) {
        let file = file
        disk.async {
            let result = Result { try work(file) }
            DispatchQueue.main.async { reply(result) }
        }
    }

    private nonisolated static func object(in bytes: Data) throws -> String {
        guard bytes.count <= limit else { throw OCError("The workspace exceeds 4 MiB.") }
        guard let json = String(data: bytes, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else {
            throw OCError("The workspace must be a JSON object.")
        }
        return json
    }

    private nonisolated static func write(_ bytes: Data, to file: URL) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        try bytes.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try bytes.write(to: file, options: .atomic)
        #endif
    }
}
