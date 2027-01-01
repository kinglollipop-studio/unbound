import Testing
@testable import OpenCodeKit

@Test func effortTitlesCapitalizeNamesExceptExtraHigh() {
    #expect(OCEffort.title("xhigh") == "Extra high")
    #expect(OCEffort.title("XHigh") == "Extra high")
    #expect(OCEffort.title("none") == "None")
    #expect(OCEffort.title("minimal") == "Minimal")
    #expect(OCEffort.title("low") == "Low")
    #expect(OCEffort.title("medium") == "Medium")
    #expect(OCEffort.title("high") == "High")
    #expect(OCEffort.title("max") == "Max")
    #expect(OCEffort.title("custom") == "Custom")
}

@Test func effortOrderSortsStandardNamesAndKeepsUnknownListsAsReported() {
    let scrambled = ["xhigh", "low", "max", "none", "high", "minimal", "medium"]
    #expect(OCEffort.ordered(scrambled) == ["none", "minimal", "low", "medium", "high", "xhigh", "max"])
    #expect(OCEffort.ordered(["high", "low", "xhigh"]) == ["low", "high", "xhigh"])
    #expect(OCEffort.ordered([]) == [])
    #expect(OCEffort.ordered(["high", "turbo", "low"]) == ["high", "turbo", "low"])
    #expect(OCEffort.ordered(["fast", "balanced", "deep"]) == ["fast", "balanced", "deep"])
}
