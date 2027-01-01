import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct OCEntryMetrics: Equatable, Sendable {
    var width: CGFloat = 0
    var height: CGFloat = 0
    var bottomInset: CGFloat = 0

    var visibleHeight: CGFloat { height - bottomInset }
}

/// Scrolls the form within the current safe area, including when the keyboard opens.
struct OCEntryScroll<Content: View>: View {
    var focusedControl: String?
    @ViewBuilder let content: (Bool) -> Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var metrics = OCEntryMetrics()

    var body: some View {
        ScrollViewReader { reader in
            ScrollView { content(compact) }
                .scrollDismissesKeyboard(.interactively)
                .onGeometryChange(for: OCEntryMetrics.self) { proxy in
                    OCEntryMetrics(width: proxy.size.width, height: proxy.size.height,
                                   bottomInset: proxy.safeAreaInsets.bottom)
                } action: { value in
                    metrics = value
                }
                .onChange(of: metrics) { old, new in
                    // Growing the viewport while the keyboard is pulled away must not jump the form back.
                    guard new.width < old.width || new.visibleHeight < old.visibleHeight else { return }
                    reveal(focusedControl, using: reader)
                }
                .onChange(of: focusedControl) { _, control in
                    reveal(control, using: reader)
                }
                .onChange(of: typeSize) { _, _ in
                    reveal(focusedControl, using: reader)
                }
                #if os(iOS)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    // The safe area is now the keyboard's final size, not the size at the first focus change.
                    reveal(focusedControl, using: reader)
                }
                #endif
        }
    }

    private var compact: Bool {
        !typeSize.isAccessibilitySize && metrics.width >= 560 && metrics.height < 400
    }

    private func reveal(_ control: String?, using reader: ScrollViewProxy) {
        guard let control else { return }
        reader.scrollTo(control, anchor: .center)
    }
}
