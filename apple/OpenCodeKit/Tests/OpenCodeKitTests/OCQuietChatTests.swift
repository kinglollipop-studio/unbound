import Foundation
import Testing
@testable import OpenCodeKit

struct OCQuietChatTests {
    private func reply(_ id: String, _ text: String, finish: String? = "stop", then tool: Bool = false) throws -> OCMessage {
        var content: [OCValue] = [["type": "text", "text": .string(text)]]
        if tool { content.append(["type": "tool", "id": "call", "name": "read", "state": ["status": "completed", "input": [:]]]) }
        var raw: OCValue = ["id": .string(id), "type": "assistant", "content": .array(content)]
        if let finish { raw["finish"] = .string(finish) }
        return try OCMessage(raw: raw)
    }

    @Test(arguments: [
        ("<quiet>Nothing new.</quiet>", ""), ("\n <QUIET>Two\nlines</quiet>\n", ""),
        ("Use <quiet>this</quiet> tag.", "Use <quiet>this</quiet> tag."),
        ("<quiet>this</quiet> is the tag.", "<quiet>this</quiet> is the tag."),
        ("<quiet>never closed", "<quiet>never closed"), ("<quick", "<quick"),
    ])
    func aQuietReplyHidesOnlyWhenTheTagHoldsAllOfIt(_ text: String, _ shown: String) {
        #expect(OCReplyFollowUpText.visibleText(text, streaming: false) == shown)
    }

    @Test func aQuietReplyNeverFlashesWhileItIsWritten() {
        let full = "<quiet>Nothing new.</quiet>"
        for end in 1...full.count {
            #expect(OCReplyFollowUpText.visibleText(String(full.prefix(end)), streaming: true).isEmpty)
        }
        #expect(OCReplyFollowUpText.visibleText("< not a tag", streaming: true) == "< not a tag")
    }

    @Test(arguments: [false, true])
    func repeatedTerminalControlsNeverShowInAnOwnerReply(_ split: Bool) throws {
        let owner = try OCMessage(raw: ["id": "owner", "type": "user", "text": "Did it finish?"])
        let pieces = split ? ["Done.\n<qui", "et>No update.</quiet>\n", "<quiet>No up", "date.</quiet>"]
            : ["Done.\n<quiet>No update.</quiet>\n<quiet>No update.</quiet>"]
        for finished in [false, true] {
            let row = try OCMessage(raw: ["id": "repeated", "type": "assistant", "finish": finished ? "stop" : .null,
                "content": .array(pieces.map { ["type": "text", "text": .string($0)] })])
            let words = row.parts.compactMap { row.words(in: $0) }
            #expect(words == ["Done."])
            #expect(OCNewReply.latest(in: [owner, row]) == (finished ? row.id : nil))
        }
    }

    @Test func aSubstantiveTailRevealsItsWordsOnlyAfterTheWrapperCloses() throws {
        let prose = "The backup needs attention."
        let payload = "The backup failed; renew the key."
        let line = "<quiet>\(payload)</quiet>"
        for count in 1...line.count {
            let tail = String(line.prefix(count))
            let pieces = [prose + "\n", String(tail.prefix(4)), String(tail.dropFirst(4))]
            let row = try OCMessage(raw: ["id": "backup", "type": "assistant",
                "content": .array(pieces.map { ["type": "text", "text": .string($0)] })])
            let visible = row.parts.compactMap { row.words(in: $0) }.joined()
            #expect(visible == (count < line.count ? prose : prose + "\n" + payload))
        }
    }

    @Test(arguments: [
        "Workers use this syntax:\n<quiet>Literal spelling.</quiet>",
        "> A quoted example.\n<quiet>Literal spelling.</quiet>",
        "```xml\n<quiet>Literal spelling.</quiet>\n```",
        "    <quiet>Literal spelling.</quiet>",
    ])
    func removingAnEarlierRoutineLineKeepsTheLaterLiteralExample(_ example: String) {
        let mixed = "<quiet>No update.</quiet>\n" + example
        #expect(OCReplyFollowUpText.visibleText(mixed, streaming: true) == example)
        #expect(OCReplyFollowUpText.visibleText(mixed, streaming: false) == example)
    }

    @Test(arguments: [
        ("The syntax is:\n<quiet>Example.</quiet>\n\nI checked it.", true,
         "The syntax is:\n<quiet>Example.</quiet>\n\nI checked it."),
        ("The parser accepts `<quiet>Example</quiet>`. <quiet>Back up the files.</quiet>", false,
         "The parser accepts `<quiet>Example</quiet>`. Back up the files."),
        ("I checked the logs.\n<quiet>The backup failed.\nThe disk is full.</quiet>", false,
         "I checked the logs.\nThe backup failed.\nThe disk is full."),
        ("<quiet>No update.", false, "No update."),
        ("<QUIET>No update.</QUIET>", false, "No update."),
    ])
    func aRoutineFooterDistinguishesRealWordsFromLiteralWrappers(_ prefix: String, _ canonical: Bool, _ expected: String) throws {
        let row = try reply("quiet-prefix", prefix + "\n<quiet>No update.</quiet>")
        let normalized = OCNormalizedReply(row)
        #expect(normalized.hasCanonicalQuietSuffix == canonical)
        #expect(row.parts.compactMap { normalized.words(in: $0) } == [expected])
    }

