#if os(macOS)
import AppKit
import SwiftUI
import Testing
import WebKit
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCDecisionPreviewLayoutTests {
    enum Screen: CaseIterable, Sendable {
        case phone, foldedDuo, phoneLargeText, foldedDuoLargeText

        var size: CGSize {
            // The iPhone 16e accessibility window and the 1398×2034 folded Duo capture at 3×.
            switch self {
            case .phone, .phoneLargeText: CGSize(width: 390, height: 844)
            case .foldedDuo, .foldedDuoLargeText: CGSize(width: 466, height: 678)
            }
        }

        var largeText: Bool { self == .phoneLargeText || self == .foldedDuoLargeText }
    }

    @Test(arguments: Screen.allCases, [false, true])
    func thePreviewStaysLargeWhileTheChoicesScroll(_ screen: Screen, portrait: Bool) async throws {
        let image = try picture(portrait: portrait)
        let probe = Probe()
        let host = NSHostingView(rootView: PreviewCard(picture: image, largeText: screen.largeText, probe: probe)
            .dynamicTypeSize(screen.largeText ? .accessibility3 : .large).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: screen.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func settle() async throws {
            for _ in 0..<14 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        try await settle()
        let preview = try #require(probe.frames["preview"])
        let first = try #require(probe.frames["choice-0"])
        #expect((240...280).contains(preview.height))
        #expect(preview.width == first.width)
        #expect(preview.minY >= Probe.header - 1)
        if screen.largeText {
            #expect(first.minY + 44 <= screen.size.height - Probe.composer)
            #expect(first.height >= 96, "The accessibility fixture must actually grow the first choice.")
        } else {
            #expect(first.maxY <= screen.size.height - Probe.composer)
        }

        probe.obstruction = Probe.keyboard
        try await settle()
        probe.showsTail = true
        try await settle()
        let last = try #require(probe.frames["choice-2"])
        let other = try #require(probe.frames["other"])
        let next = try #require(probe.frames["next"])
        #expect(last.minY >= Probe.header - 1)
        #expect(other.maxY <= screen.size.height - Probe.keyboard + 1)
        #expect(next.maxY <= screen.size.height - Probe.keyboard + 1)
        #expect(probe.frames["preview"]?.height == preview.height)
        print("Hosted \(screen), \(portrait ? "portrait" : "landscape"): preview \(preview.size), "
              + "first choice ends at \(first.maxY); scrolled last controls end at \(other.maxY), \(next.maxY), "
              + "keyboard edge \(screen.size.height - Probe.keyboard)")
    }

    @Test func aPortraitShowsItsTopAcrossTheStageAndALandscapeIsFitted() throws {
        let portrait = try picture(portrait: true)
        let landscape = try picture(portrait: false)
        for (source, crop) in [(portrait, true), (landscape, true), (portrait, false)] {
            let view = OCDecisionPreviewRaster(
                image: Image(decorative: source, scale: 1),
                size: CGSize(width: source.width, height: source.height), cropsPortrait: crop
            )
            .frame(width: 336, height: 208)
            .background(Color.black)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let result = try #require(renderer.cgImage)
            let top = try dominant(result, x: 8, y: 25)
            let bottom = try dominant(result, x: 8, y: 182)
            if source.width < source.height, crop {
                #expect(top == .red && bottom == .red)
            } else if source.width > source.height {
                #expect(try dominant(result, x: 8, y: 2) == .black)
                #expect(top == .red && bottom == .blue)
            } else {
                #expect(top == .black && bottom == .black)
            }
        }
    }

    @Test func aTallHTMLMockupUsesItsCanvasRatherThanTheWebViewBounds() async throws {
        let html = Data("""
        <style>body{margin:0}main{margin:auto;width:300px;height:600px;background:#ff0000}
        section{position:absolute;top:300px;width:300px;height:300px;background:#0000ff}</style>
        <main><section></section></main>
        """.utf8)
        let (loaded, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let artifact = OCArtifactPage(path: "index.html", html: html, read: { _ in Data() },
                                      onReady: { _ in _ = continuation.yield(true) },
                                      onFailure: { _ = continuation.yield(false) })
        let coordinator = artifact.makeCoordinator()
        let web = artifact.makeWebView(coordinator)
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 336, height: 208),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFrontRegardless()
        defer {
            coordinator.end(web)
            continuation.finish()
            window.close()
        }
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { continuation.finish() }
        }
        defer { timeout.cancel() }
        var events = loaded.makeAsyncIterator()
        try #require(await events.next() == true)
        // WebKit finishes navigating before the view has painted.
        try await Task.sleep(for: .milliseconds(700))
        let canvas = try #require(await OCArtifactPicture.fullPage(web))
        #expect(canvas.height > canvas.width)
        let canvasTop = try dominant(canvas, x: canvas.width / 2, y: canvas.height / 8)
        let canvasBottom = try dominant(canvas, x: canvas.width / 2, y: canvas.height * 7 / 8)
        #expect(canvasTop == .red)
        #expect(canvasBottom == .blue)
        let view = OCDecisionPreviewRaster(
            image: Image(decorative: canvas, scale: 1),
            size: CGSize(width: canvas.width, height: canvas.height), cropsPortrait: true
        ).frame(width: 336, height: 208).background(Color.black)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let top = try dominant(image, x: 36, y: 35)
        let bottom = try dominant(image, x: 300, y: 174)
        #expect(top == .red)
        #expect(bottom == .red)
    }

    private func picture(portrait: Bool) throws -> CGImage {
        let width = portrait ? 260 : 520, height = portrait ? 520 : 260
        var rgba = [UInt8]()
        rgba.reserveCapacity(width * height * 4)
        for y in 0..<height {
            let top = y < height / 2
            for _ in 0..<width { rgba.append(contentsOf: [top ? 255 : 0, 0, top ? 0 : 255, 255]) }
        }
        let data = try #require(CGDataProvider(data: Data(rgba) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                   provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private enum Ink { case red, blue, black, other }

    private func dominant(_ image: CGImage, x: Int, y: Int) throws -> Ink {
        let pixel = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try #require(drawn)
        if bytes[0] > 180, bytes[1] < 40, bytes[2] < 40 { return .red }
        if bytes[2] > 180, bytes[0] < 40, bytes[1] < 40 { return .blue }
        if bytes.prefix(3).allSatisfy({ $0 < 40 }), bytes[3] > 180 { return .black }
        return .other
    }

    @Observable
    fileprivate final class Probe {
        static let header: CGFloat = 94
        static let composer: CGFloat = 140
        static let keyboard: CGFloat = 335
        var obstruction = Probe.composer
        var showsTail = false
        @ObservationIgnored var frames: [String: CGRect] = [:]
    }

    private struct PreviewCard: View {
        let picture: CGImage
        let largeText: Bool
        let probe: Probe

        var body: some View {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        // AppKit hosting does not scale these fonts like an iPhone. Exercise the extra
                        // vertical room explicitly as well as setting the Dynamic Type environment.
                        Text("Which layout should we use?")
                            .font(largeText ? .system(size: 32, weight: .semibold) : .title3.weight(.semibold))
                        OCDecisionChoiceStack(showsPreview: true, wide: false) {
                            measured("preview", OCDecisionPreviewButton(picture: .image(picture), label: "Mockup A",
                                                                          position: 1, count: 3, open: {}, step: { _ in }))
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(0..<3) { index in
                                    measured("choice-\(index)", OCChoiceRow(title: "Mockup \(index + 1)",
                                                detail: largeText && index == 0
                                                    ? String(repeating: "Show a clear next step while leaving room for the full explanation. ", count: 3)
                                                    : "Show a clear next step.", recommended: index == 0,
                                                reason: "It leaves space to read.", mark: .round, action: {}))
                                }
                                measured("other", Button("Something else") {}.frame(minHeight: 46))
                            }
                        }
                        measured("next", OCNavButton(title: "Next", action: {})).id("end")
                    }
                    .padding(16)
                }
                .onChange(of: probe.showsTail) { _, show in if show { scroll.scrollTo("end", anchor: .bottom) } }
                .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: Probe.header) }
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: probe.obstruction) }
            }
            .coordinateSpace(.named("decision-layout"))
        }

        func measured(_ name: String, _ view: some View) -> some View {
            view.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("decision-layout")) }
                action: { probe.frames[name] = $0 }
        }
    }
}
#endif
