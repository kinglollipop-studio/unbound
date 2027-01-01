import PDFKit
import SwiftUI

/// The whole picture at once. Pinch or tap twice to look closer. Only a very long one, such as a page capture, scrolls.
struct OCWholePicture: View {
    let image: CGImage
    let size: CGSize
    let label: String
    var selected = true
    var pagingZoomChanged: ((Bool) -> Void)?

    var body: some View {
        OCPictureCanvas(image: image, long: size.height > size.width * 2.6, selected: selected,
                        pagingZoomChanged: pagingZoomChanged)
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityAddTraits(.isImage)
    }
}

enum OCPictureFit {
    static let margin: CGFloat = 16
    static let widest: CGFloat = 1_120
    static let closest: CGFloat = 6

    /// The size a picture has before anyone looks closer.
    static func size(of picture: CGSize, in space: CGSize, long: Bool) -> CGSize {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        let width = min(widest, max(1, space.width - margin * 2))
        let height = max(1, space.height - margin * 2)
        let scale = long ? width / picture.width : min(width / picture.width, height / picture.height)
        return CGSize(width: picture.width * scale, height: picture.height * scale)
    }
}

/// Every page of a PDF, one under the other, with its links and its text to select.
struct OCPDFPages: View {
    let url: URL
    @Environment(\.duetPalette) private var palette
    @State private var document: PDFDocument?
    @State private var read = false
    @State private var page = 1

    var body: some View {
        Group {
            if let document, document.isLocked {
                ContentUnavailableView("Password-protected PDF", systemImage: "lock.doc",
                                       description: Text("Save the original to open it with its password."))
            } else if let document, document.pageCount > 0 {
                pages(document)
            } else if read {
                ContentUnavailableView("PDF preview unavailable", systemImage: "doc.richtext",
                                       description: Text("Save the original to open it in another app."))
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            document = PDFDocument(url: url)
            page = 1
            read = true
        }
    }

    private func pages(_ document: PDFDocument) -> some View {
        OCPDFCanvas(document: document)
            .background(palette.subtle)
            .overlay(alignment: .bottom) {
                if document.pageCount > 1 {
                    Text("Page \(page) of \(document.pageCount)")
                        .font(.caption.monospacedDigit()).foregroundStyle(palette.ink)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 12)
                        .allowsHitTesting(false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { note in
                guard let view = note.object as? PDFView, view.document === document,
                      let current = view.currentPage else { return }
                page = document.index(for: current) + 1
            }
            .accessibilityIdentifier("files.preview.pdf")
    }
}

#if os(macOS)
private struct OCPDFCanvas: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}

private struct OCPictureCanvas: NSViewRepresentable {
    let image: CGImage
    let long: Bool
    let selected: Bool
    let pagingZoomChanged: ((Bool) -> Void)?

    func makeNSView(context: Context) -> OCPictureScroller {
        let view = OCPictureScroller(image: image, long: long)
        view.pagingZoomChanged = pagingZoomChanged
        view.reportPagingZoom()
        return view
    }
    func updateNSView(_ view: OCPictureScroller, context: Context) {
        view.pagingZoomChanged = pagingZoomChanged
        view.show(image, long: long)
        if !selected, view.magnification > 1 { view.magnification = 1 }
    }
}

private final class OCPictureScroller: NSScrollView {
    private final class Page: NSView {
        override var isFlipped: Bool { true }
    }

    private let page = Page()
    private let picture = NSImageView()
    private var shown: CGImage?
    private var long = false
    private var fitted = CGSize.zero
    private var zoomed: Bool?
    private var forwardingScroll = false
    var pagingZoomChanged: ((Bool) -> Void)?

    init(image: CGImage, long: Bool) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = OCPictureFit.closest
        picture.imageScaling = .scaleAxesIndependently
        page.addSubview(picture)
        documentView = page
        let twice = NSClickGestureRecognizer(target: self, action: #selector(lookCloser))
        twice.numberOfClicksRequired = 2
        page.addGestureRecognizer(twice)
        show(image, long: long)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ image: CGImage, long: Bool) {
        guard shown !== image else { return }
        shown = image
        self.long = long
        picture.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        fitted = .zero
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let shown, bounds.width > 0, bounds.height > 0, bounds.size != fitted else { return }
        fitted = bounds.size
        magnification = 1
        let size = OCPictureFit.size(of: CGSize(width: shown.width, height: shown.height), in: bounds.size, long: long)
        let space = CGSize(width: bounds.width, height: max(bounds.height, size.height + OCPictureFit.margin * 2))
        page.frame = CGRect(origin: .zero, size: space)
        picture.frame = CGRect(x: (space.width - size.width) / 2, y: (space.height - size.height) / 2,
                               width: size.width, height: size.height)
    }

    override func scrollWheel(with event: NSEvent) {
        guard pagingZoomChanged != nil else { return super.scrollWheel(with: event) }
        // Keep the whole trackpad gesture (including momentum) with the same scroller.
        if event.phase == .mayBegin {
            // The trackpad hasn't reported a direction yet.
            forwardingScroll = magnification <= 1.01 && !long
            if long, magnification <= 1.01 { return }
        } else if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            let horizontal = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            forwardingScroll = magnification <= 1.01 && (!long || horizontal)
        }
        if forwardingScroll { nextResponder?.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        reportPagingZoom()
    }

    func reportPagingZoom() {
        guard pagingZoomChanged != nil else { return }
        let closer = magnification > 1.01
        guard zoomed != closer else { return }
        zoomed = closer
        Task { @MainActor [weak self] in
            guard let self, zoomed == closer else { return }
            pagingZoomChanged?(closer)
        }
    }

    @objc private func lookCloser(_ click: NSClickGestureRecognizer) {
        if magnification > 1.01 { animator().magnification = 1 }
        else { animator().setMagnification(2.5, centeredAt: click.location(in: page)) }
    }
}
#else
private struct OCPDFCanvas: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}

private struct OCPictureCanvas: UIViewRepresentable {
    let image: CGImage
    let long: Bool
    let selected: Bool
    let pagingZoomChanged: ((Bool) -> Void)?

