import Foundation

/// Effort names reported by OpenCode, in ascending order when every name is standard.
enum OCEffort {
    private static let order: [String: Int] = [
        "none": 0, "minimal": 1, "low": 2, "medium": 3, "high": 4, "xhigh": 5, "max": 6
    ]

    static func title(_ name: String) -> String {
        name.lowercased() == "xhigh" ? String(localized: "Extra high") : name.capitalized
    }

    static func ordered(_ names: [String]) -> [String] {
        guard names.allSatisfy({ order[$0] != nil }) else { return names }
        return names.sorted { order[$0, default: 0] < order[$1, default: 0] }
    }
}
