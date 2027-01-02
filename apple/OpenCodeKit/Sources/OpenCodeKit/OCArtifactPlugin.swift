import CryptoKit
import Foundation
import Synchronization

struct OCPluginBundle: Sendable {
    enum Package: String, CaseIterable, Sendable {
        case artifacts, coordinator, proactive, fallback, limits, onscreen, chrome, nanolize, bloodshot, openfilm, bloodmotion, help

        init?(id: String) {
            guard id.hasPrefix("unbound.") else { return nil }
            self.init(rawValue: String(id.dropFirst("unbound.".count)))
        }

        var id: String { "unbound." + rawValue }
        var version: String {
            switch self {
            case .artifacts: "0.3.11"
            case .limits: "0.2.6"
            case .onscreen: "0.2.31"
            case .proactive: "0.7.13"
            case .fallback: "0.2.18"
            case .coordinator: "0.1.3"
            case .chrome, .nanolize, .bloodshot, .openfilm, .bloodmotion: "0.1.0"
            case .help: "0.1.16"
            }
        }
        var catalogTarget: String { "@unbound/opencode-" + rawValue + "@" + version }
        private var archivePrefix: String { "unbound-opencode-" + rawValue + "-" }
        var archiveName: String { archivePrefix + version }

        func namesArchive(_ target: String) -> Bool {
            let name = OCPath.name(of: target)
            return name.hasPrefix(archivePrefix) && name.hasSuffix(".tgz")
        }
    }

    let package: Package
    let digest: String

    static let artifacts = Self(.artifacts, digest: "f5b88b0f07b4f17f82c651a35c51185934ccf45aaf9960541c31097d670f97ce")

    private init(_ package: Package, digest: String) {
        self.package = package
        self.digest = digest
    }

    init?(plugin: OCPlugin) {
        guard let package = Package(id: plugin.id), plugin.version == package.version,
              plugin.pin == package.version, plugin.target == package.catalogTarget, let digest = plugin.bundleSHA256,
              digest.utf8.count == 64, digest.utf8.allSatisfy("0123456789abcdef".utf8.contains),
              package != .artifacts || digest == Self.artifacts.digest else { return nil }
        self.init(package, digest: digest)
    }

    var relativePath: String {
        "private-packages/" + package.version + "-" + digest + "/" + package.archiveName + ".tgz"
    }

    private static let resources = Mutex<[Package: (data: Data, digest: String)]?>(nil)

    /// Reads and checks every bundled archive away from the main thread before the list asks about them.
    static func prepare() async {
        guard !resources.withLock({ $0 != nil }) else { return }
        await Task.detached(priority: .utility) { _ = loadResources() }.value
    }

    private static func loadResources() -> [Package: (data: Data, digest: String)] {
        if let loaded = resources.withLock({ $0 }) { return loaded }
        var loaded: [Package: (data: Data, digest: String)] = [:]
        for package in Package.allCases {
            guard let url = Bundle.module.url(forResource: package.archiveName, withExtension: "tgz"),
                  let data = try? Data(contentsOf: url) else { continue }
            loaded[package] = (data, sha256(data))
        }
        resources.withLock { if $0 == nil { $0 = loaded } }
        return resources.withLock { $0 } ?? loaded
    }

    var archive: Data? {
        guard let resource = Self.loadResources()[package], resource.digest == digest else { return nil }
        return resource.data
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func target(in directory: String) -> String? {
        let relative = String(directory.dropFirst())
        guard directory.hasPrefix("/"), OCPath.relative(relative) == relative,
              !directory.contains(where: { "#?%".contains($0) }) else { return nil }
        return "file:" + directory + "/" + relativePath
    }
}

actor OCArtifactPlugin {
    static let shared = OCArtifactPlugin()
    static let id = OCPluginBundle.Package.artifacts.id
    static let version = OCPluginBundle.Package.artifacts.version
    static let digest = OCPluginBundle.artifacts.digest
    static let relativePath = OCPluginBundle.artifacts.relativePath
    static let bundledArchive = OCPluginBundle.artifacts.archive

    static func verifies(_ data: Data) -> Bool { OCPluginBundle.sha256(data) == digest }
    static func target(in directory: String) -> String? { OCPluginBundle.artifacts.target(in: directory) }
    static func namesArchive(_ target: String) -> Bool {
        OCPluginBundle.Package.artifacts.namesArchive(target)
    }

    private var staging: Set<String> = []

    func stage(api: OCAPI, directory: String) async throws {
        try await stage(api: api, directory: directory, bundle: .artifacts)
    }

    func stage(api: OCAPI, directory: String, bundle: OCPluginBundle) async throws {
        guard let archive = bundle.archive, let target = bundle.target(in: directory),
              let route = OCPath.readRoute(for: bundle.relativePath) else {
            throw OCError("Unbound couldn’t verify the bundled plugin or its destination.")
        }
        let key = api.baseURL.absoluteString + "\n" + target
        guard staging.insert(key).inserted else { throw OCError("A plugin upload is already in progress.") }
        defer { staging.remove(key) }

        let scope = OCAPI.location(directory)
        do {
            let existing = try await api.data(route, query: scope)
            guard existing == archive else {
                throw OCError("A different file is already at this plugin’s upload location.", status: 409)
            }
            return
        } catch let error as OCError where error.status == 404 {}

        let path = String(target.dropFirst("file:".count))
        try Task.checkCancellation()
        let receipt = try await api.upload(archive, to: "/api/experimental/fs/write",
                                           query: scope.merging(["path": path]) { _, path in path })
        guard receipt["location"]["directory"].string == directory, receipt["data"]["path"].string == path,
              try await api.data(route, query: scope) == archive else {
            throw OCError("OpenCode couldn’t confirm the uploaded plugin.")
        }
    }
}