    func makeUIView(context: Context) -> OCPictureScroller { OCPictureScroller(image: image, long: long) }
    func updateUIView(_ view: OCPictureScroller, context: Context) {
        view.pagingZoomChanged = pagingZoomChanged
        view.show(image, long: long)
        if !selected, view.zoomScale > 1 { view.setZoomScale(1, animated: false) }
    }
}

private final class OCPictureScroller: UIScrollView, UIScrollViewDelegate {
    private let picture = UIImageView()
    private var shown: CGImage?
    private var long = false
    private var fitted = CGSize.zero
    private var zoomed = false
    var pagingZoomChanged: ((Bool) -> Void)?

    init(image: CGImage, long: Bool) {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = OCPictureFit.closest
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        addSubview(picture)
        let twice = UITapGestureRecognizer(target: self, action: #selector(lookCloser))
        twice.numberOfTapsRequired = 2
        addGestureRecognizer(twice)
        show(image, long: long)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ image: CGImage, long: Bool) {
        guard shown !== image else { return }
        shown = image
        self.long = long
        picture.image = UIImage(cgImage: image)
        fitted = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let shown, bounds.width > 0, bounds.height > 0 else { return }
        if bounds.size != fitted {
            fitted = bounds.size
            zoomScale = 1
            let size = OCPictureFit.size(of: CGSize(width: shown.width, height: shown.height), in: bounds.size, long: long)
            picture.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            center()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if pagingZoomChanged != nil, gestureRecognizer === panGestureRecognizer, zoomScale <= 1.01 {
            let velocity = panGestureRecognizer.velocity(in: self)
            // At fit, only a tall screenshot still needs its own vertical pan.
            guard long, abs(velocity.y) > abs(velocity.x) else { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        center()
        let closer = zoomScale > 1.01
        guard pagingZoomChanged != nil, zoomed != closer else { return }
        zoomed = closer
        Task { @MainActor [weak self] in
            guard let self, zoomed == closer else { return }
            pagingZoomChanged?(closer)
        }
    }

    /// A picture smaller than the page stays in its middle.
    private func center() {
        let side = max(OCPictureFit.margin, (bounds.width - contentSize.width) / 2)
        let top = max(OCPictureFit.margin, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: top, left: side, bottom: top, right: side)
    }

    @objc private func lookCloser(_ tap: UITapGestureRecognizer) {
        guard zoomScale <= 1.01 else { return setZoomScale(1, animated: true) }
        let point = tap.location(in: picture)
        let space = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
        zoom(to: CGRect(x: point.x - space.width / 2, y: point.y - space.height / 2, width: space.width, height: space.height),
             animated: true)
    }
}
#endif
