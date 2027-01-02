#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
@Suite struct OCDiffLineNumbersTests {
    /// The row as the Changes page draws it: numbers, then code, on one baseline.
    private func height(old: Int?, new: Int?, size: CGFloat = 13) -> CGFloat {
        let host = NSHostingView(rootView: HStack(alignment: .firstTextBaseline, spacing: 6) {
            OCDiffLineNumbers(old: old, new: new, column: 24).font(.system(size: size * 0.84, design: .monospaced))
            Text("return (").font(.system(size: size, design: .monospaced))
        }.fixedSize())
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test(arguments: [9, 13, 28] as [CGFloat])
    func addedRemovedAndUnchangedLinesAreEquallyTall(size: CGFloat) {
        let unchanged = height(old: 2, new: 9, size: size)
        #expect(unchanged > 0)
        #expect(height(old: nil, new: 2, size: size) == unchanged, "An added line")
        #expect(height(old: 2, new: nil, size: size) == unchanged, "A removed line")
    }
}
#endif
