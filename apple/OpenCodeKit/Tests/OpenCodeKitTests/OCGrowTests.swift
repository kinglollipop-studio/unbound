import CoreGraphics
import Testing
@testable import OpenCodeKit

struct OCGrowTests {
    private let page = CGRect(x: 0, y: 60, width: 400, height: 800)

    @Test func startsExactlyOverTheRow() throws {
        let place = try #require(OCGrowTransition.Place(row: .init(x: 20, y: 160, width: 360, height: 72), page: page))
        #expect(place.scale == 0.9)
        #expect(place.offset == .init(width: 20, height: 100))
        #expect(abs(place.height * place.scale - 72) < 0.001)
    }

    @Test func leavesRowsThatAreNotFullyOnScreen() {
        #expect(OCGrowTransition.Place(row: .init(x: 20, y: 20, width: 360, height: 72), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .init(x: 20, y: 830, width: 360, height: 72), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .zero, page: page) == nil)
    }

    @Test @MainActor func slidesWhenTheRowIsNotThere() {
        let place = OCRowFrames().place(of: "gone")
        #expect(place == .edge(of: .zero))
        #expect(!place.fades)
    }
}
