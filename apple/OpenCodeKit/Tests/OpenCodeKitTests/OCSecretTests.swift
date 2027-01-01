import CryptoKit
import Foundation
#if os(macOS)
import AppKit
#endif
import Testing
@testable import OpenCodeKit

private func secretRequest(_ changes: [String: OCValue] = [:]) -> OCSecretRequest? {
    let native: [String: OCValue] = ["id": "r", "sessionID": "worker", "rootID": "chat", "kind": "new_password",
                                     "service": "Paperclip", "reason": "To finish", "site": "http://paperclip.local:3100"]
    return OCSecretRequest(.object(native.merging(changes) { $1 }))
}

@Test func aWorkersRequestShowsInItsConversation() throws {
    let request = try #require(secretRequest())
    #expect(request.kind == .newPassword && request.host == "paperclip.local")
    #expect(request.belongs(to: "chat") && request.belongs(to: "worker") && !request.belongs(to: "other"))
}

@Test func anUnknownKindOfRequestIsLeftOut() {
    #expect(secretRequest(["kind": "fingerprint"]) == nil)
}

@Test func aMacPasswordNeedsAKeyAndFollowsItsWindow() throws {
    #expect(secretRequest(["kind": "mac_password"]) == nil)
    let open = try #require(secretRequest(["kind": "mac_password", "key": "k"]))
    let closed = try #require(secretRequest(["kind": "mac_password", "key": "k", "closed": true]))
    let stopped = try #require(secretRequest(["kind": "mac_password", "key": "k", "closed": true, "stopped": true]))
    #expect(!open.closed && closed.closed && !closed.stopped && stopped.stopped)
}

@Test func onlyTheWindowOnTheCardCanOpenAMacPassword() throws {
    let key = Curve25519.KeyAgreement.PrivateKey()
    let name = key.publicKey.rawRepresentation.base64EncodedString()
    let value = "made-up Pässword 🔑 1!"
    let sealed = try OCMacPasswordSeal.seal(value, key: name, app: "Safari", text: "Sign in")
    #expect(try OCMacPasswordSeal.open(sealed, key: key, app: "Safari", text: "Sign in") == value)
    #expect(throws: (any Error).self) { try OCMacPasswordSeal.open(sealed, key: key, app: "Safari", text: "Something else") }
    #expect(throws: (any Error).self) { try OCMacPasswordSeal.open(sealed, key: .init(), app: "Safari", text: "Sign in") }
    // Its length must not give the password's away, and one too long isn't cut short.
    #expect(try OCMacPasswordSeal.seal("a", key: name, app: "Safari", text: "Sign in").count == sealed.count)
    #expect(throws: (any Error).self) { try OCMacPasswordSeal.seal(String(repeating: "a", count: 1025), key: name, app: "Safari", text: "Sign in") }
}

@Test func madePasswordsAreStrongAndDifferent() {
    let made = (0..<50).map { _ in OCPasswordMaker.make() }
    #expect(Set(made).count == made.count)
    for password in made {
        #expect(password.count == 20)
        #expect(password.contains(where: \.isUppercase) && password.contains(where: \.isLowercase))
        #expect(password.contains(where: \.isNumber) && password.contains { "-_!.@".contains($0) })
    }
}

#if os(macOS)
@MainActor @Test func copiedPasswordWritesConcealedSinglePasteboardItem() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    #expect(OCSecretCard.writeLocalPassword("Tr0ub4dor&3-secret!", to: board))
    #expect(board.string(forType: .string) == "Tr0ub4dor&3-secret!")
    #expect(board.pasteboardItems?.count == 1)
    #expect(board.pasteboardItems?.first?.string(forType: .init("org.nspasteboard.ConcealedType")) == "")
}
#endif
