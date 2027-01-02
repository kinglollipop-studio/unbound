import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private let releaseManifestURL = "https://github.com/kinglollipop-studio/unbound/releases/download/server-stable/server-release.json"
private let releaseSignatureURL = "https://github.com/kinglollipop-studio/unbound/releases/download/server-stable/server-release.sig"
private let fixtureOrigin = "https://opencode.example.test"

@Suite(.serialized)
struct OCServerUpdateClientTests {
    @Test func releaseVerifiesExactSignedManifestAndMapsFields() async throws {
        let signing = Curve25519.Signing.PrivateKey()
        let manifest = try manifestData()
        let signature = try signing.signature(for: manifest)
        let client = makeClient(key: signing.publicKey.rawRepresentation,
                                replies: releaseReplies(manifest: manifest, signature: signature))

        let release = try await client.release(minimumKeyGeneration: 1)

        #expect(release == OCServerUpdateRelease(sequence: 8, appVersion: "0.2.0", securityUpdate: true,
                                                 notes: ["Fixes a startup error."], opencode: "2.7.0",
                                                 addons: ["unbound.help": "0.2.0"], keyGeneration: 1))
        let seen = UpdateWire.seen
        #expect(seen.map(\.url) == [releaseManifestURL, releaseSignatureURL])
        #expect(seen.allSatisfy { $0.method == "GET" && $0.authorization == nil && $0.cookie == nil })
    }

    @Test func rotatedKeyMustSignBothTheTransitionAndTheExactManifest() async throws {
        let old = Curve25519.Signing.PrivateKey()
        let current = Curve25519.Signing.PrivateKey()
        let link = try rotationLink(from: old, generation: 2, next: current.publicKey.rawRepresentation)
        let manifest = try manifestData(chain: [link])
        let signature = try current.signature(for: manifest)
        let client = makeClient(key: old.publicKey.rawRepresentation,
                                replies: releaseReplies(manifest: manifest, signature: signature))

        let release = try await client.release(minimumKeyGeneration: 2)
        #expect(release.keyGeneration == 2)
        #expect(release.sequence == 8)

        await #expect(throws: OCError.self) {
            _ = try await client.release(minimumKeyGeneration: 3)
        }
    }

    @Test func multiStepRotationVerifiesEveryLinkInOrder() async throws {
        let old = Curve25519.Signing.PrivateKey()
        let middle = Curve25519.Signing.PrivateKey()
        let leaf = Curve25519.Signing.PrivateKey()
        let first = try rotationLink(from: old, generation: 2, next: middle.publicKey.rawRepresentation)
        let second = try rotationLink(from: middle, generation: 3, next: leaf.publicKey.rawRepresentation)
        let manifest = try manifestData(chain: [first, second])
        let signature = try leaf.signature(for: manifest)
        let client = makeClient(key: old.publicKey.rawRepresentation,
                                replies: releaseReplies(manifest: manifest, signature: signature))

        let release = try await client.release(minimumKeyGeneration: 3)
        #expect(release.keyGeneration == 3)

        let wrongOrder = try manifestData(chain: [second, first])
        let reordered = makeClient(key: old.publicKey.rawRepresentation,
                                   replies: releaseReplies(manifest: wrongOrder, signature: try leaf.signature(for: wrongOrder)))
        await #expect(throws: OCError.self) {
            _ = try await reordered.release(minimumKeyGeneration: 1)
        }
    }

    @Test func alteredManifestOrSignatureIsRejected() async throws {
        let signing = Curve25519.Signing.PrivateKey()
        let manifest = try manifestData()
        let signature = try signing.signature(for: manifest)
        var altered = manifest
        let range = try #require(altered.range(of: Data("\"sequence\":8".utf8)))
        altered.replaceSubrange(range, with: Data("\"sequence\":9".utf8))
        let tamperedClient = makeClient(key: signing.publicKey.rawRepresentation,
                                        replies: releaseReplies(manifest: altered, signature: signature))
        await #expect(throws: OCError.self) {
            _ = try await tamperedClient.release(minimumKeyGeneration: 1)
        }

        var badSignature = signature
        badSignature[0] ^= 0x01
        let badSignatureClient = makeClient(key: signing.publicKey.rawRepresentation,
                                            replies: releaseReplies(manifest: manifest, signature: badSignature))
        await #expect(throws: OCError.self) {
            _ = try await badSignatureClient.release(minimumKeyGeneration: 1)
        }

        let shortSignatureClient = makeClient(key: signing.publicKey.rawRepresentation,
                                              replies: releaseReplies(manifest: manifest, signature: Data(signature.dropLast())))
        await #expect(throws: OCError.self) {
            _ = try await shortSignatureClient.release(minimumKeyGeneration: 1)
        }

        let otherKey = Curve25519.Signing.PrivateKey()
        let wrongKeyClient = makeClient(key: otherKey.publicKey.rawRepresentation,
                                        replies: releaseReplies(manifest: manifest, signature: signature))
        await #expect(throws: OCError.self) {
            _ = try await wrongKeyClient.release(minimumKeyGeneration: 1)
        }
    }

    @Test func olderSigningGenerationIsRejected() async throws {
        let old = Curve25519.Signing.PrivateKey()
        let current = Curve25519.Signing.PrivateKey()
        let manifest = try manifestData()
        let client = makeClient(key: old.publicKey.rawRepresentation,
                                replies: releaseReplies(manifest: manifest, signature: try old.signature(for: manifest)))
        await #expect(throws: OCError.self) {
            _ = try await client.release(minimumKeyGeneration: 2)
        }

        let rotated = try manifestData(chain: [try rotationLink(from: old, generation: 2,
                                                                 next: current.publicKey.rawRepresentation)])
        let rotatedClient = makeClient(key: old.publicKey.rawRepresentation,
                                       replies: releaseReplies(manifest: rotated,
                                                               signature: try current.signature(for: rotated)))
        await #expect(throws: OCError.self) {
            _ = try await rotatedClient.release(minimumKeyGeneration: 3)
        }
    }

    @Test func signedManifestCannotAuthorizeAnotherKey() async throws {
        let signing = Curve25519.Signing.PrivateKey()
        let chain = [[
            "key": Data(repeating: 0x78, count: 32).base64EncodedString(),
            "signature": Data(repeating: 0x79, count: 64).base64EncodedString(),
        ]]
        let manifest = try manifestData(chain: chain)
        let client = makeClient(key: signing.publicKey.rawRepresentation,
                                replies: releaseReplies(manifest: manifest, signature: try signing.signature(for: manifest)))
        await #expect(throws: OCError.self) {
            _ = try await client.release(minimumKeyGeneration: 1)
        }

        let repeatedLink = try rotationLink(from: signing, generation: 2,
                                            next: signing.publicKey.rawRepresentation)
        let longChain = Array(repeating: repeatedLink, count: 9)
        let tooLong = try manifestData(chain: longChain)
        let tooLongClient = makeClient(key: signing.publicKey.rawRepresentation,
                                       replies: releaseReplies(manifest: tooLong, signature: try signing.signature(for: tooLong)))
        await #expect(throws: OCError.self) {
            _ = try await tooLongClient.release(minimumKeyGeneration: 1)
        }
    }

    @Test func manifestAndSignatureAreBounded() async throws {
        let signing = Curve25519.Signing.PrivateKey()
        let manifest = try manifestData()
        var atLimit = manifest
        atLimit.append(Data(repeating: 0x20, count: 64 * 1024 - manifest.count))
        let atLimitClient = makeClient(key: signing.publicKey.rawRepresentation,
                                       replies: releaseReplies(manifest: atLimit, signature: try signing.signature(for: atLimit)))
        #expect(try await atLimitClient.release(minimumKeyGeneration: 1).sequence == 8)

        var overLimit = atLimit
        overLimit.append(0x20)
        let overLimitClient = makeClient(key: signing.publicKey.rawRepresentation,
                                         replies: releaseReplies(manifest: overLimit, signature: try signing.signature(for: overLimit)))
        await #expect(throws: OCError.self) {
            _ = try await overLimitClient.release(minimumKeyGeneration: 1)
        }

        let signedManifest = try signing.signature(for: manifest)
        let longSignature = signedManifest + Data([0])
        let longSignatureClient = makeClient(key: signing.publicKey.rawRepresentation,
                                             replies: releaseReplies(manifest: manifest, signature: longSignature))
        await #expect(throws: OCError.self) {
            _ = try await longSignatureClient.release(minimumKeyGeneration: 1)
        }
    }

    @Test func redirectsStayOnHTTPSAndAreLimitedToFive() async throws {
        let signing = Curve25519.Signing.PrivateKey()
        let manifest = try manifestData()
        let signature = try signing.signature(for: manifest)
        let secureTarget = "https://updates.example.test/server-release.json"

        var replies = releaseReplies(manifest: manifest, signature: signature)
        replies[releaseManifestURL] = UpdateWire.Reply(status: 302, headers: ["Location": secureTarget])
        replies[secureTarget] = UpdateWire.Reply(body: manifest)
        let direct = makeClient(key: signing.publicKey.rawRepresentation, replies: replies)
        #expect(try await direct.release(minimumKeyGeneration: 1).sequence == 8)
        #expect(UpdateWire.seen.first?.url == releaseManifestURL)
        #expect(UpdateWire.seen.contains { $0.url == secureTarget })

        let relativeTarget = "https://github.com/kinglollipop-studio/unbound/releases/download/server-stable/moved.json"
        replies[releaseManifestURL] = UpdateWire.Reply(status: 302, headers: ["Location": "/kinglollipop-studio/unbound/releases/download/server-stable/moved.json"])
        replies[relativeTarget] = UpdateWire.Reply(body: manifest)
        let relative = makeClient(key: signing.publicKey.rawRepresentation, replies: replies)
        #expect(try await relative.release(minimumKeyGeneration: 1).sequence == 8)
        #expect(UpdateWire.seen.contains { $0.url == relativeTarget })

        replies[releaseManifestURL] = UpdateWire.Reply(status: 302, headers: ["Location": "http://updates.example.test/server-release.json"])
        replies["http://updates.example.test/server-release.json"] = UpdateWire.Reply(body: manifest)
        let insecure = makeClient(key: signing.publicKey.rawRepresentation, replies: replies)
        await #expect(throws: OCError.self) {
            _ = try await insecure.release(minimumKeyGeneration: 1)
        }
        #expect(!UpdateWire.seen.contains { $0.url.hasPrefix("http://") })

        var chain: [String: UpdateWire.Reply] = [:]
        for step in 0...5 {
            let from = step == 0 ? releaseManifestURL : "https://updates.example.test/hop-\(step)"
            let to = "https://updates.example.test/hop-\(step + 1)"
            chain[from] = UpdateWire.Reply(status: 302, headers: ["Location": to])
        }
        chain[releaseManifestURL] = UpdateWire.Reply(status: 302, headers: ["Location": "https://updates.example.test/hop-1"])
        chain[releaseSignatureURL] = UpdateWire.Reply(body: signature)
        chain["https://updates.example.test/hop-5"] = UpdateWire.Reply(body: manifest)
        let five = makeClient(key: signing.publicKey.rawRepresentation, replies: chain)
        #expect(try await five.release(minimumKeyGeneration: 1).sequence == 8)

        chain["https://updates.example.test/hop-5"] = UpdateWire.Reply(status: 302, headers: ["Location": "https://updates.example.test/hop-6"])
        chain["https://updates.example.test/hop-6"] = UpdateWire.Reply(body: manifest)
        let six = makeClient(key: signing.publicKey.rawRepresentation, replies: chain)
        await #expect(throws: OCError.self) {
            _ = try await six.release(minimumKeyGeneration: 1)
        }
    }

    @Test func pemParserAcceptsOnlyCanonicalEd25519SPKI() {
        let key = Curve25519.Signing.PrivateKey()
        let raw = key.publicKey.rawRepresentation
        let header: [UInt8] = [0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]
        let headerData = Data(header)
        let body = (headerData + raw).base64EncodedString()
        let pem = "-----BEGIN PUBLIC KEY-----\n\(body.prefix(24))\n\(body.dropFirst(24))\n-----END PUBLIC KEY-----\n"
        #expect(OCServerUpdateClient.rawKey(fromPEM: pem) == raw)

        let wrongHeader = Data([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x03, 0x21, 0x00])
        let wrongAlgorithm = (wrongHeader + raw).base64EncodedString()
        #expect(OCServerUpdateClient.rawKey(fromPEM: "-----BEGIN PUBLIC KEY-----\n\(wrongAlgorithm)\n-----END PUBLIC KEY-----\n") == nil)
        let short = (headerData + raw.dropLast()).base64EncodedString()
        #expect(OCServerUpdateClient.rawKey(fromPEM: "-----BEGIN PUBLIC KEY-----\n\(short)\n-----END PUBLIC KEY-----\n") == nil)
        let extra = (headerData + raw + Data([0])).base64EncodedString()
        #expect(OCServerUpdateClient.rawKey(fromPEM: "-----BEGIN PUBLIC KEY-----\n\(extra)\n-----END PUBLIC KEY-----\n") == nil)
        #expect(OCServerUpdateClient.rawKey(fromPEM: "-----BEGIN PUBLIC KEY-----\n\(body)\n") == nil)
        #expect(OCServerUpdateClient.rawKey(fromPEM: "-----BEGIN PUBLIC KEY-----\nnot base64!\n-----END PUBLIC KEY-----\n") == nil)
        if let production = OCServerUpdateClient.productionKey {
            #expect(production.count == 32)
        }
    }

    @Test func preflightCountsRunningNativeActivityInLoadedLocations() async throws {
        let api = try makeAPI()
        UpdateWire.reset([
            fixtureOrigin + "/api/debug/location": UpdateWire.Reply(body: try json([
                ["directory": "/example/a", "workspaceID": "wrk_a"],
                ["directory": "/example/b", "workspaceID": NSNull()],
            ])),
            fixtureOrigin + "/api/session/active": UpdateWire.Reply(body: try json([
                "data": ["ses_one": ["status": "running"], "ses_two": ["status": "running"]],
            ])),
            fixtureOrigin + "/api/experimental/job?status=running": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "job_one", "status": "running"],
                    ["id": "job_two", "status": "running"],
                    ["id": "job_done", "status": "completed"],
                ],
            ])),
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "pty_one", "status": "running"],
                    ["id": "pty_two", "status": "exited"],
                ],
            ])),
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fb": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "pty_one", "status": "running"],
                    ["id": "pty_three", "status": "running"],
                ],
            ])),
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "sh_one", "status": "running"],
                    ["id": "sh_two", "status": "exited"],
                ],
            ])),
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fb": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "sh_one", "status": "running"],
                    ["id": "sh_three", "status": "running"],
                ],
            ])),
        ])

        let counts = try await OCServerUpdateClient(key: Data(repeating: 0, count: 32), transport: nil).preflight(api: api)

        #expect(counts == ["sessions": 2, "jobs": 2, "terminals": 2, "commands": 2])
        let seen = UpdateWire.seen
        #expect(Set(seen.map(\.url)) == Set([
            fixtureOrigin + "/api/debug/location",
            fixtureOrigin + "/api/session/active",
            fixtureOrigin + "/api/experimental/job?status=running",
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fa",
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fb",
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fa",
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fb",
        ]))
        #expect(!seen.contains { $0.url.contains("/api/project") || $0.url.contains("/api/session?") })
        #expect(seen.allSatisfy { $0.method == "GET" && $0.authorization?.hasPrefix("Basic ") == true && $0.cookie == nil })
    }

    @Test func preflightCountsRunningCommandsWithoutSessionsOrJobs() async throws {
        let api = try makeAPI()
        UpdateWire.reset([
            fixtureOrigin + "/api/debug/location": UpdateWire.Reply(body: try json([
                ["directory": "/example/a", "workspaceID": NSNull()],
            ])),
            fixtureOrigin + "/api/session/active": UpdateWire.Reply(body: try json(["data": [String: Any]()])),
            fixtureOrigin + "/api/experimental/job?status=running": UpdateWire.Reply(body: try json(["data": []])),
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json(["data": []])),
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json([
                "data": [
                    ["id": "sh_clone", "status": "running"],
                    ["id": "sh_done", "status": "exited"],
                ],
            ])),
        ])

        let counts = try await OCServerUpdateClient(key: Data(repeating: 0, count: 32), transport: nil).preflight(api: api)

        #expect(counts == ["sessions": 0, "jobs": 0, "terminals": 0, "commands": 1])
    }

    @Test func preflightRejectsAnUnexpectedSnapshotShape() async throws {
        let api = try makeAPI()
        UpdateWire.reset([
            fixtureOrigin + "/api/debug/location": UpdateWire.Reply(body: try json([
                ["directory": "/example/a", "workspaceID": NSNull()],
            ])),
            fixtureOrigin + "/api/session/active": UpdateWire.Reply(body: try json(["data": []])),
            fixtureOrigin + "/api/experimental/job?status=running": UpdateWire.Reply(body: try json(["data": []])),
            fixtureOrigin + "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json(["data": []])),
            fixtureOrigin + "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fa": UpdateWire.Reply(body: try json(["data": []])),
        ])

        await #expect(throws: OCError.self) {
            _ = try await OCServerUpdateClient(key: Data(repeating: 0, count: 32), transport: nil).preflight(api: api)
        }
    }

    @Test func statusDecodesManagedStatusAndMinimalUnmanagedStatus() async throws {
        let api = try makeAPI()
        let statusPath = fixtureOrigin + "/api/rpc/unbound.server-update/getStatus"
        UpdateWire.reset([
            statusPath: UpdateWire.Reply(body: try json(["output": [
                "managed": true, "canUpdate": true, "phase": "idle", "sequence": 8, "opencode": "2.7.0",
                "addons": ["unbound.help": "0.2.0"], "message": "Ready.", "interrupted": ["ses_one"],
                "active": ["ses_one": 1], "keyGeneration": 2,
            ]])),
        ])
        let client = OCServerUpdateClient(key: nil, transport: nil)

        let status = try await client.status(api: api)

        #expect(status == OCServerUpdateStatus(managed: true, canUpdate: true, phase: "idle", sequence: 8,
                                               opencode: "2.7.0", addons: ["unbound.help": "0.2.0"],
                                               message: "Ready.", interrupted: ["ses_one"], active: ["ses_one": 1],
                                               keyGeneration: 2))
        let seen = UpdateWire.seen
        #expect(seen.count == 1)
        #expect(seen[0].method == "POST")
        #expect(sameJSON(seen[0].body, #"{"input":{}}"#))
        #expect(seen[0].authorization == "Basic " + Data("opencode:fixture-token".utf8).base64EncodedString())

        UpdateWire.reset([statusPath: UpdateWire.Reply(body: try json(["output": ["managed": false]]))])
        let minimal = try await client.status(api: api)
        #expect(minimal == OCServerUpdateStatus(managed: false, canUpdate: nil, phase: nil, sequence: nil,
                                                opencode: nil, addons: nil, message: nil, interrupted: nil,
                                                active: nil, keyGeneration: nil))
    }

    @Test func statusRejectsMalformedOutput() async throws {
        let api = try makeAPI()
        let statusPath = fixtureOrigin + "/api/rpc/unbound.server-update/getStatus"
        UpdateWire.reset([statusPath: UpdateWire.Reply(body: try json(["output": ["phase": "idle"]]))])
        let client = OCServerUpdateClient(key: nil, transport: nil)
        await #expect(throws: OCError.self) {
            _ = try await client.status(api: api)
        }

        UpdateWire.reset([statusPath: UpdateWire.Reply(body: try json(["managed": true]))])
        await #expect(throws: OCError.self) {
            _ = try await client.status(api: api)
        }
    }

    @Test func requestCancelAndHoldCallUseExactRPCPathsAndInputs() async throws {
        let api = try makeAPI()
        let prefix = fixtureOrigin + "/api/rpc/unbound.server-update/"
        UpdateWire.reset([
            prefix + "requestUpdate": UpdateWire.Reply(body: try json(["output": ["requested": true]])),
            prefix + "cancelUpdate": UpdateWire.Reply(body: try json(["output": ["requested": false]])),
            prefix + "holdCall": UpdateWire.Reply(body: try json(["output": ["requested": true]])),
        ])
        let client = OCServerUpdateClient(key: nil, transport: nil)

        #expect(try await client.request(api: api) == true)
        #expect(try await client.cancel(api: api) == false)
        let id = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        #expect(try await client.holdCall(api: api, id: id, active: true) == true)

        let seen = UpdateWire.seen
        #expect(seen.map(\.url) == [prefix + "requestUpdate", prefix + "cancelUpdate", prefix + "holdCall"])
        #expect(seen.allSatisfy { $0.method == "POST" && $0.authorization?.hasPrefix("Basic ") == true })
        #expect(sameJSON(seen[0].body, #"{"input":{}}"#))
        #expect(sameJSON(seen[1].body, #"{"input":{}}"#))
        #expect(sameJSON(seen[2].body, #"{"input":{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","active":true}}"#))
    }

    @Test func rpcRepliesWithoutRequestedAreRejected() async throws {
        let api = try makeAPI()
        let prefix = fixtureOrigin + "/api/rpc/unbound.server-update/"
        UpdateWire.reset([
            prefix + "requestUpdate": UpdateWire.Reply(body: try json(["output": ["ok": true]])),
            prefix + "holdCall": UpdateWire.Reply(body: try json(["output": ["requested": true]])),
        ])
        let client = OCServerUpdateClient(key: nil, transport: nil)
        await #expect(throws: OCError.self) {
            _ = try await client.request(api: api)
        }
        UpdateWire.reset([prefix + "holdCall": UpdateWire.Reply(body: try json(["output": ["ok": true]]))])
        await #expect(throws: OCError.self) {
            _ = try await client.holdCall(api: api, id: UUID(), active: false)
        }
    }
}

