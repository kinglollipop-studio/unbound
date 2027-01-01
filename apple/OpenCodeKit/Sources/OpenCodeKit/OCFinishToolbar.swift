import SwiftUI

/// Finishes the current surface, unlike Back or an editor's Cancel.
struct OCFinishToolbarItem<Content: View>: ToolbarContent {
    @ViewBuilder let content: () -> Content

    private var placement: ToolbarItemPlacement {
        #if os(macOS)
        // AppKit puts a sheet's confirmation at its trailing edge; primaryAction is leading.
        .confirmationAction
        #else
        .topBarTrailing
        #endif
    }

    var body: some ToolbarContent {
        // When things don't fit, let the other tools move into overflow first.
        ToolbarItem(placement: placement, content: content).visibilityPriority(.high)
    }
}