    @Test @MainActor func aStandaloneQuietTailNeverLeaksThroughSplitNativeText() throws {
        let prefix = "The spare key is in the blue drawer."
        let tag = "  <QuIeT>No update.</quiet>"
        for end in 1...tag.count {
            let tail = String(tag.prefix(end))
            let split = tail.count / 2
            let parts: [OCValue] = [prefix, "\r\n", String(tail.prefix(split)), String(tail.dropFirst(split))]
                .map { ["type": "text", "text": .string($0)] }
            for finished in [false, true] where !finished || end == tag.count {
                let row = try OCMessage(raw: ["id": "msg_split", "type": "assistant",
                    "finish": finished ? "stop" : .null, "content": .array(parts)])
                #expect(row.parts.compactMap { row.words(in: $0) } == [prefix])
                #expect(OCFindInProject.bodyText(row) == prefix)
                if finished { #expect(OCNewReply.latest(in: [row]) == row.id) }
            }
        }
    }

    @Test(arguments: [
        "See <quiet>example</quiet>.",
        "`<quiet>example</quiet>`",
        "Use `the spelling\n<quiet>example</quiet>\n` literally.",
        "## <quiet>example</quiet>",
        "> <quiet>example</quiet>",
        "> Here is an example.\n<quiet>example</quiet>",
        "\\<quiet>example</quiet>",
        "Workers use this syntax:  \r\n\r\n<QUiet>Literal spelling.</quiet>",
        "Literal malformed markup:\n<quiet><quiet>example</quiet>",
        "````xml\n<quiet>example</quiet>",
        "~~~xml\n<quiet>example</quiet>\n~~~",
        "    <quiet>example</quiet>",
        "The example:\n\n\t<quiet>example</quiet>",
    ])
    func literalQuietMarkupIsNotAControlLine(_ text: String) throws {
        for finish in [nil, "stop"] {
            let row = try reply("literal", text, finish: finish)
            #expect(row.parts.compactMap { row.words(in: $0) } == [text])
        }
    }

    @Test(arguments: ["", "\n", "  \r\n\r\n", "\r\n  "]) @MainActor
    func aColonIntroducedQuietExampleSurvivesEveryNativeTextSplit(_ separator: String) throws {
        let lead = "Workers use this syntax:"
        let marker = "<QuIeT>Literal spelling.</quiet>"
        let finishes: [OCValue] = [.null, "stop"]
        for split in 0...marker.count {
            let parts = [lead + separator, String(marker.prefix(split)), String(marker.dropFirst(split))]
            for finish in finishes {
                let row = try OCMessage(raw: ["id": "example", "type": "assistant", "finish": finish,
                    "content": .array(parts.map { ["type": "text", "text": .string($0)] })])
                let reply = OCNormalizedReply(row)
                #expect(!reply.hasQuietSuffix)
                let visible = row.parts.compactMap { reply.words(in: $0) }
                #expect(visible.joined(separator: "\n").hasSuffix(marker))
                #expect(visible.joined() == parts.joined())
                #expect(OCFindInProject.bodyText(row).hasSuffix(marker))
                #expect(WatchLine(row)?.text.hasSuffix(marker) == true)
            }
        }
    }

    @Test func aPartialClosingTagStaysLiteralInAColonIntroducedExample() throws {
        let parts = ["Workers use this syntax:\n", "<quiet>Literal spelling.", "<"]
        let row = try OCMessage(raw: ["id": "example", "type": "assistant",
            "content": .array(parts.map { ["type": "text", "text": .string($0)] })])
        let reply = OCNormalizedReply(row)
        #expect(row.parts.compactMap { reply.words(in: $0) }.joined() == parts.joined())
    }

    @Test func aCodeSampleCanSpanNativeTextParts() throws {
        let texts = ["```xml\n", "<quiet>example</quiet>", "\n```"]
        let parts: [OCValue] = texts.map { ["type": "text", "text": .string($0)] }
        let row = try OCMessage(raw: ["id": "literal", "type": "assistant", "finish": "stop", "content": .array(parts)])
        #expect(row.parts.compactMap { row.words(in: $0) } == texts)
    }

    @Test func emptyTagPartsNeverFlashAndOrdinaryTextIsImmediate() {
        let pair = "<tool-call-note> \n </tool-call-note>"
        for end in 1...pair.count {
            #expect(OCReplyFollowUpText.visibleText(String(pair.prefix(end)), streaming: true).isEmpty)
        }
        for text in ["A", "A plain reply", "< 3", "<b>g", "<b></x", "<not a tag", "<https://example.invalid"] {
            #expect(OCReplyFollowUpText.visibleText(text, streaming: true) == text)
        }
    }

    @Test(arguments: [
        (" \tOrdinary **words**.\r\n ", true),
        ("\u{00a0}e\u{0301} 👩🏽‍💻 ＜quiet＞\u{3000}", true),
        (" \u{200b} ", true),
        (" \u{00a0}\u{3000}\r\n\t", false),
        ("", false),
    ])
    func plainNativeTextMatchesNormalizationByteForByte(_ text: String, _ visible: Bool) throws {
        for finish in [nil, "stop"] {
            let row = try reply("plain", text, finish: finish)
            let part = try #require(row.parts.first)
            let plain = try #require(row.plainReplyText)
            let expected = visible ? Array(text.utf8) : nil
            let normalized = OCNormalizedReply(row).words(in: part)
            #expect(plain.words.map { Array($0.utf8) } == expected)
            #expect(normalized.map { Array($0.utf8) } == expected)
            #expect(row.words(in: part).map { Array($0.utf8) } == expected)
            #expect(row.words(in: part, keepingEmptyTagAnchor: true).map { Array($0.utf8) } == expected)
            #expect(OCNewReply.latest(in: [row]) == (finish != nil && visible ? row.id : nil))
            let foreign = OCMessagePart(id: "another-0", raw: part.raw)
            #expect(row.words(in: foreign) == nil)
        }
    }

    @Test func anyASCIILessThanByteLeavesTextToTheMarkupParser() throws {
        for text in ["<\u{fe0f} literal", "x < 3", "<quiet>Checked.</quiet>", "<note></note>",
                     "<quick_action>Go</quick_action>"] {
            let row = try reply("markup", text)
            let part = try #require(row.parts.first)
            #expect(row.plainReplyText == nil)
            #expect(row.words(in: part) == OCNormalizedReply(row).words(in: part))
        }
    }

    @Test func mixedNativePartsKeepTheirOlderVisibilityRules() throws {
        let prose: OCValue = ["type": "text", "text": "Working prose."]
        let reasoning: OCValue = ["type": "reasoning", "text": "Private thought."]
        let tool: OCValue = ["type": "tool", "id": "call", "name": "read", "state": ["status": "completed"]]
        let answer: OCValue = ["type": "text", "text": "Final answer."]
        let opening: OCValue = ["type": "text", "text": "<qui"]
        let closing: OCValue = ["type": "text", "text": "et>Checked.</quiet>"]
        let cases: [([OCValue], [String], Bool)] = [
            ([reasoning], [], false),
            ([["type": "text"]], [], false),
            ([prose, reasoning], ["Working prose."], true),
            ([prose, tool], ["Working prose."], false),
            ([prose, tool, reasoning, answer], ["Working prose.", "Final answer."], true),
            ([.null, answer], ["Final answer."], true),
            ([opening, reasoning, closing], [], false),
        ]
        for (parts, visible, isNews) in cases {
            let row = try OCMessage(raw: ["id": "mixed", "type": "assistant", "finish": "stop", "content": .array(parts)])
            let fallback = OCNormalizedReply(row)
            #expect(row.plainReplyText == nil)
            #expect(row.parts.compactMap { fallback.words(in: $0) } == visible)
            #expect(row.parts.compactMap { row.words(in: $0) } == visible)
            #expect(OCNewReply.latest(in: [row]) == (isNews ? row.id : nil))
        }
    }

    @Test @MainActor func onlyWholeEmptyAssistantPartsAreHidden() throws {
        let tag = "<tool-call-note></tool-call-note>"
        let surrounded = "\n <Name_2.example> \t\n </Name_2.example> \n"
        let literal = ["<tool-call-note>words</tool-call-note>", "    " + tag,
                       "> " + tag, "`" + tag + "`", "```xml\n" + tag + "\n```",
                       "Use " + tag + " here.", "<b></a>", "<b>"]
        let texts = [tag, surrounded] + literal
        for streaming in [false, true] {
            for text in texts.dropLast(streaming ? 1 : 0) {
                let shown = text == tag || text == surrounded ? nil : text
                let message = try reply("msg", text, finish: streaming ? nil : "stop")
                let part = try #require(message.parts.first)
                #expect(message.words(in: part) == shown)
                #expect(message.hasConversationContent == (shown != nil))
            }
        }
        let parts: [OCValue] = [tag, "Actual reply."].map { ["type": "text", "text": .string($0)] }
        let assistant = try OCMessage(raw: ["id": "assistant", "type": "assistant", "finish": "stop", "content": .array(parts)])
        #expect(OCFindInProject.bodyText(assistant) == "Actual reply.")
        let owner = try OCMessage(raw: ["id": "owner", "type": "user", "text": .string(tag)])
        #expect(OCFindInProject.bodyText(owner) == tag)
    }

    @Test(arguments: ["<quiet>Checked.</quiet>", "<quiet>No update.</quiet>"])
    @MainActor func aNativeTextBoundaryDoesNotTurnAnExampleIntoAControl(_ example: String) throws {
        let explanation = "This is how the tag is written."
        let cases: [([String], [String])] = [
            ([example, " " + explanation], [example, " " + explanation]),
            ([example + " " + explanation], [example + " " + explanation]),
            ([explanation + " ", example], [explanation + " ", example]),
            ([example], []),
            ([String(example.prefix(4)), String(example.dropFirst(4))], []),
        ]
        for (texts, shown) in cases {
            let parts: [OCValue] = texts.map { ["type": "text", "text": .string($0)] }
            for finish in [OCValue.null, "stop"] {
                let row = try OCMessage(raw: ["id": "msg_text", "type": "assistant", "finish": finish, "content": .array(parts)])
                let reply = OCNormalizedReply(row)
                #expect(!reply.hasCanonicalQuietSuffix)
                #expect(row.parts.compactMap { reply.words(in: $0) } == shown)
                #expect(row.hasConversationContent == !shown.isEmpty)
                #expect(OCFindInProject.bodyText(row) == shown.joined(separator: "\n"))
                #expect(OCNewReply.latest(in: [row]) == (finish == .null || shown.isEmpty ? nil : row.id))
            }
        }
        let rendered = OCReplyLayout(example).pieces.compactMap(\.words).map { String($0.characters) }.joined()
        #expect(rendered == example)
    }

    @Test func onlyAFinishedAnswerIsNews() throws {
        let answer = try reply("msg_1", "Done.")
        let quiet = try reply("msg_2", "<quiet>Checked.</quiet>")
        let step = try reply("msg_3", "Let me look.", finish: "tool-calls", then: true)
        let writing = try reply("msg_4", "The next", finish: nil)
        let report = try OCMessage(raw: ["id": "msg_5", "type": "synthetic", "metadata": ["source": "subagent", "childID": "a"]])
        #expect(OCNewReply.latest(in: [answer, quiet, step, writing, report]) == "msg_1")
        #expect(OCNewReply.latest(in: [quiet]) == nil)
    }

    @Test func onlyAnswersAndMarkedRepliesAreNews() throws {
        func row(_ id: String, at: Int, _ raw: OCValue) throws -> OCMessage {
            var fields = raw.object
            fields["id"] = .string(id)
            fields["time"] = ["created": .number(Decimal(at))]
            return try OCMessage(raw: .object(fields))
        }
        func said(_ id: String, at: Int, _ text: String) throws -> OCMessage {
            try row(id, at: at, ["type": "assistant", "finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        }
        let report: OCValue = ["type": "synthetic", "metadata": ["source": "subagent", "childID": "a", "state": "completed"]]
        let idle: OCValue = ["type": "idle", "outcome": "succeeded"]
        let question: OCValue = ["type": "assistant", "finish": "tool-calls", "content": [
            ["type": "tool", "id": "call", "name": "question", "state": ["status": "completed", "input": [:]]],
        ]]
        let rows = try [
            row("asked", at: 1, ["type": "user", "text": "How is it going?"]), row("joined", at: 2, report),
            said("answer", at: 3, "Almost there."), row("rest", at: 4, idle),
            row("report", at: 5, report), said("update", at: 6, "One check is in."), row("rest2", at: 7, idle),
            row("report2", at: 8, report), said("done", at: 9, "All of it is finished."), row("rest3", at: 10, idle),
            row("report3", at: 11, report), row("question", at: 12, question), said("after", at: 13, "I’ll take the blue one."),
        ]
        #expect(OCNewReply.news(in: rows, marked: nil) == ["answer", "after"])
        #expect(OCNewReply.news(in: rows, marked: 10) == ["answer", "done", "after"])
        #expect(OCNewReply.latest(in: Array(rows.prefix(10))) == "answer")
        #expect(OCNewReply.latest(in: Array(rows.prefix(10)), marked: 10) == "done")
    }

    @Test @MainActor func legacyNewsMarksDoNotHideUnclassifiedConversations() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        func chat(_ id: String, news: Int?) throws -> OCSession {
            let metadata: OCValue = news.map { ["unbound.news": .number(Decimal($0))] } ?? [:]
            return try OCSession(raw: ["id": .string(id), "title": "Chat", "outcome": "succeeded", "metadata": metadata,
                                       "time": ["created": 1, "viewed": 5, "idle": 9]])
        }
        let plain = try chat("plain", news: nil), old = try chat("old", news: 4), new = try chat("new", news: 9)
        workspace.sessions = [plain]
        #expect(workspace.isNew(plain), "A server without the plugin marks nothing.")
        workspace.sessions = [plain, old, new]
        #expect([plain, old, new].map(workspace.isNew) == [true, true, true])
    }

    @Test(arguments: ["ordinary", "removed", "answer"])
    func onlyAnAnswerReactionMakesTheNextReplyNews(_ kind: String) throws {
        var reaction: OCValue = ["messageID": "msg_first", "partID": "msg_first-0", "emoji": "👍"]
        if kind != "ordinary" { reaction[kind] = true }
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        let emoji = try OCMessage(raw: ["id": "msg_emoji", "type": "synthetic",
                                       "metadata": ["source": .string(OCReactions.source), OCReactions.key: reaction]])
        let update = try reply("msg_update", "The check is in.")
        #expect(OCNewReply.latest(in: [idle, emoji, update]) == (kind == "answer" ? update.id : nil))
    }

    @Test func theButtonWaitsForAReplyAndForgetsItAtTheEnd() throws {
        let first = try reply("msg_1", "One."), second = try reply("msg_2", "Two.")
        var news = OCNewReply()
        news.arrived([first.id], in: [first], atEnd: false)
        #expect(!news.waits, "Opening a conversation brings no news.")
        news.arrived([first.id, second.id], in: [first, second], atEnd: false)
        #expect(news.waits)
        news.arrived([first.id], in: [first], atEnd: false)
        #expect(!news.waits)
        news.arrived([first.id, second.id], in: [first, second], atEnd: false)
        #expect(news.waits)
        news.reachedEnd("msg_2")
        #expect(!news.waits)
        // Taking a reply back shows an older one again.
        news.arrived([first.id], in: [first], atEnd: false)
        #expect(!news.waits)
        news.arrived([first.id, second.id], in: [first, second], atEnd: true)
        #expect(!news.waits)
    }

    @Test func restoringTheSeenTailDoesNotAnnounceItAsNew() throws {
        let a = try reply("msg_a", "First."), b = try reply("msg_b", "Second.")
        var news = OCNewReply()
        news.arrived([a.id, b.id], in: [a, b], atEnd: true)
        news.reachedEnd(a.id, in: [a, b], removed: [b.id])
        news.arrived([a.id], in: [a, b], atEnd: false, removed: [b.id])
        #expect(!news.waits)
        news.reachedEnd(a.id)
        news.arrived([a.id, b.id], in: [a, b], atEnd: false)
        #expect(!news.waits, "Restoring the old reply is not a delivery.")
    }

    @Test func restoringANewerReplyDoesNotClearAnUnreadReplyWhileReading() throws {
        let a = try reply("msg_a", "Already read.")
        let b = try reply("msg_b", "New reply.")
        let c = try reply("msg_c", "Restored old reply.")
        let d = try reply("msg_d", "Another new reply.")
        var news = OCNewReply()
        news.arrived([a.id], in: [a], atEnd: true)
        news.arrived([a.id, b.id], in: [a, b, c], atEnd: false, removed: [c.id])
        #expect(news.waits)
        news.arrived([a.id, b.id, c.id], in: [a, b, c], atEnd: false)
        #expect(news.waits, "Restoring C must not acknowledge the still-visible new B.")
        #expect(news.seen == a.id)
        news.arrived([a.id, c.id], in: [a, b, c], atEnd: false, removed: [b.id])
        #expect(!news.waits, "Deleting B leaves no new reply waiting.")
        news.arrived([a.id, c.id, d.id], in: [a, b, c, d], atEnd: false, removed: [b.id])
        #expect(news.waits)
        news.reachedEnd(d.id, in: [a, b, c, d])
        #expect(news.seen == d.id)
        #expect(!news.waits)
    }

    @Test func realDeliveryWhileTheSeenTailIsDeletedStillWaitsForTheReader() throws {
        let a = try reply("msg_a", "First."), b = try reply("msg_b", "Second.")
        let c = try reply("msg_c", "Third.")
        var news = OCNewReply()
        news.arrived([a.id, b.id], in: [a, b], atEnd: true)
        news.arrived([a.id, c.id], in: [a, b, c], atEnd: false, removed: [b.id])
        #expect(news.seen == b.id)
        #expect(news.waits)
        news.arrived([a.id, b.id, c.id], in: [a, b, c], atEnd: false)
        #expect(news.waits, "Restoring B must not mark the genuinely new C read.")
        news.reachedEnd(c.id, in: [a, b, c])
        #expect(news.seen == c.id)
        #expect(!news.waits)

        var replaced = OCNewReply()
        replaced.arrived([a.id, b.id], in: [a, b], atEnd: true)
        replaced.arrived([a.id], in: [a, b], atEnd: false, removed: [b.id])
        replaced.arrived([c.id], in: [c], atEnd: false, removed: [b.id])
        #expect(replaced.seen == c.id, "Replacement history gets a fresh baseline when B is no longer loaded.")
        let d = try reply("msg_d", "Fourth.")
        replaced.arrived([c.id, d.id], in: [c, d], atEnd: false, removed: [b.id])
        #expect(replaced.waits)
    }

    @Test func theUnreadLineStartsAtWordsForTheOwner() throws {
        func dated(_ id: String, _ text: String, _ at: Int) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": "stop", "time": ["created": .number(Decimal(at))],
                                "content": [["type": "text", "text": .string(text)]]])
        }
        let chat = try OCSession(raw: ["id": "chat", "title": "Chat", "outcome": "succeeded", "time": ["created": 1, "viewed": 5, "idle": 30]])
        let owner = try conversationRow("owner", "user", at: 8)
        let quiet = try dated("msg_quiet", "<quiet>Still going.</quiet>", 10), news = try dated("msg_news", "It’s ready.", 20)
        let settled = try conversationRow("settled", "idle", at: 30, ["outcome": "succeeded"])
        #expect(OCUnreadDivider.boundary(session: chat, messages: [owner, quiet, settled]) == nil)
        #expect(OCUnreadDivider.boundary(session: chat, messages: [owner, quiet, news, settled]) == "msg_news")
    }

