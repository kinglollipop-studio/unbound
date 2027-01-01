import Foundation
import Testing
@testable import OpenCodeKit

struct OCChannelTests {
    @Test func sidebarAnnouncesUnreadAlongsideThePendingConversationCount() {
        let status = OCSidebarAttention(count: 2, unread: true)
        #expect(status.showsDiamond && status.unread)
        #expect(status.accessibilityValue(working: true) == "2 need you, Unread work")
        #expect(OCSidebarAttention(count: 0, unread: true).accessibilityValue(working: false) == "Unread work")
        #expect(OCSidebarAttention(count: 1, unread: false).accessibilityValue(working: false) == "1 needs you")
    }

    @Test func sidebarPulseOnlyFollowsLiveArrivalWhileVisibleAndRespectsReduceMotion() {
        var pulse = OCSidebarAttentionPulse()
        let initial = pulse.arrive(["existing"], visible: true, reduceMotion: false)
        let arrival = pulse.arrive(["existing", "second"], visible: true, reduceMotion: false)
        let repeated = pulse.arrive(["existing", "second"], visible: true, reduceMotion: false)
        let resolved = pulse.arrive(["second"], visible: true, reduceMotion: false)
        let reduced = pulse.arrive(["second", "third"], visible: true, reduceMotion: true)
        let hidden = pulse.arrive(["second", "third", "fourth"], visible: false, reduceMotion: false)
        let reopened = pulse.arrive(["second", "third", "fourth"], visible: true, reduceMotion: false)
        let disconnected = pulse.arrive([], visible: false, reduceMotion: false)
        let reconnected = pulse.arrive(["second", "third", "fourth"], visible: true, reduceMotion: false)
        #expect(!initial && arrival && !repeated && !resolved)
        #expect(!reduced && !hidden && !reopened && !disconnected && !reconnected)
    }

    private func row(_ id: String, _ look: OCSidebarPresentation? = nil, parent: String? = nil,
                     forkOf: String? = nil, external: Bool = false) throws -> OCSession {
        let directory = external ? "/work/Projects-old" : "/work/Projects/project"
        var value: OCValue = ["id":.string(id),"title":.string(id),"location":["directory":.string(directory)]]
        if let look { value["metadata"] = look.metadata(merging:["other":["flag":true]]) }
        if let parent { value["parentID"] = .string(parent) }
        if let forkOf {
            value["fork"] = ["sessionID": .string(forkOf), "boundary": ["type": "through", "messageID": "msg_first"]]
        }
        return try OCSession(raw:value)
    }

    @Test func markedChannelsRetainTheirOrderAndDoNotIncludeChildren() throws {
        let style = OCSidebarPresentation(icon:"sparkles",color:"blue",primary:true)
        let main = try row("main", style)
        let child = try row("child",style,parent:main.id)
        let a = try row("assistant",.init(icon:"waveform",color:"teal",pinned:true,order:1))
        let b = try row("research",.init(pinned:true,order:2))
        let externalChannel = try row("external channel",.init(),external:true)
        let native = try row("scratch conversation")
        let other = try row("separate",external:true)
        #expect(!child.appearance.primary)
        let sessions = [other,child,b,native,externalChannel,main,a]
        let groups = OCSidebarSections(sessions)
        #expect(groups.primary?.sidebarTitle == "Everything")
        #expect(groups.channels == [a,b,externalChannel])
        #expect(groups.others == [other,native])
        let subset = OCSidebarSections(sessions,search:"ResearCH")
        #expect(subset.channels == [b] && subset.primary == nil && subset.others.isEmpty)
        let nativeMatch = OCSidebarSections(sessions,search:"  ScrATCH  ")
        #expect(nativeMatch.others == [native] && nativeMatch.channels.isEmpty && nativeMatch.primary == nil)
        let change = OCSidebarPresentation(icon:"pencil",color:"red",pinned:true,order:2)
        let changed = change.metadata(merging:b.raw["metadata"])
        #expect(changed["other"]["flag"].bool == true)
        #expect(changed["unbound"] == .null)
        #expect(changed["unbound.sidebar"]["icon"].string == "pencil")
    }

