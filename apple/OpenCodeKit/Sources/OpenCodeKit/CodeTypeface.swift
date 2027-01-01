import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The same resolved face is used for code samples, Markdown and diffs.
/// A font removed from this device falls back to the system monospace.
enum CodeTypeface: String, CaseIterable {
    case system = "SF Mono"
    case menlo = "Menlo"
    case jetBrains = "JetBrains Mono"
    case courier = "Courier New"

    var postScriptName: String? {
        switch self {
        case .system: nil
        case .menlo: "Menlo-Regular"
        case .jetBrains: "JetBrainsMono-Regular"
        case .courier: "CourierNewPSMT"
        }
    }

    @MainActor static let installed: [Self] = allCases.filter {
        guard let name = $0.postScriptName else { return true }
        #if os(macOS)
        return NSFont(name: name, size: 13) != nil
        #else
        return UIFont(name: name, size: 13) != nil
        #endif
    }

    @MainActor static func resolve(_ raw: String) -> Self {
        installed.first { $0.rawValue == raw } ?? .system
    }

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard let postScriptName else { return .system(size: size, weight: weight, design: .monospaced) }
        return .custom(postScriptName, fixedSize: size).weight(weight)
    }
}