    @Test func theUnreadLineSkipsWorkingNotesEvenIfTheyResembleAFinishedReply() throws {
        let chat = try OCSession(raw: ["id": "chat", "time": ["created": 1, "viewed": 5, "idle": 30]])
        let rows = try [
            conversationRow("owner", "user", at: 4),
            conversationRow("note", "assistant", at: 10, [
                "finish": "stop", "content": [["type": "text", "text": "I’ll check the output."]],
            ]),
            conversationRow("quiet", "assistant", at: 20, [
                "finish": "stop", "content": [["type": "text", "text": "<quiet>No change.</quiet>"]],
            ]),
            conversationRow("settled", "idle", at: 30, ["outcome": "succeeded"]),
        ]
        #expect(OCUnreadDivider.boundary(session: chat, messages: rows) == nil)
    }

    @Test func theUnreadLineUsesWhenTheReplyWasDeliveredNotWhenItStarted() throws {
        let chat = try OCSession(raw: ["id": "chat", "time": ["created": 1, "viewed": 15, "idle": 30]])
        let rows = try [
            conversationRow("owner", "user", at: 4),
            conversationRow("answer", "assistant", at: 10, [
                "finish": "stop", "content": [["type": "text", "text": "The output is ready."]],
            ]),
            conversationRow("settled", "idle", at: 30, ["outcome": "succeeded"]),
        ]
        #expect(OCUnreadDivider.boundary(session: chat, messages: rows) == "answer")
    }