    @Test func channelsKeepTheirOrderWhateverOrderTheyArriveIn() throws {
        // Pinned first, then the chosen place, then the newest, then the ID.
        let expected = try (0..<48).map { index in
            let place = OCSidebarPresentation(pinned: index < 12, order: index % 12 / 4)
            var raw = try row(String(format: "channel %02d", index), place).raw
            let created = 1_000 - index % 4 / 2
            raw["time"] = ["created": .number(Decimal(created)), "updated": .number(Decimal(index * 7 % 48))]
            return try OCSession(raw: raw)
        }.sorted {
            let a = $0.appearance, b = $1.appearance
            if a.pinned != b.pinned { return a.pinned }
            if a.order != b.order { return a.order < b.order }
            let left = $0.createdAt ?? .distantPast, right = $1.createdAt ?? .distantPast
            return left != right ? left > right : $0.id < $1.id
        }
        #expect(expected.first?.id == "channel 00" && expected.prefix(12).allSatisfy(\.appearance.pinned))
        for step in [1, 5, 11, 47] {
            let arrived = (0..<48).map { expected[$0 * step % 48] }
            #expect(OCSidebarSections(arrived).channels.map(\.id) == expected.map(\.id))
        }
        #expect(OCSidebarSections(expected.reversed()).channels.map(\.id) == expected.map(\.id))
    }

    @Test func archiveSearchClearsWhenTheSidebarReturnsToChannels() throws {
        let channel = try row("Release check", .init())
        let search = "Archived worker"
        #expect(OCChannelSidebar.searchAfterArchiveChange(search, from: true, to: true) == search)

        let returned = OCChannelSidebar.searchAfterArchiveChange(search, from: true, to: false)
        #expect(returned.isEmpty)
        #expect(OCSidebarSections([channel], search: returned).channels == [channel])
    }

    @Test func sidebarSectionFollowsOnlyTheChosenRootAndPreservesOtherMetadata() throws {
        var placement = OCSidebarPresentation(icon: "folder", color: "orange")
        placement.project = true
        let project = try row("project", placement)
        #expect(project.appearance.project == true)
        let sibling = try row("channel", .init())
        #expect(sibling.directory == project.directory && sibling.appearance.project == nil)
        let child = try row("child", placement, parent: project.id)
        let fork = try row("fork", placement, forkOf: project.id)
        #expect(child.appearance.project == nil && fork.appearance.project == nil)
        placement.project = false
        let prior: OCValue = ["unbound.sidebar": ["extra": 3], "unbound.artifactPins": ["published:art_test"]]
        let updated = placement.metadata(merging: prior)
        #expect(updated["unbound.sidebar"]["project"].bool == false)
        #expect(updated["unbound.sidebar"]["extra"].int == 3)
        #expect(updated["unbound.artifactPins"] == prior["unbound.artifactPins"])
    }

    @Test func forkMetadataDoesNotCreateAChannel() throws {
        let style = OCSidebarPresentation(icon:"sparkles",color:"blue",primary:true,pinned:true)
        let main = try row("main",style)
        let fork = try row("Main fork",style,forkOf:main.id)
        let customized = try row("My fork",.init(icon:"pencil",color:"red"),forkOf:main.id)
        let groups = OCSidebarSections([fork,customized,main])
        #expect(groups.primary == main && groups.channels.isEmpty && groups.others == [fork,customized])
        #expect(fork.sidebarTitle == "Main fork")
        #expect(!fork.appearance.primary && !fork.appearance.pinned)
        #expect(customized.appearance.icon == "pencil" && customized.appearance.color == "red")
    }

    @Test func aPlainServerShowsItsRootSessionsInServerOrder() throws {
        let root = try row("native")
        let fork = try row("fork",forkOf:root.id)
        let child = try row("child",parent:root.id)
        let outside = try row("outside",external:true)
        let sessions = [outside,child,fork,root]
        let groups = OCSidebarSections(sessions)
        #expect(groups.primary == nil && groups.channels == [outside,fork,root] && groups.others.isEmpty)
        let search = OCSidebarSections(sessions,search:"Projects-old")
        #expect(search.channels == [outside] && search.others.isEmpty)
    }

