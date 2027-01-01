import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

struct OCArtifactConversationTests {
    private let server = URL(string: "https://paired.example:8443")!
    private let view = "/api/experimental/artifacts/art_page/view/"

    private func message(_ id: String, _ type: String, _ content: [OCValue] = []) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": .string(type), "content": .array(content)])
    }

    /// The shapes OpenCode 2.6.7 records, with and without Code Mode and the Artifacts plugin.
    private func call(_ name: String, input: OCValue = [:], text: String = "", receipt: OCValue = .null,
                      status: String = "completed") -> OCValue {
        ["type": "tool", "id": "call_1", "name": .string(name),
         "state": ["status": .string(status), "input": input, "content": [["type": "text", "text": .string(text)]],
                   "metadata": ["unboundArtifact": receipt]]]
    }

    @Test func aPublicationStaysAtItsReceiptThroughLaterRepliesReconnectAndEarlierPages() throws {
        func prose(_ id: String, _ text: String, type: String = "assistant") throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": .string(type), "text": .string(text), "finish": "stop",
                                "content": [["type": "text", "text": .string(text)]]])
        }
        func update(_ id: String, _ title: String) -> OCValue {
            ["type": "tool", "id": "execute_call", "name": "execute",
             "state": ["status": "completed", "metadata": ["toolCalls": [
                ["tool": "opencode.artifact_update", "status": "completed",
                 "metadata": ["unboundArtifact": ["id": .string(id), "title": .string(title)]]]
             ]]]]
        }

        // The child authored this ID in its own history. The parent's first receipt is the delivery here.
        let owner = try prose("owner-first", "Review the handoff", type: "user")
        let delivered = try message("parent-receipt", "assistant", [update("art_first", "First delivery")])
        let reply = try prose("delivery-reply", "The handoff is ready.")
        let base = [owner, delivered, reply]
        let first: [String: [OCTranscriptArtifact]] = ["parent-receipt": [.init(publication: "art_first", title: "First delivery")]]
        let background = try prose("background-reply", "Unrelated completion.")
        let idle = try message("run-idle", "idle")
        let quiet = try prose("quiet-report", "<quiet>Background work</quiet>")
        let next = try prose("owner-next", "Check something else.", type: "user")
        let different = try message("other-receipt", "assistant", [update("art_other", "Another artifact")])
        let sameIDAgain = try message("later-update", "assistant", [update("art_first", "Explicit revision")])
        let sameRun = try message("retry-update", "assistant", [update("art_first", "Explicit revision")])
        let unrelated = try prose("another-reply", "A separate check passed.")
        let latest = try prose("last-reply", "Latest unrelated result.")
        let linkOnly = try prose("link-only", "[See the first artifact](/api/experimental/artifacts/art_first/view/)")
        let reShare = try prose("second-delivery", "[Open the revised artifact](/api/experimental/artifacts/art_first/view/)")
        let server = try #require(URL(string: "https://paired.fixture.invalid"))
        let expected: [String: [OCTranscriptArtifact]] = first.merging([
            "other-receipt": [.init(publication: "art_other", title: "Another artifact")],
            "later-update": [.init(publication: "art_first", title: "Explicit revision")]
        ]) { keep, _ in keep }

        #expect(OCTranscriptArtifact.placed(in: base) == first)
        #expect(OCTranscriptArtifact.placed(in: base + [quiet, background]) == first)
        #expect(OCTranscriptArtifact.placed(in: base + [idle, quiet, background]) == first)
        let tail = [background, different, sameIDAgain, sameRun, reShare, unrelated, next, latest, linkOnly]
        #expect(OCTranscriptArtifact.placed(in: base + [idle, quiet] + tail, on: server) == expected)
        let reconnected = OCThread.merged(previous: base + [idle, quiet, background], recent: tail)
        #expect(OCTranscriptArtifact.placed(in: reconnected, on: server) == expected)
        let older = OCThread.prepend(base + [idle, quiet, background], to: tail)
        #expect(older.map(\.id) == reconnected.map(\.id))
        #expect(OCTranscriptArtifact.placed(in: older, on: server) == expected)
        #expect(OCTranscriptArtifact.placed(in: [latest, linkOnly]).isEmpty)
    }

    @Test @MainActor func quietEditsAndPrependingAnEarlierReceiptKeepTheDisplayedCardAnchored() throws {
        let url = try #require(URL(string: "https://paired.fixture.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture-token")
        let session = try OCSession(raw: ["id": "ses_artifact_handoff"])
        let profile = "artifact-handoff-fixture-\(UUID().uuidString)"
        let thread = OCThread(client: OCSessionClient(api: api), session: session, profile: profile)
        defer {
            thread.deactivate()
            let path = OCDraftFile.path(profile: profile, id: session.id)
            OCDraftWriter.scoped(to: path).drain()
            try? FileManager.default.removeItem(at: path)
        }

        let first = try message("first-parent-handoff", "assistant", [
            call("opencode_artifact_update", input: ["id": "art_shared"], receipt: ["id": "art_shared", "title": "Handoff"])
        ])
        let cursorOverlap = try message("earlier-unrelated", "assistant")
        let second = try message("first-loaded-update", "assistant", [
            call("opencode_artifact_update", input: ["id": "art_shared"], receipt: ["id": "art_shared", "title": "Handoff"])
        ])
        let idle = try message("idle", "idle")
        let route = "/api/experimental/artifacts/art_shared/view/"
        let hiddenLink: OCValue = ["type": "text", "text": .string("<quiet>[Not a re-share](\(route))</quiet>")]
        let quiet = try OCMessage(raw: ["id": "quiet-edit", "type": "assistant", "finish": "stop", "content": [
            call("opencode_artifact_update", input: ["id": "art_shared"], receipt: ["id": "art_shared", "title": "Edited"]),
            hiddenLink
        ]])
        let linkOnly = try OCMessage(raw: ["id": "link-only", "type": "assistant", "finish": "stop",
                                          "content": [["type": "text", "text": .string("[Reference](\(route))")]]])
        let recent = [cursorOverlap, second, idle, quiet, linkOnly]
        let partial = ["first-loaded-update": [OCTranscriptArtifact(publication: "art_shared", title: "Handoff")]]

        #expect(!first.hasConversationContent)
        #expect(!second.hasConversationContent)
        thread.restore(messages: Array(recent.prefix(2)), children: [])
        #expect(thread.transcriptArtifacts == partial)
        thread.rows = OCThread.merged(previous: thread.rows, recent: recent)
        #expect(thread.transcriptArtifacts == partial)
        // This prepend crosses the first receipt without an idle or owner row between the two receipts.
        thread.rows = OCThread.prepend([first, cursorOverlap], to: thread.rows)
        #expect(thread.transcriptArtifacts == partial)
        thread.rows = OCThread.merged(previous: thread.rows, recent: recent)
        #expect(thread.transcriptArtifacts == partial)
        // A fresh projection that already has the whole history anchors to the actual first receipt.
        let complete = ["first-parent-handoff": [OCTranscriptArtifact(publication: "art_shared", title: "Handoff")]]
        #expect(OCTranscriptArtifact.placed(in: thread.rows, on: url) == complete)
        thread.rows = thread.rows.filter { $0.id != second.id }
        #expect(thread.transcriptArtifacts == complete, "A retained anchor still needs its native receipt")
    }

    @Test func updatesOnlyShareAgainWithAnExactVisibleReaderLink() throws {
        let server = try #require(URL(string: "https://paired.fixture.invalid"))
        let receipt = call("opencode_artifact_update", input: ["id": "art_page"], receipt: ["id": "art_page", "title": "Page"])
        let route = "/api/experimental/artifacts/art_page/view/"
        let first = try message("original", "assistant", [receipt])
        let idle = try message("idle", "idle")
        let later = try message("edit", "assistant", [receipt])
        let original = ["original": [OCTranscriptArtifact(publication: "art_page", title: "Page")]]

        for text in [
            "I changed the title.",
            "[Foreign](https://foreign.fixture.invalid\(route))",
            "[Other](/api/experimental/artifacts/art_other/view/)",
            "`[Example](\(route))`",
            "<quiet>[Hidden](\(route))</quiet>",
            "Updated.\n\n<quick_action> [Hidden](\(route))</quick_action>",
        ] {
            let reply = try OCMessage(raw: ["id": "reply", "type": "assistant", "finish": "stop",
                                            "content": [["type": "text", "text": .string(text)]]])
            #expect(OCTranscriptArtifact.placed(in: [first, idle, later, reply], on: server) == original, "\(text)")
        }
        let link = try OCMessage(raw: ["id": "link", "type": "assistant", "finish": "stop",
                                       "content": [["type": "text", "text": .string("[Revised page](\(route))")]]])
        #expect(OCTranscriptArtifact.placed(in: [link], on: server).isEmpty)
        #expect(OCTranscriptArtifact.placed(in: [first, idle, link], on: server) == original)
        #expect(OCTranscriptArtifact.placed(in: [first, idle, later, link], on: server) == [
            "original": [.init(publication: "art_page", title: "Page")],
            "edit": [.init(publication: "art_page", title: "Page")]
        ])
    }

    @Test func aReaderLinkAfterStandaloneActionMarkupStillResharesAnArtifact() throws {
        let server = try #require(URL(string: "https://paired.fixture.invalid"))
        let route = "/api/experimental/artifacts/art_page/view/"
        let receipt = call("opencode_artifact_update", input: ["id": "art_page"], receipt: ["id": "art_page", "title": "Page"])
        let original = try message("original", "assistant", [receipt])
        let idle = try message("idle", "idle")
        let edit = try message("edit", "assistant", [receipt])
        let tag = #"<quick_action kind="chat" label="Read the notes">Read the notes</quick_action>"#
        let hidden = "<quick_action> [Hidden](\(route))</quick_action>"
        func reply(_ tag: String, body: String) throws -> OCMessage {
            let answer = "The update is ready.\n\n\(tag)\n\n\(body)"
            return try OCMessage(raw: ["id": "reply", "type": "assistant", "finish": "stop",
                                      "content": [["type": "text", "text": .string(answer)]]])
        }
        let before = [original, idle, edit]
        let publicLink = try reply(tag, body: "[Open the revised page](\(route))")
        let hiddenLink = try reply(hidden, body: "The notes are ready.")
        let page = OCTranscriptArtifact(publication: "art_page", title: "Page")
        #expect(OCTranscriptArtifact.placed(in: before + [publicLink], on: server) == ["original": [page], "edit": [page]])
        #expect(OCTranscriptArtifact.placed(in: before + [hiddenLink], on: server) == ["original": [page]])
        let split = try OCMessage(raw: ["id": "split", "type": "assistant", "finish": "stop", "content": [
            ["type": "text", "text": "Updated.\n\n<quick_action>"],
            ["type": "text", "text": .string("[Hidden](\(route))")],
            ["type": "text", "text": "</quick_action>\n\nThe notes are ready."],
        ]])
        #expect(OCTranscriptArtifact.placed(in: before + [split], on: server) == ["original": [page]])
    }

    @Test func onlyTheFinalReplyAfterTheReceiptCanConfirmAReshare() throws {
        let server = try #require(URL(string: "https://paired.fixture.invalid"))
        let route = "/api/experimental/artifacts/art_page/view/"
        let receipt = call("opencode_artifact_update", input: ["id": "art_page"], receipt: ["id": "art_page", "title": "Page"])
        let first = try message("original", "assistant", [receipt])
        let idle = try message("idle", "idle")
        let original = ["original": [OCTranscriptArtifact(publication: "art_page", title: "Page")]]
        let reshared = original.merging(["edit": [.init(publication: "art_page", title: "Page")]]) { old, _ in old }
        func text(_ value: String) -> OCValue { ["type": "text", "text": .string(value)] }
        func reply(_ id: String, finish: String, _ parts: [OCValue]) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": .string(finish), "content": .array(parts)])
        }
        let link = text("[Open the revised page](\(route))")
        let preamble = try reply("edit", finish: "tool-calls", [text("I’ll update it."), receipt])
        let linkedPreamble = try reply("edit", finish: "tool-calls", [link, receipt])
        let finished = try reply("final", finish: "stop", [link])
        let ordinary = try reply("ordinary", finish: "stop", [text("Updated.")])
        let quiet = try reply("quiet", finish: "stop", [text("<qui"), text("et>[Hidden](\(route))</quiet>")])
        let hidden = try reply("hidden", finish: "stop", [text("Updated.\n\n<quick_action> [Hidden](\(route))</quick_action>")])
        let sameRow = try reply("edit", finish: "stop", [link, receipt, text("Updated.")])
        let noAnswer = try reply("edit", finish: "stop", [link, receipt])
        let splitQuiet = try reply("edit", finish: "stop", [text("Preamble"), receipt, text("<qui"),
                                                            text("et>[Hidden](\(route))</quiet>")])
        let cutShort = try reply("limited", finish: "length", [link])

        #expect(OCTranscriptArtifact.placed(in: [first, idle, preamble, finished], on: server) == reshared)
        #expect(OCTranscriptArtifact.placed(in: [first, idle, linkedPreamble], on: server) == original)
        #expect(OCTranscriptArtifact.placed(in: [first, idle, linkedPreamble, ordinary, finished], on: server) == original)
        #expect(OCTranscriptArtifact.placed(in: [first, idle, sameRow], on: server) == original)
        for final in [ordinary, quiet, hidden, cutShort] {
            #expect(OCTranscriptArtifact.placed(in: [first, idle, preamble, final, finished], on: server) == original)
        }
        for terminal in [noAnswer, splitQuiet] {
            #expect(OCTranscriptArtifact.placed(in: [first, idle, terminal, finished], on: server) == original)
        }
        let afterReceipt = try reply("edit", finish: "stop", [text("I’ll update it."), receipt, link])
        #expect(OCTranscriptArtifact.placed(in: [first, idle, afterReceipt], on: server) == reshared)
    }

    @Test func stockEmptyStopsKeepAnExactResharePendingOnlyWithinTheSameRun() throws {
        let server = try #require(URL(string: "https://paired.fixture.invalid"))
        let receipt = call("opencode_artifact_update", input: ["id": "art_page"],
                           receipt: ["id": "art_page", "title": "Page"])
        func reply(_ id: String, finish: String = "stop", _ content: [OCValue] = [], error: OCValue = .null) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": .string(finish),
                                "content": .array(content), "error": error])
        }
        let idle = try message("idle", "idle")
        let owner = try OCMessage(raw: ["id": "owner", "type": "user", "text": "A different request."])
        let first = try message("original", "assistant", [receipt])
        let edit = try reply("edit", finish: "tool-calls", [receipt])
        let run = [first, idle, owner, edit]
        let original = ["original": [OCTranscriptArtifact(publication: "art_page", title: "Page")]]
        let reshared = original.merging(["edit": [.init(publication: "art_page", title: "Page")]]) { old, _ in old }
        let next = try reply("answer", [["type": "text", "text": "[Revised page](/api/experimental/artifacts/art_page/view/)"]])
        let nudge = try OCMessage(raw: ["id": "continuation", "type": "synthetic",
                                       "text": "Your previous response had no visible output. Continue and produce a visible response."])
        let empties = try [
            reply("empty"),
            reply("reasoning-only", [["type": "reasoning", "text": "Checking the result."]]),
            reply("whitespace", [["type": "text", "text": "  \n\t "]])
        ]
        // Both supported stock tags record stop, synthetic nudge, then the next assistant in the same run.
        for empty in empties {
            #expect(OCTranscriptArtifact.placed(in: run + [empty, nudge, next], on: server) == reshared)
            #expect(OCTranscriptArtifact.placed(in: run + [empty, nudge], on: server) == original)
            for boundary in [try message("later-idle", "idle"), try message("new-owner", "user")] {
                #expect(OCTranscriptArtifact.placed(in: run + [empty, nudge, boundary, next], on: server) == original)
            }
        }
        let blocked = try [
            reply("empty-failure", error: ["type": "provider", "message": "Failed"]),
            reply("empty-length", finish: "length"),
            reply("tool-only-stop", [call("read")]),
            reply("quiet", [["type": "text", "text": "<quiet>Done.</quiet>"]]),
            reply("ordinary", [["type": "text", "text": "Done."]])
        ]
        for terminal in blocked {
            #expect(OCTranscriptArtifact.placed(in: run + [terminal, next], on: server) == original)
        }
    }

    @Test @MainActor func artifactReshareWaitsForSettledHistoryNotTextDeltas() throws {
        let url = try #require(URL(string: "https://paired.fixture.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture-token")
        let session = try OCSession(raw: ["id": "ses_artifact_stream"])
        let profile = "artifact-stream-fixture-\(UUID().uuidString)"
        let thread = OCThread(client: OCSessionClient(api: api), session: session, profile: profile)
        defer {
            thread.deactivate()
            let path = OCDraftFile.path(profile: profile, id: session.id)
            OCDraftWriter.scoped(to: path).drain()
            try? FileManager.default.removeItem(at: path)
        }
        let receipt = call("opencode_artifact_update", input: ["id": "art_page"], receipt: ["id": "art_page", "title": "Page"])
        let first = try message("original", "assistant", [receipt])
        let idle = try message("idle", "idle")
        let edit = try message("edit", "assistant", [receipt])
        let stream = try message("answer", "assistant", [["type": "text", "text": ""]])
        let original = ["original": [OCTranscriptArtifact(publication: "art_page", title: "Page")]]
        thread.rows = [first, idle, edit, stream]
        thread.loaded = true
        thread.connected = true
        let text = OCWrittenText(messageID: stream.id, ordinal: 0)
        thread.beginText(text)
        for _ in 0..<32 { #expect(thread.append(" ", to: text)) }
        let link = "[Read the revision](/api/experimental/artifacts/art_page/view/)"
        #expect(thread.append(link, to: text))
        #expect(thread.rows.last?.parts.first?.text?.hasSuffix(link) == true)
        #expect(thread.transcriptArtifacts == original)
        let answer = try OCMessage(raw: ["id": "answer", "type": "assistant", "finish": "stop", "content": [
            ["type": "text", "text": .string(link)]
        ]])
        thread.rows = OCThread.merged(previous: thread.rows, recent: [edit, answer])
        #expect(thread.transcriptArtifacts == original.merging(["edit": [.init(publication: "art_page", title: "Page")]]) { old, _ in old })
        #expect(thread.append("Late delta", to: text))
        #expect(thread.rows.last?.parts.first?.text == link)
    }

    @Test func editsInLaterTurnsDoNotAddASecondCard() throws {
        let made = call("opencode_artifact_create", input: ["title": "Orders"],
                        text: "Published Orders (art_one via local): /api/experimental/artifacts/art_one/view/")
        let changed = call("opencode_artifact_update", input: ["id": "art_one"], receipt: ["id": "art_one", "title": "Orders 2"])
        let rows = try [message("u1", "user"), message("a1", "assistant", [made]), message("a2", "assistant", [changed]),
                        message("a3", "assistant"), message("u2", "user"), message("a4", "assistant", [made])]
        #expect(OCTranscriptArtifact.placed(in: rows) == [
            "a1": [.init(publication: "art_one", title: "Orders 2")]
        ])
    }

    @Test func codeModeFailuresAndDeletions() throws {
        func execute(_ calls: [OCValue]) -> OCValue {
            ["type": "tool", "id": "call_2", "name": "execute",
             "state": ["status": "completed", "metadata": ["toolCalls": .array(calls)]]]
        }
        func artifacts(_ parts: [OCValue]) throws -> [OCTranscriptArtifact] {
            try OCTranscriptArtifact.placed(in: [message("a", "assistant", parts)])["a"] ?? []
        }
        let create: OCValue = ["tool": "opencode.artifact_create", "status": "completed", "input": ["title": "Plan"]]
        #expect(try artifacts([execute([create])]).isEmpty)
        var known = create
        known["metadata"] = ["unboundArtifact": ["id": "art_two", "title": "Plan"]]
        #expect(try artifacts([execute([known])]) == [.init(publication: "art_two", title: "Plan")])
        // A renamed or deleted historical publication cannot be replaced by a title match.
        #expect(try artifacts([execute([create]), execute([known])]) == [.init(publication: "art_two", title: "Plan")])
        let delete = call("opencode_artifact_delete", input: ["id": "art_two"])
        #expect(try artifacts([execute([known]), delete]).isEmpty)
        #expect(try artifacts([call("opencode_artifact_create", input: ["title": "No"], status: "error")]).isEmpty)
        #expect(try artifacts([call("write", input: ["title": "No"])]).isEmpty)
    }

    @Test func aNativeIDNotPrintedInTheReaderRouteCannotBeInferredFromTheTitle() throws {
        let bogus = call("opencode_artifact_create", input: ["title": "Plan"],
                         text: "Published Plan (art_wrong via local): /api/experimental/artifacts/art_right/view/")
        let row = try message("a", "assistant", [bogus])
        #expect(OCTranscriptArtifact.placed(in: [row]).isEmpty)
    }

    @Test func onlyCanonicalViewLinksUseThePairedArtifactRoute() throws {
        let relative = try #require(OCTranscriptBlock.styled("[Review](\(view))", files: true).runs.first?.link)
        #expect(OCArtifactViewLink.publication(relative, on: server) == "art_page")
        #expect(OCArtifactViewLink.publication(URL(string: server.absoluteString + view)!, on: server) == "art_page")
        #expect(OCTranscriptBlock.styled("[Review](\(view))", files: false).runs.first?.link == nil)
        for word in [
            "https://elsewhere.example:8443" + view, "https://paired.example" + view,
            "https://user@paired.example:8443" + view, "//paired.example:8443" + view,
            view + "index.html", view + "?tag=1", view + "#note",
            view.replacingOccurrences(of: "art_page", with: "art_%70age"),
            view.replacingOccurrences(of: "art_page", with: "art_../art_page"),
            "/notes/plan.md", "unbound-file://open?path=/notes/plan.md",
        ] {
            #expect(OCArtifactViewLink.publication(URL(string: word)!, on: server) == nil, "\(word)")
        }
    }

    @Test func aReaderStartsWithTheVisibleMarkdownLinkTitle() throws {
        let words = OCTranscriptBlock.styled("Read [the **interactive plan**](\(view)).", files: true)
        let link = try #require(words.runs.compactMap(\.link).first)
        #expect(OCTranscriptLinks.labels(in: words)[link] == "the interactive plan")
    }

    @Test @MainActor func aSavedOpeningBelongsToOnlyOnePairingAndPublication() throws {
        let api = try OCAPI(baseURL: server, token: "fixture-one")
        let other = try OCAPI(baseURL: server, token: "fixture-two")
        let item = OCArtifactItem(publication: "art_page", linkTitle: "Plan")
        let html = "<p>Previously read</p>"
        let snapshot = OCPublishedSnapshot(["info": ["entry": "index.html"], "files": ["index.html": .string(html)]])
        let page = try OCMediaFile(filename: "index.html", bytes: Data(html.utf8))
        OCArtifactOpeningCopy(path: "index.html", file: page, snapshot: snapshot).save(item, api: api)
        #expect(OCArtifactOpeningCopy.read(item, api: api)?.file == page)
        #expect(OCArtifactOpeningCopy.read(item, api: other) == nil)
        #expect(OCArtifactOpeningCopy.read(.init(publication: "art_other", linkTitle: "Plan"), api: api) == nil)
        OCArtifactOpeningCopy.forget(item, api: api)
        #expect(OCArtifactOpeningCopy.read(item, api: api) == nil)
    }

    @Test func designerLinkRemainsTappableWithoutAReadAheadCardAndReceiptStillProducesOneCard() throws {
        func row(_ id: String, _ type: String, parts: [OCValue] = []) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": .string(type), "content": .array(parts)])
        }
        let text: OCValue = ["type": "text", "id": "part_1", "text": .string("""
            [Interactive page](\(view)) and [same page](\(server.absoluteString + view)).
            The literal prose art_unguarded and /api/experimental/artifacts/art_bare/view/ are not a delivery.
            ` [quoted code](/api/experimental/artifacts/art_code/view/) `
            [Foreign](https://elsewhere.example\(view))
            """)]
        let update: OCValue = ["tool": "opencode.artifact_update", "status": "completed",
                               "metadata": ["unboundArtifact": ["id": "art_page", "title": "Native page"]]]
        let execute: OCValue = ["type": "tool", "name": "execute", "id": "part_exec",
                                "state": ["status": "completed", "metadata": ["toolCalls": [update, update]]]]
        let rows = try [row("u1", "user"), row("a1", "assistant", parts: [text]),
                        row("u2", "user"), row("a2", "assistant", parts: [execute, text])]
        let cards = OCTranscriptArtifact.placed(in: rows)
        #expect(Set(cards.keys) == ["a2"])
        #expect(cards["a2"] == [.init(publication: "art_page", title: "Native page")])
        let reader = OCTranscriptBlock.styled("[Interactive page](\(view))", files: true)
        let tap = try #require(reader.runs.compactMap(\.link).first)
        #expect(String(reader.characters) == "Interactive page")
        #expect(OCArtifactViewLink.publication(tap, on: server) == "art_page")
        let context = try row("a3", "assistant", parts: [
            ["type": "reasoning", "id": "part_reason", "text": "[Other](/api/experimental/artifacts/art_reason/view/)"],
            ["type": "text", "id": "part_code", "text": "```\n[Other](/api/experimental/artifacts/art_code/view/)\n```"],
        ])
        #expect(OCTranscriptArtifact.placed(in: [context]).isEmpty)
    }

    @Test func onlyCompletedDirectLookImagesMoveFromChatToActivity() throws {
        let jpeg: OCValue = ["type": "file", "mime": "image/jpeg", "name": "wide-light.jpg",
                             "uri": "data:image/jpeg;base64,AA=="]
        let note: OCValue = ["type": "file", "mime": "text/plain", "name": "notes.txt",
                             "uri": "data:text/plain;base64,AA=="]
        func result(_ name: String, status: String = "completed", inner: [OCValue] = []) throws -> OCToolCard {
            try #require(OCToolCard(raw: ["id": "call_1", "name": .string(name),
                                         "state": ["status": .string(status), "content": [jpeg, note],
                                                   "metadata": ["toolCalls": .array(inner)]]]))
        }
        let look = try result("artifact_look")
        #expect(look.conversationFiles.map(\.name) == ["notes.txt"])
        #expect(look.artifactLookPictures.map(\.name) == ["wide-light.jpg"])
        #expect(look.files.map(\.name) == ["wide-light.jpg", "notes.txt"])
        for ordinary in try [result("fixture_file"), result("generate_image"), result("another.artifact_look"),
                             result("artifact_look", status: "error"),
                             result("execute", inner: [["tool": "artifact_look"], ["tool": "read"]])] {
            #expect(ordinary.conversationFiles == ordinary.files)
            #expect(ordinary.artifactLookPictures.isEmpty)
        }
        let attachment = try #require(OCMessageAttachment(id: "photo", raw: jpeg))
        #expect(OCMediaItem.attachment(attachment).isPicture)
    }

    @Test func aPictureNamedByACompletedReadStaysInActivityBesideOtherCalls() throws {
        let image: OCValue = ["type": "file", "mime": "image/png", "name": "sample.png",
                             "uri": "data:image/png;base64,AA=="]
        let report: OCValue = ["type": "file", "mime": "text/plain", "name": "report.txt",
                               "uri": "data:text/plain;base64,AA=="]
        let script = try #require(OCToolCard(raw: ["id": "batch", "name": "execute", "state": [
            "status": "completed", "content": [image, report],
            "metadata": ["toolCalls": [
                ["tool": "read", "status": "completed", "input": ["path": "sample.png"]],
                ["tool": "opencode.session.prompt", "status": "completed", "input": ["sessionID": "ses_peer"]],
            ]],
        ]]))
        #expect(!script.isPictureInspection)
        #expect(script.inspectionPictures.map(\.name) == ["sample.png"])
        #expect(script.conversationFiles.map(\.name) == ["report.txt"])
        let unmatched = try #require(OCToolCard(raw: ["id": "other", "name": "execute", "state": [
            "status": "completed", "content": [image],
            "metadata": ["toolCalls": [
                ["tool": "read", "status": "completed", "input": ["path": "other.png"]],
                ["tool": "write", "status": "completed", "input": ["path": "notes.txt"]],
            ]],
        ]]))
        #expect(unmatched.inspectionPictures.isEmpty)
        #expect(unmatched.conversationFiles.map(\.name) == ["sample.png"])
    }

    @Test func columnChart() throws {
        guard case .chart(let chart) = OCMermaid("""
        xychart-beta
            title "Orders by day"
            x-axis [Mon, Tue, "Wed, late"]
            y-axis "Orders" 0 --> 130
            bar [58, 61.5, 124]
        """) else { Issue.record("not a chart"); return }
        #expect(chart.title == "Orders by day")
        #expect(chart.labels == ["Mon", "Tue", "Wed, late"])
        #expect(chart.unit == "Orders")
        #expect(chart.highest == 2)
        #expect(!chart.isRows)
        #expect(chart.sentence(2) == "Wed, late: 124 orders")
    }

    @Test func linesAndShares() throws {
        guard case .chart(let lines) = OCMermaid("xychart-beta\nx-axis 0 --> 10\nline \"avg\" [1, 2, 3]\nline [-3, .5, 6]")
        else { Issue.record("not a chart"); return }
        #expect(lines.labels == ["0", "5", "10"])
        #expect(lines.series.map(\.name) == ["avg", "Series 2"])
        #expect(lines.sentence(1) == "5: avg 2, Series 2 0.5")
        guard case .chart(let pie) = OCMermaid("pie showData title Costs\n\"Rent\" : 60\n\"Beans\" : 40")
        else { Issue.record("not a chart"); return }
        #expect(pie.title == "Costs")
        #expect(pie.isRows)
    }

    @Test func flowDiagram() throws {
        guard case .flow(let flow) = OCMermaid("""
        ---
        title: How an order moves
        ---
        flowchart LR
            %% a note
            a["Order (placed)"] --> stock{In stock?}
            stock -->|Yes| ticket[Kitchen ticket] --> text([Text when ready]);
            stock -- No --> refund-note(Refund,<br/>sorry note)
            refund-note -.-> a
            classDef hot fill:#f96
            class stock hot
        """) else { Issue.record("not a diagram"); return }
        #expect(flow.title == "How an order moves")
        #expect(flow.sideways)
        #expect(flow.nodes.map(\.text) == ["Order (placed)", "In stock?", "Kitchen ticket", "Text when ready", "Refund,\nsorry note"])
        #expect(flow.nodes.map(\.decision) == [false, true, false, false, false])
        #expect(flow.edges.map(\.label) == ["", "Yes", "", "No", ""])
        #expect(flow.edges.map(\.dashed) == [false, false, false, false, true])
        #expect(flow.edges.map(\.from) == [0, 1, 2, 1, 4])
        #expect(flow.edges.map(\.to) == [1, 2, 3, 4, 0])
    }

    @Test func whatItCannotDrawStaysCode() {
        for source in ["sequenceDiagram\nA->>B: Hi", "flowchart TD\nsubgraph one\na-->b\nend", "flowchart TD\na-->a",
                       "flowchart RL\na-->b", "xychart-beta\nbar [1, two]", "xychart-beta\nx-axis [a, b]\nbar [1]",
                       "pie\n\"A\" : -3", "pie\n\"A\" : 1" + String(repeating: "0", count: 310), "flowchart TD\na[Unclosed --> b",
                       "flowchart TD\na[\"Unclosed --> b[\"Other\"]", ""] {
            #expect(OCMermaid(source) == nil, "\(source)")
        }
    }

    @Test func flowNodesKeepSharedOpenersSeparateOnOneLine() throws {
        let cases: [(String, [String])] = [
            ("flowchart LR\nstart[Start] --> a[/Input\\] --> b[/Output/]", ["Start", "Input", "Output"]),
            ("flowchart LR\nstart[Start] --> a[/\"Input\"\\] --> b[/\"Output\"/]", ["Start", "Input", "Output"]),
            ("flowchart LR\nstart[Start] --> a[\\Input/] --> b[\\Output\\]", ["Start", "Input", "Output"]),
            ("flowchart LR\nstart[Start] --> a[(optional) Step] --> b[(DB)]", ["Start", "(optional) Step", "DB"]),
            ("flowchart LR\na(((Start))) --> b((Mid)) --> c{{Check}} --> d{Branch}", ["Start", "Mid", "Check", "Branch"])
        ]
        for (source, expected) in cases {
            guard case .flow(let flow) = OCMermaid(source) else { Issue.record("not a flow: \(source)"); continue }
            #expect(flow.nodes.map(\.text) == expected, "\(source)")
            #expect(flow.edges.count == expected.count - 1, "\(source)")
        }
        guard case .flow(let nested) = OCMermaid("flowchart LR\na(((Start))) --> b((Mid)) --> c{{Check}} --> d{Branch}") else {
            Issue.record("not a flow"); return
        }
        #expect(nested.nodes.map(\.decision) == [false, false, false, true])
    }

    @Test(arguments: [false, true]) func layoutKeepsStepsApart(sideways: Bool) throws {
        guard case .flow(let flow) = OCMermaid("""
        graph TD
        a --> b & c & d
        b -->|a longer label| e
        c --> e
        d --> f --> a
        a --> f
        e --> f
        """) else { Issue.record("not a diagram"); return }
        let layout = OCFlowLayout(flow, nodes: flow.nodes.map { _ in CGSize(width: 110, height: 40) },
                                  labels: flow.edges.map { $0.label.isEmpty ? .zero : CGSize(width: 90, height: 16) },
                                  sideways: sideways)
        let whole = CGRect(origin: .zero, size: layout.size).insetBy(dx: -0.01, dy: -0.01)
        for (index, frame) in layout.frames.enumerated() {
            #expect(whole.contains(frame))
            for other in layout.frames.dropFirst(index + 1) { #expect(!frame.intersects(other)) }
        }
        for (edge, line) in zip(flow.edges, layout.lines) {
            #expect(line.points.allSatisfy(whole.contains))
            // It starts and ends on its own steps, and passes through no other.
            #expect(layout.frames[edge.from].insetBy(dx: -0.01, dy: -0.01).contains(try #require(line.points.first)))
            #expect(layout.frames[edge.to].insetBy(dx: -0.01, dy: -0.01).contains(try #require(line.points.last)))
            for (from, to) in zip(line.points, line.points.dropFirst()) {
                #expect(from.x == to.x || from.y == to.y)
                let part = CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(from.x - to.x), height: abs(from.y - to.y))
                for frame in layout.frames { #expect(!frame.insetBy(dx: 0.5, dy: 0.5).intersects(part.insetBy(dx: -0.1, dy: -0.1))) }
            }
        }
    }

    @Test func shortFlowchartBendsStayInsideTheirBoundsWithoutLooping() {
        for offset in [CGFloat(4), CGFloat(8)] {
            let points = [CGPoint(x: 100, y: 40), CGPoint(x: 100, y: 52), CGPoint(x: 100 + offset, y: 52), CGPoint(x: 100 + offset, y: 70)]
            let path = OCVisual.edgePath(points)
            let box = path.boundingRect
            #expect(box.minX >= 99.99 && box.maxX <= 100 + offset + 0.01)
            #expect(box.minY >= 39.99 && box.maxY <= 70.01)
            var xs: [CGFloat] = []
            path.forEach { element in
                switch element {
                case .move(to: let point), .line(to: let point),
                     .quadCurve(to: let point, control: _), .curve(to: let point, control1: _, control2: _):
                    xs.append(point.x)
                case .closeSubpath:
                    break
                }
            }
            #expect(zip(xs, xs.dropFirst()).allSatisfy { $0 <= $1 + 0.01 })
        }
    }
}
