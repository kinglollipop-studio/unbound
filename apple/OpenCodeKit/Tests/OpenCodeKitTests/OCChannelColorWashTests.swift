import Testing
@testable import OpenCodeKit

struct OCChannelColorWashTests {
    @Test func washOnlyAfterTheSavedColorIsVisibleAndOnlyOnce() {
        var wash = OCColorWashReceipt()
        #expect(wash.take(visible: "teal") == nil)
        wash.saved(from: "purple", to: "purple")
        #expect(wash.take(visible: "purple") == nil)
        wash.saved(from: "purple", to: "teal")
        #expect(wash.take(visible: "teal") == "purple")
        #expect(wash.take(visible: "teal") == nil)
        wash.saved(from: "teal", to: "blue")
        #expect(wash.take(visible: "teal") == nil)
        #expect(wash.take(visible: "blue") == nil)
    }
}