    @Test func stockProjectPlacementHonorsRepositoryIdentityAndManualOverrides() throws {
        func placed(_ session: OCSession) throws -> OCSession {
            var raw = session.raw
            raw["projectID"] = "repo"
            return try OCSession(raw: raw)
        }
        let native = try placed(row("stock"))
        let fork = try placed(row("fork", forkOf: native.id))
        let child = try placed(row("work", parent: native.id))
        let home = try placed(row("home", .init(primary: true)))
        var channel = OCSidebarPresentation()
        channel.project = false
        let explicit = try placed(row("manual", channel))
        let catalog: Set<String> = ["repo"]
        #expect(!native.isSidebarChannel && native.belongsInProjects(catalog: catalog))
        #expect(!native.belongsInProjects(catalog: []))
        #expect(![fork, child, home, explicit].contains { $0.belongsInProjects(catalog: catalog) })
        #expect(OCSidebarSections([home, native]).others == [native])
    }

    @Test func allProjectsIncludesNativeRootsAlongsideUnboundChannels() throws {
        var raw = try row("native").raw
        raw["projectID"] = "repo"
        let native = try OCSession(raw: raw)
        let channel = try row("channel", .init())
        var look = OCSidebarPresentation(pinned: true)
        look.project = true
        let pinned = try row("pinned", look)
        let child = try row("worker", look, parent: native.id)
        let sessions = [native, channel, pinned, child]

        #expect(OCSidebarSections(sessions).others == [native])
        #expect(OCSidebarSections.projects(in: sessions, catalog: ["repo"]) == [pinned, native])
        #expect(OCSidebarSections.projects(in: [native, channel], catalog: ["repo"]) == [native])
    }

    @Test func aDescriptionIsStoredTrimmedAndClearedWhenEmpty() throws {
        var look = OCSidebarPresentation(icon: "globe", color: "orange")
        look.about = "  Quotes and permits \n"
        let session = try row("site", look)
        #expect(session.raw["metadata"][OCSidebarPresentation.key]["description"].string == "Quotes and permits")
        #expect(session.appearance.about == "Quotes and permits")
        #expect(OCSidebarSections([session], search: "permits").channels == [session])

        look.about = "  "
        let cleared = look.metadata(merging: session.raw["metadata"])
        #expect(cleared[OCSidebarPresentation.key].object["description"] == nil)
        #expect(cleared["other"]["flag"].bool == true)
        #expect(try row("plain").appearance.about.isEmpty)
    }

    @Test func aTaskDoesNotInheritItsChannelsDescription() throws {
        var look = OCSidebarPresentation(icon: "globe")
        look.about = "Quotes and permits"
        #expect(try row("task", look, parent: "site").appearance.about.isEmpty)
    }

    @Test func onlyRecognizedPresentationMetadataMarksAChannel() throws {
        let session = try row("native")
        var valid = session.raw
        valid["metadata"] = [OCSidebarPresentation.key: ["pinned": false]]
        let channel = try OCSession(raw:valid)
        #expect(channel.isSidebarChannel)
        let invalid: [OCValue] = [true, [:], ["pluginField": true], ["primary": "true", "order": "1"]]
        for marker in invalid {
            var raw = session.raw
            raw["metadata"] = [OCSidebarPresentation.key: marker]
            #expect(try !OCSession(raw:raw).isSidebarChannel)
        }
    }

    @Test func explicitAgentSelectionsOnly() throws {
        var draft = OCDraftFile(text:"Address mail to hello@example.com. Quoted @explore")
        #expect(draft.mentionsInText == nil)
        draft.insert("@general ")
        #expect(draft.mentionsInText == ["general"])
        #expect(draft.text.hasPrefix("@general Address"))
        let roundtrip = try JSONDecoder().decode(OCDraftFile.self,from:JSONEncoder().encode(draft))
        #expect(roundtrip.mentionsInText == ["general"])
        draft.text = "Remove the mention, keep @explore as text"
        #expect(draft.mentionsInText == nil)
        draft.text = "/rev"
        draft.insert("/review")
        #expect(draft.text == "/review ")
    }

