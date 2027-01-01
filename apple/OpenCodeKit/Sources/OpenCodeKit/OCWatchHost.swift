#if os(iOS)
import Foundation
import WatchConnectivity

/// Links the owner's Watch when it asks. After that the Watch reaches the server without the iPhone.
final class OCWatchHost: NSObject, WCSessionDelegate, Sendable {
    static let shared = OCWatchHost()

    /// The system starts the app in the background for a Watch that asks, so this runs at launch.
    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// The Watch can't join Tailscale, so the server has an address on the internet for it. OpenCode's own remote
    /// access reports one. A server that runs OpenTunnel itself keeps the address in `watch-address`, beside OpenCode's settings.
    static func address(using api: OCAPI, info: OCValue) async throws -> URL {
        if let address = info["urls"].array.lazy.compactMap({ OCWatchLink.address($0.string) }).first { return address }
        let folder = try await OCGlobalConfig(api: api).globalDirectory()
        let file = try await OCFile.read(api: api, directory: folder, name: "watch-address")
        guard let address = OCWatchLink.address(file.original.map { String(decoding: $0, as: UTF8.self) }) else {
            throw OCError("This server isn’t set up for a Watch yet.")
        }
        return address
    }

    static func link(using api: OCAPI) async throws -> OCWatchLink {
        let info = try await api.get("/api/info")
        let address = try await Self.address(using: api, info: info)
        // The Watch gets a sign-in of its own, made here on the private network.
        let invitation = try await OCPairing(link: OCPairing.invitation(api).link)
        let token = try await OCAPI.redeem(invitation.code, at: api.baseURL)
        return OCWatchLink(address: address, token: token, name: info["hostname"].string ?? "OpenCode")
    }

    private static func answer() async -> OCWatchReply {
        do {
            guard let server = OCKeychain.selectedServer else {
                throw OCError("Unlock your iPhone and open Unbound there, then try again.")
            }
            guard let token = try OCKeychain.load(server) else { throw OCError("Connect Unbound on your iPhone first.") }
            return OCWatchReply(link: try await link(using: OCAPI(baseURL: server, token: token)))
        } catch is OCKeychain.Locked {
            return OCWatchReply(problem: "Unlock your iPhone, then try again.")
        } catch let error as OCError {
            return OCWatchReply(problem: error.localizedDescription)
        } catch {
            return OCWatchReply(problem: "Your iPhone can’t reach your server right now.")
        }
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        nonisolated(unsafe) let reply = replyHandler
        Task { reply((try? JSONEncoder().encode(await Self.answer())) ?? Data()) }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    /// The owner changed to another Watch.
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
#endif
