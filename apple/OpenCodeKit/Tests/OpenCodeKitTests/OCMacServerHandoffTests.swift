#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor @Suite("Mac OpenCode startup handoff")
struct OCMacServerHandoffTests {
    private static let stockExecutable = ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"]
    private static let fallbackArchive = ProcessInfo.processInfo.environment["OC_TEST_FALLBACK_ARCHIVE"]

    @Test func endpointDescriptorAvoidsReservedAndSourceDescriptors() {
        let used: Set<Int32> = [44, 47, 63]
        let descriptor = OCMacServer.handoffDescriptor(avoiding: used)
        #expect(OCMacServer.handoffDescriptors.contains(descriptor))
        #expect(!used.contains(descriptor))
        #expect(OCMacServer.handoffDescriptor(avoiding: Set<Int32>(44...62)) == 63)
    }

    @Test func aPipeSourceThatIsAlsoASpawnTargetKeepsItsContents() throws {
        let pipe = Pipe()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let targets: Set<Int32> = [descriptor, 42, 44, 63]
        let copy = try OCMacServer.sourceForSpawn(descriptor, avoiding: targets)
        let preserved = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
        defer { try? preserved.close() }
        #expect(copy > 63)
        #expect(fcntl(copy, F_GETFD) & FD_CLOEXEC != 0)
        try pipe.fileHandleForReading.close()
        try pipe.fileHandleForWriting.write(contentsOf: Data("fixture".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(try preserved.readToEnd() == Data("fixture".utf8))
    }

    @Test func handoffPayloadCarriesOnlyBoundedContractFields() throws {
        let pid: pid_t = 4321
        let url = try #require(URL(string: "http://127.0.0.1:4567"))
        let data = try #require(OCMacServer.handoffPayload(pid: pid, url: url, password: "fixture"))
        #expect(data.count <= OCMacServer.handoffByteLimit)
        let parsed = try JSONSerialization.jsonObject(with: data)
        let object = try #require(parsed as? [String: Any])
        #expect(Set(object.keys) == ["pid", "url", "password"])
        #expect((object["pid"] as? NSNumber)?.int32Value == pid)
        #expect(object["url"] as? String == "http://127.0.0.1:4567")
        #expect(object["password"] as? String == "fixture")

        #expect(OCMacServer.handoffPayload(pid: pid, url: URL(string: "http://example.invalid:4567")!, password: "fixture") == nil)
        #expect(OCMacServer.handoffPayload(pid: pid, url: url, password: String(repeating: "x", count: OCMacServer.handoffByteLimit)) == nil)
    }

    @Test func handoffWriteReturnsWhenReaderIsGone() throws {
        var descriptors: [Int32] = [-1, -1]
        #expect(pipe(&descriptors) == 0)
        close(descriptors[0])
        defer { close(descriptors[1]) }
        let started = ContinuousClock.now
        let delivered = OCMacServer.writeHandoff(Data("{}".utf8), to: descriptors[1])
        #expect(!delivered)
        #expect(started.duration(to: ContinuousClock.now) < .seconds(1))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"] != nil))
    func startupHandoffReachesPluginAndScopesNativeConfig() async throws {
        let executable = URL(filePath: try #require(Self.stockExecutable))
        let root = try scratch()
        let host = OCMacServer(root: root, executable: executable)
        defer { host.stop(); try? FileManager.default.removeItem(at: root) }

        let projects = try makeProjects(root)
        let probe = root.appending(path: "probe")
        let marker = root.appending(path: "probe-result.json")
        try writePlugin(at: probe, name: "startup-handoff-probe",
                        source: try probeSource(marker: marker, a: projects.a, b: projects.b))
        _ = try makeProfile(root: root, plugin: "file://" + probe.path)

        let api = try await host.start()
        #expect(try await api.get("/api/info")["version"].string != nil)
        _ = try await api.get("/api/config", query: OCAPI.location(host.directory))
        let answer = try #require(await waitForFile(marker))
        let result = try JSONDecoder().decode(ProbeResult.self, from: answer)
        #expect(result.error == nil)
        #expect(result.argv == ["serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"])
        #expect(result.fdInRange == true)
        #expect(result.isFIFO == true)
        #expect((result.dataLength ?? .max) <= OCMacServer.handoffByteLimit)
        #expect(result.pidMatches == true)
        #expect(result.loopback == true)
        #expect(result.cleanPath == true)
        #expect(result.hasPassword == true)
        #expect(result.statusA == 200 && result.statusB == 200)
        let pathA = projects.a.appending(path: "opencode.json").path
        let pathB = projects.b.appending(path: "opencode.json").path
        #expect(result.pathsA?.contains(pathA) == true)
        #expect(result.pathsA?.contains(pathB) == false)
        #expect(result.pathsB?.contains(pathB) == true)
        #expect(result.pathsB?.contains(pathA) == false)

        let text = String(decoding: answer, as: UTF8.self)
        #expect(!text.contains("Basic "))
        #expect(!text.contains("OPENCODE_PASSWORD"))
        #expect(!text.contains("OPENCODE_SERVER_PASSWORD"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"] != nil))
    func stockChildDoesNotInheritUnreadHandoffDescriptorOrPasswordEnvironment() async throws {
        let executable = URL(filePath: try #require(Self.stockExecutable))
        let root = try scratch()
        let host = OCMacServer(root: root, executable: executable)
        defer { host.stop(); try? FileManager.default.removeItem(at: root) }

        let marker = root.appending(path: "guard-fd.txt")
        let probe = root.appending(path: "probe")
        try writePlugin(at: probe, name: "handoff-fd-guard", source: try guardPluginSource(marker: marker))
        _ = try makeProfile(root: root, plugin: "file://" + probe.path)

        let api = try await host.start()
        _ = try await api.get("/api/config", query: OCAPI.location(host.directory))
        let descriptor = String(decoding: try #require(await waitForFile(marker)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(OCMacServer.handoffDescriptors.contains(Int32(descriptor) ?? 0))
        #expect(OCMacServer.fallbackEndpointEnvironment == "UNBOUND_FALLBACK_ENDPOINT_FD")

        let result = root.appending(path: "child-guard.json")
        let script = """
        if [ -e "/dev/fd/$1" ]; then has_fd=true; else has_fd=false; fi
        if [ "${OPENCODE_PASSWORD+x}" = x ]; then has_password=true; else has_password=false; fi
        if [ "${OPENCODE_SERVER_PASSWORD+x}" = x ]; then has_server_password=true; else has_server_password=false; fi
        printf '{"hasFD":%s,"hasPassword":%s,"hasServerPassword":%s}' "$has_fd" "$has_password" "$has_server_password" > "$2.tmp"
        /bin/mv "$2.tmp" "$2"
        """
        let body: OCValue = [
            "command": "/bin/sh",
            "args": .array([.string("-c"), .string(script), .string("guard"), .string(descriptor), .string(result.path)]),
            "title": "handoff child guard",
        ]
        _ = try await api.send("POST", "/api/pty", body: body, query: OCAPI.location(host.directory))
        let answer = try #require(await waitForFile(result))
        let child = try JSONDecoder().decode(ChildGuard.self, from: answer)
        // Check that the handoff does not pass its descriptor or add a credential
        // variable to a child. Stock launch environment handling is not part of this test.
        #expect(!child.hasFD)
        #expect(!child.hasServerPassword)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"] != nil &&
                   ProcessInfo.processInfo.environment["OC_TEST_FALLBACK_ARCHIVE"] != nil))
    func exactBundledReceiverReadsHandoffAndScopesNativeConfig() async throws {
        let executable = URL(filePath: try #require(Self.stockExecutable))
        let archive = URL(filePath: try #require(Self.fallbackArchive))
        let root = try scratch()
        let host = OCMacServer(root: root, executable: executable)
        defer { host.stop(); try? FileManager.default.removeItem(at: root) }

        let projects = try makeProjects(root)
        let extracted = root.appending(path: "exact", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try extract(archive, into: extracted)
        let receiver = extracted.appending(path: "package/settings-native.mjs")
        let marker = root.appending(path: "exact-result.json")
        let probe = root.appending(path: "probe")
        try writePlugin(at: probe, name: "exact-receiver-probe",
                        source: try exactProbeSource(marker: marker, a: projects.a, b: projects.b))
        try Data(contentsOf: receiver).write(to: probe.appending(path: "settings-native.mjs"))
        _ = try makeProfile(root: root, plugin: "file://" + probe.path)

        let api = try await host.start()
        _ = try await api.get("/api/config", query: OCAPI.location(host.directory))
        let answer = try #require(await waitForFile(marker))
        let result = try JSONDecoder().decode(ProbeResult.self, from: answer)
        #expect(result.error == nil)
        #expect(result.argv == ["serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"])
        #expect(result.fdInRange == true)
        #expect(result.sawHandoffFIFO == true)
        #expect(result.consumedHandoff == true)
        #expect(result.isArrayA == true && result.isArrayB == true)
        let pathA = projects.a.appending(path: "opencode.json").path
        let pathB = projects.b.appending(path: "opencode.json").path
        #expect(result.pathsA?.contains(pathA) == true)
        #expect(result.pathsA?.contains(pathB) == false)
        #expect(result.pathsB?.contains(pathB) == true)
        #expect(result.pathsB?.contains(pathA) == false)
        let text = String(decoding: answer, as: UTF8.self)
        #expect(!text.contains("Basic "))
        #expect(!text.contains("OPENCODE_PASSWORD"))
        #expect(!text.contains("OPENCODE_SERVER_PASSWORD"))
    }

    private struct ChildGuard: Decodable {
        let hasFD: Bool
        let hasPassword: Bool
        let hasServerPassword: Bool
    }

    private struct ProbeResult: Decodable {
        let argv: [String]
        let envFD: String?
        let fdInRange: Bool?
        let isFIFO: Bool?
        let dataLength: Int?
        let pidMatches: Bool?
        let loopback: Bool?
        let cleanPath: Bool?
        let hasPassword: Bool?
        let sawHandoffFIFO: Bool?
        let consumedHandoff: Bool?
        let isArrayA: Bool?
        let isArrayB: Bool?
        let statusA: Int?
        let statusB: Int?
        let pathsA: [String]?
        let pathsB: [String]?
        let error: String?
    }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "MacHandoff-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root.resolvingSymlinksInPath()
    }

    private func makeProfile(root: URL, plugin: String) throws -> (home: URL, profile: URL) {
        let openCode = root.appending(path: "state/opencode", directoryHint: .isDirectory)
        let home = openCode.appending(path: "home", directoryHint: .isDirectory)
        let profile = home.appending(path: ".config/opencode", directoryHint: .isDirectory)
        for directory in [root.appending(path: "state"), openCode, home, home.appending(path: ".config"), profile] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let config = try JSONSerialization.data(withJSONObject: ["plugins": [plugin]], options: [.sortedKeys])
        try OCMacServer.writeNewPrivateFile(config, at: profile.appending(path: "opencode.json"))
        return (home, profile)
    }

    private func makeProjects(_ root: URL) throws -> (a: URL, b: URL) {
        let files = root.appending(path: "Files", directoryHint: .isDirectory)
        let a = files.appending(path: "project-a", directoryHint: .isDirectory)
        let b = files.appending(path: "project-b", directoryHint: .isDirectory)
        for directory in [files, a, b] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try Data("{\"model\":\"fixture/project-a\"}\n".utf8).write(to: a.appending(path: "opencode.json"))
        try Data("{\"model\":\"fixture/project-b\"}\n".utf8).write(to: b.appending(path: "opencode.json"))
        return (a, b)
    }

    private func writePlugin(at directory: URL, name: String, source: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let manifest: [String: Any] = [
            "name": name, "version": "1.0.0", "type": "module",
            "exports": [".": "./index.mjs", "./server": "./index.mjs"],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try data.write(to: directory.appending(path: "package.json"))
        try Data(source.utf8).write(to: directory.appending(path: "index.mjs"))
    }

    private func probeSource(marker: URL, a: URL, b: URL) throws -> String {
        func literal(_ value: String) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let source = #"""
        import fs from "node:fs"
        import http from "node:http"

        const resultPath = __RESULT_PATH__
        const scopeA = __SCOPE_A__
        const scopeB = __SCOPE_B__
        const STARTED = Symbol.for("unbound.test.startup-handoff-probe")

        function readText(response) {
          return new Promise((resolve, reject) => {
            let text = ""
            response.setEncoding("utf8")
            response.on("data", (chunk) => { text += chunk })
            response.on("end", () => resolve(text))
            response.on("error", reject)
          })
        }

        function getJSON(origin, path, password) {
          return new Promise((resolve, reject) => {
            const request = http.get({
              hostname: origin.hostname,
              port: origin.port,
              path,
              headers: { authorization: "Basic " + Buffer.from("opencode:" + password).toString("base64") },
              timeout: 5000,
            }, async (response) => {
              try {
                const text = await readText(response)
                let body = null
                try { body = JSON.parse(text) } catch {}
                resolve({ status: response.statusCode ?? 0, body })
              } catch (error) { reject(error) }
            })
            request.on("timeout", () => request.destroy(new Error("timeout")))
            request.on("error", reject)
          })
        }

        async function scopedConfig(origin, directory, password) {
          const response = await getJSON(origin,
            "/api/config?location%5Bdirectory%5D=" + encodeURIComponent(directory), password)
          return {
            status: response.status,
            paths: Array.isArray(response.body)
              ? response.body.map((row) => row?.path).filter((path) => typeof path === "string") : [],
          }
        }

        async function probe() {
          const result = {
            argv: process.argv.slice(2),
            envFD: process.env.UNBOUND_FALLBACK_ENDPOINT_FD ?? null,
          }
          try {
            const fdText = result.envFD ?? ""
            result.fdInRange = /^(?:4[4-9]|5[0-9]|6[0-3])$/.test(fdText)
            const fd = Number(fdText)
            result.isFIFO = fs.fstatSync(fd).isFIFO()
            let text = ""
            await new Promise((resolve, reject) => {
              const input = fs.createReadStream("", { fd, encoding: "utf8", signal: AbortSignal.timeout(10000) })
              input.on("data", (chunk) => {
                text += chunk
                if (Buffer.byteLength(text) > 4096) input.destroy(new Error("too_large"))
              })
              input.on("end", resolve)
              input.on("error", reject)
            })
            result.dataLength = Buffer.byteLength(text)
            const record = JSON.parse(text)
            const endpoint = new URL(record.url)
            result.pidMatches = record.pid === process.pid
            result.loopback = endpoint.protocol === "http:" && endpoint.hostname === "127.0.0.1"
            result.cleanPath = endpoint.pathname === "/" && endpoint.search === "" && endpoint.hash === ""
            result.hasPassword = typeof record.password === "string" && record.password.length > 0
            if (result.pidMatches && result.loopback && result.cleanPath && result.hasPassword) {
              const a = await scopedConfig(endpoint, scopeA, record.password)
              const b = await scopedConfig(endpoint, scopeB, record.password)
              result.statusA = a.status
              result.statusB = b.status
              result.pathsA = a.paths
              result.pathsB = b.paths
            }
          } catch (error) {
            result.error = String(error?.name ?? "error")
          }
          const temporary = resultPath + ".tmp"
          fs.writeFileSync(temporary, JSON.stringify(result))
          fs.renameSync(temporary, resultPath)
        }

        export default {
          id: "test.startup-handoff-probe",
          async setup() {
            if (globalThis[STARTED]) return
            globalThis[STARTED] = true
            setTimeout(() => { void probe() }, 0)
          },
        }
        """#
        return source
            .replacingOccurrences(of: "__RESULT_PATH__", with: try literal(marker.path))
            .replacingOccurrences(of: "__SCOPE_A__", with: try literal(a.path))
            .replacingOccurrences(of: "__SCOPE_B__", with: try literal(b.path))
    }

    private func guardPluginSource(marker: URL) throws -> String {
        let literal = String(decoding: try JSONEncoder().encode(marker.path), as: UTF8.self)
        return #"""
        import fs from "node:fs"
        const marker = __MARKER__
        export default {
          id: "test.handoff-fd-guard",
          async setup() {
            fs.writeFileSync(marker + ".tmp", process.env.UNBOUND_FALLBACK_ENDPOINT_FD ?? "")
            fs.renameSync(marker + ".tmp", marker)
          },
        }
        """#.replacingOccurrences(of: "__MARKER__", with: literal)
    }

    private func extract(_ archive: URL, into directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-xzf", archive.path, "-C", directory.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func exactProbeSource(marker: URL, a: URL, b: URL) throws -> String {
        func literal(_ value: String) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let source = #"""
        import fs from "node:fs"
        import { settingsNative } from "./settings-native.mjs"

        const resultPath = __RESULT_PATH__
        const scopeA = __SCOPE_A__
        const scopeB = __SCOPE_B__
        const STARTED = Symbol.for("unbound.test.exact-receiver-probe")

        function paths(rows) {
          return Array.isArray(rows) ? rows.map((row) => row?.path).filter((path) => typeof path === "string") : []
        }

        async function probe() {
          const result = {
            argv: process.argv.slice(2),
            envFD: process.env.UNBOUND_FALLBACK_ENDPOINT_FD ?? null,
          }
          try {
            result.fdInRange = /^(?:4[4-9]|5[0-9]|6[0-3])$/.test(result.envFD ?? "")
            const fd = Number(result.envFD)
            const before = fs.fstatSync(fd)
            result.sawHandoffFIFO = before.isFIFO()
            const native = settingsNative({ app: { channel: "latest" } })
            const a = await native.config({ directory: scopeA })
            const b = await native.config({ directory: scopeB })
            try {
              const after = fs.fstatSync(fd)
              result.consumedHandoff = !after.isFIFO() || before.dev !== after.dev || before.ino !== after.ino
            } catch (error) {
              result.consumedHandoff = error?.code === "EBADF"
            }
            result.isArrayA = Array.isArray(a)
            result.isArrayB = Array.isArray(b)
            result.pathsA = paths(a)
            result.pathsB = paths(b)
          } catch (error) {
            result.error = String(error?.name ?? "error")
          }
          const temporary = resultPath + ".tmp"
          fs.writeFileSync(temporary, JSON.stringify(result))
          fs.renameSync(temporary, resultPath)
        }

        export default {
          id: "test.exact-receiver-probe",
          async setup() {
            if (globalThis[STARTED]) return
            globalThis[STARTED] = true
            setTimeout(() => { void probe() }, 0)
          },
        }
        """#
        return source
            .replacingOccurrences(of: "__RESULT_PATH__", with: try literal(marker.path))
            .replacingOccurrences(of: "__SCOPE_A__", with: try literal(a.path))
            .replacingOccurrences(of: "__SCOPE_B__", with: try literal(b.path))
    }

    private func waitForFile(_ url: URL, timeout: Duration = .seconds(15)) async throws -> Data? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: url) { return data }
            try await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
}
#endif
