import CryptoKit
import Foundation
import Synchronization

struct OCPluginBundle: Sendable {
    enum Package: String, CaseIterable, Sendable {
        case artifacts, coordinator, proactive, fallback, limits, onscreen, chrome, nanolize, bloodshot, openfilm, help

        init?(id: String) {
            guard id.hasPrefix("unbound.") else { return nil }
            self.init(rawValue: String(id.dropFirst("unbound.".count)))
        }

        var id: String { "unbound." + rawValue }
        var version: String { OCPlugin.catalog.first { $0.id == id }?.version ?? "" }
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

    static let artifacts = OCPlugin.catalog.first { $0.id == Package.artifacts.id }.flatMap(Self.init(plugin:))

    init?(plugin: OCPlugin) {
        guard let package = Package(id: plugin.id), !package.version.isEmpty, plugin.version == package.version,
              plugin.pin == package.version, plugin.target == package.catalogTarget, let digest = plugin.bundleSHA256,
              digest.utf8.count == 64, digest.utf8.allSatisfy("0123456789abcdef".utf8.contains),
              package != .artifacts || digest == OCPlugin.catalog.first(where: { $0.id == plugin.id })?.bundleSHA256
        else { return nil }
        self.package = package
        self.digest = digest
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
    static let digest = OCPluginBundle.artifacts?.digest ?? ""
    static let relativePath = OCPluginBundle.artifacts?.relativePath ?? ""
    static let bundledArchive = OCPluginBundle.artifacts?.archive

    static func verifies(_ data: Data) -> Bool { OCPluginBundle.sha256(data) == digest }
    static func target(in directory: String) -> String? { OCPluginBundle.artifacts?.target(in: directory) }
    static func namesArchive(_ target: String) -> Bool {
        OCPluginBundle.Package.artifacts.namesArchive(target)
    }

    private var staging: Set<String> = []

    func stage(api: OCAPI, directory: String) async throws {
        guard let bundle = OCPluginBundle.artifacts else { throw OCError("Unbound couldn’t verify the bundled plugin.") }
        try await stage(api: api, directory: directory, bundle: bundle)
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