private func makeAPI() throws -> OCAPI {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateWire.self]
    let origin = try #require(URL(string: fixtureOrigin))
    return try OCAPI(baseURL: origin, token: "fixture-token", transport: URLSession(configuration: configuration))
}

private func makeClient(key: Data, replies: [String: UpdateWire.Reply]) -> OCServerUpdateClient {
    UpdateWire.reset(replies)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateWire.self]
    return OCServerUpdateClient(key: key, transport: URLSession(configuration: configuration))
}

private func releaseReplies(manifest: Data, signature: Data) -> [String: UpdateWire.Reply] {
    [releaseManifestURL: UpdateWire.Reply(body: manifest),
     releaseSignatureURL: UpdateWire.Reply(body: signature)]
}

private func rotationLink(from signer: Curve25519.Signing.PrivateKey, generation: Int, next: Data) throws -> [String: String] {
    let publicKey = next.base64EncodedString()
    let message = Data("Unbound server release key \(generation)\n\(publicKey)\n".utf8)
    return ["key": publicKey, "signature": try signer.signature(for: message).base64EncodedString()]
}

private func manifestData(sequence: Int = 8, appVersion: String = "0.2.0", securityUpdate: Bool = true,
                          notes: [String] = ["Fixes a startup error."], engine: String = "2.7.0",
                          addons: [(id: String, version: String)] = [("unbound.help", "0.2.0")],
                          schema: Int = 1, chain: [[String: String]]? = nil) throws -> Data {
    let digest = String(repeating: "a", count: 64)
    var object: [String: Any] = [
        "schema": schema,
        "sequence": sequence,
        "app_version": appVersion,
        "security_update": securityUpdate,
        "notes": notes,
        "engine": ["version": engine, "x86_64": digest, "aarch64": String(repeating: "b", count: 64)],
        "addons": addons.map { addon in
            ["id": addon.id, "version": addon.version,
             "name": "unbound-opencode-\(addon.id.replacingOccurrences(of: "unbound.", with: ""))-\(addon.version).tgz",
             "sha256": String(repeating: "c", count: 64)]
        },
        "instructions_sha256": String(repeating: "d", count: 64),
        "permissions_sha256": String(repeating: "e", count: 64),
    ]
    if let chain { object["key_chain"] = chain }
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func json(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
}

private func sameJSON(_ data: Data, _ expected: String) -> Bool {
    guard let lhsAny = try? JSONSerialization.jsonObject(with: data),
          let rhsAny = try? JSONSerialization.jsonObject(with: Data(expected.utf8)),
          let lhs = lhsAny as? NSDictionary, let rhs = rhsAny as? NSDictionary else { return false }
    return lhs == rhs
}

private final class UpdateWire: URLProtocol {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    struct Seen: Sendable {
        let method: String
        let url: String
        let body: Data
        let authorization: String?
        let cookie: String?
    }

    struct State: Sendable {
        var replies: [String: Reply] = [:]
        var seen: [Seen] = []
    }

    private static let state = Mutex(State())

    static var seen: [Seen] { state.withLock { $0.seen } }

    static func reset(_ replies: [String: Reply] = [:]) {
        state.withLock { $0 = State(replies: replies) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let seen = Seen(method: request.httpMethod ?? "", url: url.absoluteString, body: requestBody() ?? Data(),
                        authorization: request.value(forHTTPHeaderField: "Authorization"),
                        cookie: request.value(forHTTPHeaderField: "Cookie"))
        let reply = Self.state.withLock { state -> Reply? in
            state.seen.append(seen)
            return state.replies[url.absoluteString]
        }
        guard let reply,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read < 0 { return nil }
            if read == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(read))
        }
    }
}
