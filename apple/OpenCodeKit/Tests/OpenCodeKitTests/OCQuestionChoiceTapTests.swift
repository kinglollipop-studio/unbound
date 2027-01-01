#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Every visible choice and the shared preview must take the first physical tap at the unfolded iPhone size.
@MainActor @Suite(.serialized)
struct OCQuestionChoiceTapTests {
    @Test func everyChoiceTakesTheFirstTapAtUnfoldedIPhoneSize() async throws {
        let size = CGSize(width: 951, height: 669)
        let probe = Probe()
        let picture = try picture()
        let host = NSHostingView(rootView: QuestionTapCard(picture: picture, probe: probe)
            .frame(width: size.width, height: size.height)
            .environment(\.accessibilityEnabled, true)
            .environment(\.duetPalette, .light)
            .environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }

        func settle(_ name: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            Issue.record("The question card did not settle \(name).")
        }
        func scroll(to target: String) async throws {
            probe.scrollTarget = target
            var previous: CGRect?
            try await settle("scrolled \(target)") {
                guard let frame = probe.frames[target] else { return false }
                let visible = CGRect(x: 0, y: 60, width: size.width, height: size.height - 170)
                guard visible.insetBy(dx: 10, dy: 10).contains(CGPoint(x: frame.midX, y: frame.midY)) else {
                    previous = nil
                    return false
                }
                defer { previous = frame }
                guard let previous, previous == frame else { return false }
                return true
            }
        }
        func tap(_ point: CGPoint, expected: String, at name: String) async throws {
            let local = host.isFlipped ? point : CGPoint(x: point.x, y: size.height - point.y)
            let windowPoint = host.convert(local, to: nil)
            #expect(host.bounds.contains(local))
            probe.actions.removeAll()
            let events: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp]
            for (index, kind) in events.enumerated() {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: windowPoint, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: index + 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
            #expect(probe.actions == [expected], "\(name) at \(point) produced \(probe.actions)")
        }

        try await scroll(to: "preview")
        let preview = try #require(probe.frames["preview"])
        for (name, point) in points(in: preview, kind: .preview) {
            try await tap(point, expected: "preview", at: "preview \(name)")
        }
        for index in 0..<4 {
            let id = "choice-\(index)"
            try await scroll(to: id)
            let row = try #require(probe.frames[id])
            for (name, point) in points(in: row, kind: .row) {
                try await tap(point, expected: id, at: "\(id) \(name)")
            }
        }
    }

    private enum PointKind { case preview, row }
    private func points(in rect: CGRect, kind: PointKind) -> [(String, CGPoint)] {
        switch kind {
        case .preview:
            return [
                ("picture center", CGPoint(x: rect.midX, y: rect.minY + 90)),
                ("picture right", CGPoint(x: rect.maxX - 40, y: rect.minY + 150)),
                ("footer", CGPoint(x: rect.minX + 90, y: rect.maxY - 22)),
            ]
        case .row:
            return [
                ("left", CGPoint(x: rect.minX + 22, y: rect.minY + rect.height * 0.3)),
                ("center", CGPoint(x: rect.midX, y: rect.midY)),
                ("right", CGPoint(x: rect.maxX - 28, y: rect.midY)),
                ("bottom", CGPoint(x: rect.midX, y: rect.maxY - 12)),
            ]
        }
    }

    private func picture() throws -> CGImage {
        let width = 480, height = 300
        var rgba = [UInt8]()
        rgba.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for _ in 0..<width {
                rgba.append(contentsOf: y < height / 2 ? [240, 184, 93, 255] : [242, 245, 246, 255])
            }
        }
        let data = try #require(CGDataProvider(data: Data(rgba) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Observable
    fileprivate final class Probe {
        @ObservationIgnored var frames: [String: CGRect] = [:]
        @ObservationIgnored var actions: [String] = []
        var scrollTarget: String?
    }

    private struct QuestionTapCard: View {
        let picture: CGImage
        let probe: Probe
        private static let choices: [(title: String, detail: String)] = [
            ("Keep the proof", "Keep the current proof as the reference for the morning tour and leave the exhibit notes in order."),
            ("Revise the headings", "Revise the headings so visitors can recognize each reading station from the aisle."),
            ("Split the notes", "Split the notes into a short route card and a longer reading sheet."),
            ("Hold for revision", "Hold this edition until the rehearsal is complete and record which captions need a second reader."),
        ]

        var body: some View {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Which approach should the Juniper Library use for the next exhibit rehearsal?")
                            .font(.title3.weight(.semibold))
                        OCDecisionChoiceStack(showsPreview: true, wide: true) {
                            measured("preview", OCDecisionPreviewButton(picture: .image(picture), label: nil,
                                position: nil, count: 1, open: { probe.actions.append("preview") }, step: { _ in }))
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(Self.choices.enumerated()), id: \.offset) { index, choice in
                                    measured("choice-\(index)", OCChoiceRow(title: choice.title, detail: choice.detail,
                                        recommended: index == 0,
                                        reason: index == 0 ? "It preserves a stable reference for the first rehearsal." : nil,
                                        mark: .round, action: { probe.actions.append("choice-\(index)") }))
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: 60) }
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 110) }
                .onChange(of: probe.scrollTarget) { _, target in
                    guard let target else { return }
                    scroll.scrollTo(target, anchor: .center)
                }
            }
            .coordinateSpace(.named("question-tap"))
        }

        private func measured<Content: View>(_ name: String, _ content: Content) -> some View {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("question-tap")) }
                action: { probe.frames[name] = $0 }
                .id(name)
        }
    }
}
#endif