    @Test func stockChatsCannotAcquireChannelMetadataByReordering() throws {
        let first = try row("stock-a")
        let second = try row("stock-b")
        let rows = OCSidebarSections([first, second]).channels
        let moved = OCSidebarOrder.moving(first.id, before: nil, in: rows)
        #expect(!rows.contains(where: OCSidebarOrder.canArrange))
        #expect(OCSidebarOrder.changes(moved, moved: first.id).isEmpty)
    }

    @Test func oneStepStaysWithinThePinGroup() throws {
        let pinned = try row("pinned", .init(pinned: true, order: 1024))
        let first = try row("first", .init(order: 1024))
        let second = try row("second", .init(order: 2048))
        let rows = [pinned, first, second]
        #expect(OCSidebarOrder.neighbor(of: pinned, by: 1, in: rows) == nil)
        #expect(OCSidebarOrder.neighbor(of: first, by: -1, in: rows) == nil)
        #expect(OCSidebarOrder.neighbor(of: first, by: 1, in: rows) == second)
        #expect(OCSidebarOrder.neighbor(of: second, by: -1, in: rows) == first)
    }

    @Test func aMovedChannelKeepsItsPlaceAndPinnedOnesStayOnTop() throws {
        func order(_ rows: [OCSession], _ id: String, before next: String?) throws -> (shown: [String], saved: [String], writes: Int) {
            let moved = OCSidebarOrder.moving(id, before: next, in: rows)
            let changes = OCSidebarOrder.changes(moved, moved: id)
            let saved = try rows.map { item in
                var look = item.appearance
                look.order = changes[item.id] ?? look.order
                return try row(item.id, look)
            }
            return (moved.map(\.id), OCSidebarSections(saved).channels.map(\.id), changes.count)
        }
        let fresh = OCSidebarSections(try ["a", "b", "c", "d"].map { try row($0, .init()) }).channels
        let first = try order(fresh, "d", before: "b")
        #expect(first.shown == ["a", "d", "b", "c"] && first.saved == first.shown && first.writes == 4)

        let ordered = try [("p", true, 1024), ("q", true, 2048), ("a", false, 1024), ("b", false, 2048), ("c", false, 3072)]
            .map { try row($0.0, .init(pinned: $0.1, order: $0.2)) }
        for (id, next, result) in [("c", "a", ["p", "q", "c", "a", "b"]), ("a", "c", ["p", "q", "b", "a", "c"]),
                                   ("a", nil, ["p", "q", "b", "c", "a"]), ("q", "p", ["q", "p", "a", "b", "c"]),
                                   // Dropped among the pinned ones, it becomes the first of its own.
                                   ("c", "p", ["p", "q", "c", "a", "b"])] as [(String, String?, [String])] {
            let move = try order(ordered, id, before: next)
            #expect(move.shown == result && move.saved == result && move.writes == 1, "\(id)")
        }
        #expect(try order(ordered, "a", before: "b").writes == 0)
        #expect(OCSidebarOrder.show(ordered, as: ["c", "a", "b"]).map(\.id) == ["p", "q", "c", "a", "b"])

        let tight = try [("a", 1), ("b", 2), ("c", 3)].map { try row($0.0, .init(order: $0.1)) }
        let squeezed = try order(tight, "c", before: "b")
        #expect(squeezed.saved == ["a", "c", "b"])
    }

    @Test func pinningJoinsTheEndOfTheOtherRows() {
        let rows = [OCSidebarPresentation(pinned: true, order: 4), .init(pinned: true, order: 9), .init(order: 30)]
        let pinned = OCSidebarPresentation(icon: "globe", order: 2).togglingPin(among: rows)
        #expect(pinned.pinned && pinned.order == 10 && pinned.icon == "globe")
        let unpinned = pinned.togglingPin(among: rows)
        #expect(!unpinned.pinned && unpinned.order == 31)
        #expect(OCSidebarPresentation().togglingPin(among: []).order == 1)
    }
}