    @Test @MainActor func workingDoesNotClearPossiblyUnreadEarlierContent() throws {
        let api = try fixtureAPI()
        defer { api.transport.invalidateAndCancel() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        workspace.isOnline = true
        let time: OCValue = ["created": 1, "viewed": 5, "idle": 10]
        let root = try OCSession(raw: ["id": "root", "time": time])
        let manual = try OCSession(raw: ["id": "root", "time": time, "metadata": [OCSession.unreadKey: 10]])
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "time": time])
        workspace.active = [root.id, child.id]
        #expect(workspace.hasUnreadWork(in: root))
        #expect(workspace.hasUnreadWork(in: manual))
        #expect(workspace.isNew(child))
    }

    @Test func aWorkingTailDoesNotAdvanceTheJumpButton() throws {
        let prior = try conversationRow("prior", "assistant", at: 5, [
            "finish": "stop", "content": [["type": "text", "text": "Here is the first result."]],
        ])
        let next = try conversationRow("reply", "assistant", at: 20, [
            "finish": "stop", "content": [["type": "text", "text": "The second result is verified."]],
        ])
        let rows = try [
            conversationRow("owner", "user", at: 4), prior,
            conversationRow("settled", "idle", at: 10, ["outcome": "succeeded"]),
            conversationRow("next", "user", at: 15), next,
        ]
        let deliveries = OCNewReply.delivered(in: rows).map(\.id)
        var button = OCNewReply()
        button.arrived([prior.id], in: rows, atEnd: false)
        button.arrived(deliveries, in: rows, atEnd: false)
        #expect(deliveries.last == prior.id)
        #expect(!button.waits)
        let ended = try conversationRow("ended", "idle", at: 30, ["outcome": "succeeded"])
        button.arrived(OCNewReply.delivered(in: rows + [ended]).map(\.id), in: rows + [ended], atEnd: false)
        #expect(button.waits)
    }

    @Test @MainActor func loadedRootUnreadFollowsNativeHistoryNotTheIdleClockAlone() throws {
        let api = try fixtureAPI()
        defer { api.transport.invalidateAndCancel() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let root = try OCSession(raw: ["id": "root", "time": ["created": 1, "viewed": 5, "idle": 30]])
        let chat = OCThread(client: workspace.client, session: root, profile: "fixture")
        let start = try conversationRow("note", "user", at: 10, ["metadata": ["source": "unbound-check"]])
        let done = try conversationRow("settled", "idle", at: 30, ["outcome": "succeeded"])
        let words = try conversationRow("msg_words", "assistant", at: 20, [
            "finish": "stop", "content": [["type": "text", "text": "Checked the output."]],
        ])
        workspace.thread = chat
        chat.loaded = true
        chat.connected = true
        chat.rows = [start, words, done]
        #expect(workspace.isNew(root), "Plain agent-started prose is visibly unfolded.")
        chat.rows = try [conversationRow("owner", "user", at: 10), words, done]
        #expect(workspace.isNew(root))
        chat.messageDeletions.restoreMask([words.id])
        #expect(!workspace.isNew(root), "A masked reply should not mark the channel unread.")
    }

    @Test @MainActor func loadedDotsUseTheSharedVisibilityCases() throws {
        let api = try fixtureAPI()
        defer { api.transport.invalidateAndCancel() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let root = (0..<5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let file = root.appending(path: "apple/Tests/StockOpenCode/unread-visibility.json")
        let cases = try JSONDecoder().decode(OCValue.self, from: Data(contentsOf: file)).array
        try #require(!cases.isEmpty)
        for example in cases {
            let name = try #require(example["id"].string)
            let source = try #require(example["source"].string)
            // Apple still recognizes this legacy hint for transcript folding.
            // The server cannot treat that label alone as permission to acknowledge it.
            if source == "labelled-check" { continue }
            let hasRequest = example["request"] != .null
            let expected = try #require(example["visible"].bool as Bool?)
            let row = try OCSession(raw: ["id": .string(name), "time": ["created": 1, "viewed": hasRequest ? 30 : 5, "idle": 30]])
            let chat = OCThread(client: workspace.client, session: row, profile: "fixture")
            var rows = try [conversationRow("seen", "idle", at: 5, ["outcome": "succeeded"])]
            switch source {
            case "owner":
                rows.append(try conversationRow("wake", "user", at: 10, [
                    "text": "Please check.", "metadata": [OCSessionClient.ownerKey: true],
                ]))
            case "handoff":
                rows.append(try conversationRow("wake", "user", at: 10, [
                    "text": "Check the other session.", "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]],
                ]))
            default:
                rows.append(try conversationRow("wake", "synthetic", at: 10, [
                    "metadata": ["source": .string(source), "state": example["state"]],
                ]))
            }
            let afterTool = example["afterTool"] == true
            let followUp = try example["followUp"].string.map { source in
                try conversationRow("follow-up", "synthetic", at: afterTool ? 17 : 11, [
                    "metadata": ["source": .string(source)],
                ])
            }
            if let followUp, !afterTool { rows.append(followUp) }
            if let prior = example["prior"].string {
                rows.append(try conversationRow("prior", "assistant", at: 12, [
                    "finish": "stop", "content": [["type": "text", "text": .string(prior)]],
                ]))
            }
            if let preamble = example["beforeTool"].string {
                let failed = example["failedHandoff"] == true
                let trace: OCValue = ["tool": "opencode.session.prompt", "status": "error", "input": ["sessionID": "ses_other"]]
                rows.append(try conversationRow("step", "assistant", at: 14, [
                    "sessionID": .string(name), "finish": "tool-calls", "model": ["providerID": "claude-agent"], "content": [
                        ["type": "text", "text": .string(preamble)],
                        ["type": "tool", "name": failed ? "execute" : "read", "id": "call", "state": [
                            "status": "completed", "metadata": failed ? ["toolCalls": [trace]] : [:],
                        ]],
                    ],
                ]))
            }
            if let followUp, afterTool { rows.append(followUp) }
            rows.append(try conversationRow("reply", "assistant", at: 20, [
                "finish": "stop",
                "content": .array(example["parts"].array.map { ["type": "text", "text": $0] }),
            ]))
            rows.append(try conversationRow("end", "idle", at: 30, ["outcome": example["outcome"] == .null ? "succeeded" : example["outcome"]]))
            if example["keepPreamble"] == true {
                // A later annotation keeps this text at its original visible anchor.
                rows.append(try conversationRow("annotation", "assistant", at: 35, ["finish": "tool-calls", "content": [
                    ["type": "tool", "name": "annotate", "state": ["status": "completed", "metadata": [
                        OCMessageUpdate.key: [["messageID": "step", "now": "Still current."]],
                    ]]],
                ]]))
            }
            if example["request"] == "question" { chat.forms = [["id": "form"]] }
            if example["request"] == "permission" { chat.permissions = [["id": "perm"]] }
            workspace.thread = chat
            chat.loaded = true
            chat.connected = true
            chat.rows = rows
            #expect(workspace.isNew(row) == expected, Comment(rawValue: name))
            if !hasRequest {
                #expect(OCRootUnread.inHistory(chat, session: row) == (expected ? .visible : .quiet), Comment(rawValue: name))
            }
        }
    }

    @Test @MainActor func serverEvidenceIsBoundToTheExactIdleAndView() async throws {
        let api = try fixtureAPI()
        defer { api.transport.invalidateAndCancel() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        func session(_ id: String, viewed: Int = 5, idle: Int = 30, manual: Bool = false) throws -> OCSession {
            try OCSession(raw: ["id": .string(id), "time": ["created": 1, "viewed": .number(Decimal(viewed)), "idle": .number(Decimal(idle))],
                                "metadata": manual ? [OCSession.unreadKey: .number(Decimal(idle))] : [:]])
        }
        let quiet = try (0..<35).map { try session("rpc-quiet-\($0)") }
        let visible = try session("rpc-visible")
        let pending = try session("rpc-pending", viewed: 5, idle: 5)
        let unknown = try session("rpc-unknown")
        let manual = try session("rpc-quiet-manual", manual: true)
        await workspace.rootUnread.refresh(quiet + [visible, pending, unknown, manual], api: api)?.value

        #expect(quiet.allSatisfy { !workspace.isNew($0) }, "The bounded requests cover both batches.")
        #expect(workspace.isNew(visible))
        #expect(workspace.isNew(pending), "An open decision is actionable after a view.")
        #expect(workspace.isNew(unknown), "An omitted entry does not suppress native unread.")
        #expect(workspace.isNew(manual), "Explicit unread wins over a quiet result.")
        let newerIdle = try session(quiet[0].id, idle: 31)
        let newerView = try session(quiet[0].id, viewed: 6)
        #expect(workspace.isNew(newerIdle), "One quiet ending cannot suppress the next one.")
        #expect(workspace.isNew(newerView), "The receipt must match the view boundary too.")
        let chat = OCThread(client: workspace.client, session: quiet[0], profile: "fixture")
        chat.connected = true
        chat.loaded = true
        chat.rows = try [conversationRow("wake", "user", at: 6), reply("answer", "There is a real finding."),
                         conversationRow("idle", "idle", at: 30, ["outcome": "succeeded"])]
        workspace.thread = chat
        #expect(workspace.isNew(quiet[0]), "Locally visible content wins if server evidence disagrees.")
    }

    @Test @MainActor func missingUnreadHistoryIsNotProofOfAQuietConversation() throws {
        let api = try fixtureAPI()
        defer { api.transport.invalidateAndCancel() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let row = try OCSession(raw: ["id": "root", "time": ["created": 1, "viewed": 5, "idle": 30]])
        let chat = OCThread(client: workspace.client, session: row, profile: "fixture")
        workspace.thread = chat
        chat.loaded = true
        chat.connected = true
        chat.older = "older"
        chat.rows = try [conversationRow("end", "idle", at: 30, ["outcome": "succeeded"])]
        #expect(workspace.isNew(row))
    }

    @Test func terminalFailuresStayUnreadWithoutPromotingRetries() throws {
        let root = try OCSession(raw: ["id": "root", "time": ["created": 1, "viewed": 5, "idle": 30]])
        let retry = try conversationRow("retry", "assistant", at: 10, ["retry": ["attempt": 1]])
        let error = try conversationRow("error", "assistant", at: 20, ["error": ["message": "Could not continue."]])
        let failed = try conversationRow("failed", "idle", at: 30, ["outcome": "failed"])
        #expect(OCNewReply.delivered(in: [retry, error]).isEmpty)
        #expect(OCUnreadDivider.boundary(session: root, messages: [retry, error, failed]) == "error")
        #expect(OCUnreadDivider.boundary(session: root, messages: [retry, failed]) == "failed")
    }

    private func conversationRow(_ id: String, _ type: String, at: Int, _ fields: OCValue = [:]) throws -> OCMessage {
        var raw = fields
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        raw["time"] = ["created": .number(Decimal(at))]
        return try OCMessage(raw: raw)
    }

    private func fixtureAPI() throws -> OCAPI {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [OCTaskWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://tasks.invalid")), token: "fixture",
                         transport: URLSession(configuration: transport))
    }
}
