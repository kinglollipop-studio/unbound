import Testing
@testable import OpenCodeKit

struct OCRepositoryCopyMarkTests {
    @MainActor @Test func bookWaitsForVerificationOfTheSameCopy() {
        var book = OCRepositoryCopyMark()
        let states: [OCProjectRepositories.Copy] = [
            .ready(updated: nil), .copying(nil), .copying(0.7), .checking, .ready(updated: nil),
            .ready(updated: nil), .copying(nil), .missing("Copy failed"), .ready(updated: nil),
        ]
        let marks = states.map { book.received($0) }
        #expect(marks == [false, false, false, false, true, false, false, false, false])
    }
}
