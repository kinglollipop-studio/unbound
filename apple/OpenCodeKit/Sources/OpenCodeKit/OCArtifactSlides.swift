import SwiftUI
import WebKit

/// A deck is one web page with a `<section class="slide">` for each slide, drawn on a 1280 by 720 canvas.
enum OCSlideDeck {
    /// The number of slides, or nil when the page is not a deck.
    static func count(_ html: String) -> Int? {
        let source = html.replacingOccurrences(of: #"(?is)<!--.*?-->|<(script|style)\b.*?</\1>"#, with: "",
                                               options: .regularExpression)
        guard let slide = try? NSRegularExpression(
            pattern: #"<section\b[^>]*\sclass\s*=\s*(["'])(?:[^"']*\s)?slide(?:\s[^"']*)?\1"#,
            options: .caseInsensitive) else { return nil }
        let count = slide.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
        return count > 1 ? count : nil
    }

    /// Shows one slide and fits it to the view. It runs apart from the page's own scripts.
    static let script = #"""
    (() => {
      const slides = [...document.querySelectorAll('section.slide')];
      const style = document.createElement('style');
      style.textContent = `
        html, body { margin: 0 !important; padding: 0 !important; width: 100% !important; max-width: none !important;
          height: 100% !important; overflow: hidden !important; }
        section.slide { position: fixed !important; left: 0 !important; top: 0 !important; margin: 0 !important;
          width: 1280px !important; height: 720px !important; min-width: 0 !important; min-height: 0 !important;
          max-width: none !important; max-height: none !important; box-sizing: border-box !important;
          overflow: hidden !important; transform-origin: 0 0 !important;
          transform: scale(var(--unbound-scale, 1)) !important; visibility: hidden !important; }
        section.slide[data-unbound-current] { visibility: visible !important; }`;
      document.head.append(style);
      const fit = () => document.documentElement.style.setProperty('--unbound-scale', innerWidth / 1280);
      addEventListener('resize', fit);
      fit();
      globalThis.unboundShow = (index) => slides.forEach((slide, place) =>
        slide.toggleAttribute('data-unbound-current', place === index));
      unboundShow(0);
    })();
    """#
}

/// A deck: the slide, the way through it, and every slide in small.
struct OCArtifactSlides: View {
    let path: String
    let html: Data
    let count: Int
    let read: OCArtifactRead
    /// Where the reader was, kept outside so an updated deck opens at the same slide.
    var place = OCPagePlace()
    var answers: OCArtifactAnswers?
    var pageState: OCArtifactPageState?
    var bottomInset: CGFloat = 0
    var onPage: ((String?, Bool) -> Void)? = nil
    var onFailure: (() -> Void)? = nil
    var marks: OCPageMarks?
    var onVisitor: ((String, String) -> Void)?
    var onPlacements: ((OCPageMark, String) -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @State private var slide = 0
    @State private var pictures: [Int: Image] = [:]
    /// The second copy of the deck, once it can be photographed.
    @State private var copy: WKWebView?
    @State private var photographed = false
    @State private var presenting = false
    @State private var height: CGFloat = 0

    private struct SnapshotRun: Hashable {
        let view: ObjectIdentifier?
        let presenting: Bool
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                page
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.border, lineWidth: 1))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(position)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        OCSlideArrows(slide: $slide, count: count)
                        Spacer(minLength: 8)
                        present
                    }
                    VStack(spacing: 12) {
                        OCSlideArrows(slide: $slide, count: count)
                        present
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 220), spacing: 10)], spacing: 10) {
                    ForEach(0..<count, id: \.self) { thumbnail($0) }
                }
            }
            // In a large window the slide grows until it and the buttons under it fill the height.
            .frame(maxWidth: max(860, (height - 108) * 16 / 9))
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .modifier(OCArtifactScroll(place: place))
        .accessibilityIdentifier("artifacts.slides")
        .task(id: SnapshotRun(view: copy.map(ObjectIdentifier.init), presenting: presenting)) {
            guard !presenting, let view = copy else { return }
            let finished = await takePictures(view)
            if finished, !Task.isCancelled {
                photographed = true
                copy = nil
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $presenting) { presenter { presenting = false } }
        #else
        .onChange(of: presenting) {
            guard presenting else { return }
            OCSlidePresentation.start { close in presenter(close) } ended: { presenting = false }
        }
        .onDisappear { if presenting { OCSlidePresentation.stop() } }
        #endif
    }

    private var present: some View {
        Button { presenting = true } label: {
            Label("Present", systemImage: "play")
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.primaryButtonForeground)
                .lineLimit(1)
                .padding(.horizontal, 18).frame(minHeight: 44)
                .background(palette.primaryButtonBackground, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("artifacts.slides.present")
    }

    private var position: String { "Slide \(slide + 1) of \(count)" }

    /// The small pictures are taken from a second copy of the deck, which sits behind the slide until they are done.
    private var page: some View {
        ZStack {
            if !photographed {
                OCArtifactPage(path: path, html: html, read: read, slide: 0,
                               onReady: { if !photographed { copy = $0 } },
                               onFailure: {
                                   // The numbered thumbnails still work without the second web view.
                                   photographed = true
                                   copy = nil
                               })
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            OCArtifactPage(path: path, html: html, read: read, slide: slide,
                           onReady: { view in onPage?(view.url.flatMap { OCArtifactSandbox.path($0, entry: path) }, false) },
                           onFailure: pageFailed,
                           onNavigating: onPage.map { report in { report(nil, $0) } },
                           marks: marks, onMark: { mark, path in
                               if case .openVisitor(let key) = mark { onVisitor?(key, path) }
                               else if case .visitorPlacements = mark { onPlacements?(mark, path) }
                               else if case .showSlide(let index) = mark { slide = min(max(index, 0), count - 1) }
                               else { comments?.take(mark, path: path) }
                           },
                           resume: place.before.map { .init(before: $0, after: String(decoding: html, as: UTF8.self), tint: palette.accentSoft.ocHex) },
                           answers: answers, pageState: pageState, bottomInset: bottomInset)
        }
        .onAppear { slide = min(place.slide, count - 1) }
        .onChange(of: slide) { place.slide = slide }
    }

    private func thumbnail(_ index: Int) -> some View {
        Button { slide = index } label: {
            ZStack {
                palette.subtle
                if let picture = pictures[index] { picture.resizable().scaledToFit() }
                else { Text(index + 1, format: .number).foregroundStyle(palette.muted) }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border, lineWidth: 1))
            .padding(4)
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(index == slide ? palette.accent : .clear, lineWidth: 2))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Slide \(index + 1)")
        .accessibilityAddTraits(index == slide ? .isSelected : [])
    }

    private func presenter(_ close: @escaping () -> Void) -> some View {
        OCSlidePresenter(path: path, html: html, count: count, read: read, slide: slide,
                         moved: { slide = $0 }, close: close, onFailure: {
                             close()
                             pageFailed()
                         })
    }

    private func pageFailed() {
        onPage?(nil, true)
        onFailure?()
    }

    /// Returns true once every slide has been attempted while the view stays in a window.
    private func takePictures(_ view: WKWebView) async -> Bool {
        let size = WKSnapshotConfiguration()
        size.snapshotWidth = 440
        var index = 0
        while index < count {
            if pictures[index] != nil { index += 1; continue }
            while view.window == nil {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return false }
            }
            _ = try? await view.callAsyncJavaScript(
                "unboundShow(index); await new Promise((done) => setTimeout(done, 40));",
                arguments: ["index": index], in: nil, contentWorld: .defaultClient)
            guard !Task.isCancelled else { return false }
            guard view.window != nil else { continue }
            // A slide without a picture shows its number.
            if let picture = try? await view.takeSnapshot(configuration: size) {
                #if os(macOS)
                pictures[index] = Image(nsImage: picture)
                #else
                pictures[index] = Image(uiImage: picture)
                #endif
            } else if view.window == nil {
                continue
            }
            index += 1
        }
        return true
    }
}

private struct OCSlideArrows: View {
    @Binding var slide: Int
    let count: Int
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            arrow("Previous slide", "chevron.left", by: -1)
            Text("\(slide + 1) of \(count)").monospacedDigit().lineLimit(1).foregroundStyle(palette.ink).frame(minWidth: 56)
            arrow("Next slide", "chevron.right", by: 1)
        }
    }

    private func arrow(_ title: LocalizedStringKey, _ symbol: String, by step: Int) -> some View {
        Button(title, systemImage: symbol) { slide += step }
            .labelStyle(.iconOnly)
            .font(.body.weight(.semibold))
            .foregroundStyle(palette.ink)
            .frame(width: 44, height: 44)
            .background(palette.subtle, in: .circle)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .disabled(!(0..<count).contains(slide + step))
    }
}

/// One slide on a black screen. Arrow keys, a swipe or the buttons move through the deck.
private struct OCSlidePresenter: View {
    let path: String
    let html: Data
    let count: Int
    let read: OCArtifactRead
    /// Its own place in the deck, because on the Mac it is drawn outside the window the deck is in.
    @State var slide: Int
    let moved: (Int) -> Void
    let close: () -> Void
    let onFailure: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            OCArtifactPage(path: path, html: html, read: read, slide: slide, onFailure: onFailure)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Swipes and keys belong to the presentation, not to the page.
                .allowsHitTesting(false)
                .accessibilityLabel("Slide \(slide + 1) of \(count)")
            HStack(spacing: 12) {
                control("Previous slide", "chevron.left") { move(-1) }.disabled(slide == 0)
                control("Next slide", "chevron.right") { move(1) }.disabled(slide == count - 1)
                control("Stop presenting", "xmark", action: close)
            }
            .padding(.bottom, 12)
        }
        .contentShape(.rect)
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { drag in
            guard abs(drag.translation.width) > abs(drag.translation.height) else { return }
            move(drag.translation.width < 0 ? 1 : -1)
        })
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .escape]) { press in
            switch press.key {
            case .leftArrow: move(-1)
            case .escape: close()
            default: move(1)
            }
            return .handled
        }
        .onAppear { focused = true }
        .accessibilityIdentifier("artifacts.slides.presenter")
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
    }

    private func move(_ step: Int) {
        slide = min(max(slide + step, 0), count - 1)
        moved(slide)
    }

    private func control(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .font(.title3.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(Color(white: 0.17), in: .circle)
            .contentShape(.circle)
            .buttonStyle(.plain)
    }
}

#if os(macOS)
/// Fills the screen the app is on, as Present does in other Mac apps.
@MainActor private enum OCSlidePresentation {
    private static var host: NSView?
    private static var ended: (() -> Void)?

    static func start<Content: View>(_ content: (@escaping () -> Void) -> Content, ended: @escaping () -> Void) {
        guard host == nil, let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return ended() }
        let view = NSHostingView(rootView: content { stop() })
        (host, self.ended) = (view, ended)
        if view.enterFullScreenMode(screen) { view.window?.makeFirstResponder(view) } else { stop() }
    }

    /// Also when the deck closes or changes behind the presentation.
    static func stop() {
        guard let view = host else { return }
        let ended = ended
        (host, self.ended) = (nil, nil)
        if view.isInFullScreenMode { view.exitFullScreenMode() }
        ended?()
    }
}
#endif
