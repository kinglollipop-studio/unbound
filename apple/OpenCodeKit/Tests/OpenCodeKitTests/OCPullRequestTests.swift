import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

struct OCPullRequestTests {
    private func pull(_ number: Int, _ repository: String = "example/learning") throws -> OCPullRequest {
        try #require(URL(string: "https://github.com/\(repository)/pull/\(number)").flatMap { OCPullRequest($0) })
    }

    private func links(_ text: String) -> [(id: String, label: String)] {
        OCPullRequest.pieces(OCTranscriptBlock.styled(text)).compactMap {
            if case .link(let request, let label) = $0 { (request.id, String(label.characters)) } else { nil }
        }
    }

    @Test func aLinkKeepsItsWordsAndABareAddressBecomesItsNumber() {
        let text = "Opened [the note, **draft PR 225**](https://github.com/Example/learning/pull/225), then https://github.com/example/learning/pull/226."
        let found = links(text)
        #expect(found.map(\.id) == ["example/learning/225", "example/learning/226"])
        #expect(found.map(\.label) == ["the note, draft PR 225", "PR 226"])
        let all = OCPullRequest.pieces(OCTranscriptBlock.styled(text)).map { piece in
            switch piece {
            case .words(let words), .link(_, let words): String(words.characters)
            }
        }
        #expect(all.joined() == "Opened the note, draft PR 225, then PR 226.")
    }

    @Test(arguments: [
        "`https://github.com/example/learning/pull/1`", "http://github.com/example/learning/pull/4",
        "https://github.com.bad.example/example/learning/pull/5", "https://github.com@bad.example/example/learning/pull/6",
        "https://github.com/example/learning/issues/7", "https://github.com/example/learning/pull/8/files",
        "https://github.com/example/learning/pull/9a", "https://github.com/example/../pull/9", "No link here."
    ])
    func otherAddressesStayAsTheyAre(_ text: String) {
        #expect(links(text).isEmpty)
    }

    @Test func theStatusShowsWhatMattersMost() {
        func status(_ state: String, _ draft: Bool, _ checks: String?) -> OCPullStatus? { .init(state: state, draft: draft, checks: checks) }
        #expect(status("OPEN", true, nil) == .draft)
        #expect(status("OPEN", true, "PENDING") == .draft)
        #expect(status("OPEN", true, "FAILURE") == .failed)
        #expect(status("OPEN", false, "ERROR") == .failed)
        #expect(status("OPEN", false, "PENDING") == .running)
        #expect(status("OPEN", false, "SUCCESS") == .open)
        #expect(status("OPEN", false, nil) == .open)
        #expect(status("MERGED", false, "FAILURE") == .merged)
        #expect(status("CLOSED", true, "FAILURE") == .closed)
        #expect(status("LATER", false, nil) == nil)
    }

    @Test func oneAnswerCoversAllAndLeavesOutWhatCannotBeOpened() throws {
        let asked = try [pull(1), pull(2, "example/private"), pull(3)]
        #expect(OCGitHub.query([asked[0]]) ==
            #"query{p0:repository(owner:"example",name:"learning"){pullRequest(number:1){state isDraft statusCheckRollup{state}}}}"#)
        let found = try OCGitHub.pullRequests(asked, in: """
        {"data":{"p0":{"pullRequest":{"state":"OPEN","isDraft":true,"statusCheckRollup":null}},"p1":null,\
        "p2":{"pullRequest":{"state":"MERGED","isDraft":false,"statusCheckRollup":{"state":"SUCCESS"}}}},\
        "errors":[{"type":"NOT_FOUND"}]}
        """)
        #expect(found == ["example/learning/1": .draft, "example/learning/3": .merged])
        #expect(throws: (any Error).self) { try OCGitHub.pullRequests(asked, in: "") }
        #expect(throws: (any Error).self) { try OCGitHub.pullRequests(asked, in: #"{"message":"Bad credentials"}"#) }
    }

    @Test @MainActor func readsTogetherWhileOnScreenAndStopsAfterwards() async throws {
        let store = OCPullRequests()
        var asked: [[Int]] = []
        store.read = { requests in
            asked.append(requests.map(\.number))
            return Dictionary(uniqueKeysWithValues: requests.map { ($0.id, .open) })
        }
        let (one, two) = try (pull(1), pull(2))
        let first = Task { await store.watch([one]) }
        let second = Task { await store.watch([two, one]) }
        for _ in 0..<100 where store.statuses.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.statuses == [one.id: .open, two.id: .open])
        #expect(asked == [[1, 2]])
        first.cancel()
        second.cancel()
        await first.value
        await second.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(asked.count == 1)
    }

    @Test @MainActor func aFailedReadKeepsTheLastStatus() async throws {
        let store = OCPullRequests()
        var reads = 0
        store.read = { requests in
            reads += 1
            if reads > 1 { throw OCError("fixture") }
            return [requests[0].id: .draft]
        }
        let one = try pull(1)
        let first = Task { await store.watch([one]) }
        for _ in 0..<100 where reads == 0 { try await Task.sleep(for: .milliseconds(20)) }
        first.cancel()
        await first.value
        let two = try pull(2)
        let next = Task { await store.watch([one, two]) }
        for _ in 0..<100 where reads == 1 { try await Task.sleep(for: .milliseconds(20)) }
        next.cancel()
        await next.value
        #expect(reads == 2)
        #expect(store.statuses == [one.id: .draft])
    }

    @Test @MainActor func aLinkThatOnlyPassesByIsNotRead() async throws {
        let store = OCPullRequests()
        var reads = 0
        store.read = { _ in reads += 1; return [:] }
        let one = try pull(1)
        let passing = Task { await store.watch([one]) }
        try await Task.sleep(for: .milliseconds(20))
        passing.cancel()
        await passing.value
        try await Task.sleep(for: .milliseconds(400))
        #expect(reads == 0)
    }

    @Test @MainActor func anotherServerEndsTheReadUnderWay() async throws {
        let store = OCPullRequests()
        var reads = 0, cancelled = false
        store.read = { requests in
            reads += 1
            do { try await Task.sleep(for: .seconds(20)) } catch { cancelled = true; throw error }
            return [requests[0].id: .open]
        }
        let one = try pull(1)
        let watching = Task { await store.watch([one]) }
        for _ in 0..<100 where reads == 0 { try await Task.sleep(for: .milliseconds(20)) }
        store.stop()
        for _ in 0..<100 where !cancelled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(cancelled)
        // A view that is still going away can't start it again.
        await store.watch([one])
        try await Task.sleep(for: .milliseconds(400))
        #expect(reads == 1 && store.statuses.isEmpty)
        watching.cancel()
        await watching.value
    }

    @Test func closedAndFailedStatusStayReadableInEveryDarkTheme() {
        for theme in DuetVisualTheme.allCases {
            let dark = DuetPalette.resolved(for: .dark, theme: theme)
            #expect(dark.nightInk)
            #expect(OCPullStatus.closed.tint(dark).duetResolvedHex() == 0xFF8F84)
            #expect(OCPullStatus.failed.tint(dark).duetResolvedHex() == 0xFF8F84)
            let light = DuetPalette.resolved(for: .light, theme: theme)
            #expect(!light.nightInk)
            #expect(OCPullStatus.closed.tint(light).duetResolvedHex() == 0xB3261E)
            #expect(OCPullStatus.failed.tint(light).duetResolvedHex() == 0xB3261E)
        }
    }
}
