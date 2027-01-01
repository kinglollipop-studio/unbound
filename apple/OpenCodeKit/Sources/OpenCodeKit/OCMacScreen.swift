import AVFoundation
import CoreImage
import SwiftUI

/// A Mac's screen as live video. The Mac records it only while this is on the owner's screen and connected.
struct OCMacScreenWatch: View {
    let api: OCAPI
    let directory: String
    /// The Mac's name, when the conversation's tool carries one.
    let mac: String?
    /// The picture's longer side.
    let pixels: Int
    /// When the conversation counts as done with the Mac. The app can miss its end while it has no connection.
    let until: Date
    /// Whether the server says that the conversation still works. Its end can be missed, and nothing records after it.
    let works: @MainActor () async throws -> Bool
    @Binding var link: OCMacScreenPlayer.Link
    var onSnapshot: ((CGImage) -> Void)? = nil
    @State private var player = OCMacScreenPlayer()
    @State private var covered = false
    @State private var scrolledAway = false
    @State private var quiet = false
    @Environment(\.scenePhase) private var scenePhase

    private var watching: Bool { scenePhase != .background && !covered && !scrolledAway && !quiet }

    var body: some View {
        OCMacScreenSurface(layer: player.layer) { covered = $0 }
            .opacity(player.link == .live ? 1 : 0)
            .accessibilityElement()
            .accessibilityLabel("The screen, live")
            .accessibilityHidden(player.link != .live)
            .onScrollVisibilityChange(threshold: 0.01) { scrolledAway = !$0 }
            .task(id: until) {
                quiet = until <= .now
                guard !quiet, (try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow))) != nil else { return }
                quiet = true
            }
            // Another Mac needs another connection.
            .task(id: watching ? mac ?? "" : nil) {
                guard watching else { return }
                await player.run(OCServerChromeClient(api: api, directory: directory), mac: mac, pixels: pixels,
                                 works: works, onSnapshot: onSnapshot)
            }
            .onChange(of: watching) { _, watching in
                if !watching { player.stop() }
            }
            .onChange(of: player.link, initial: true) { _, now in link = now }
            .onDisappear {
                player.stop()
                link = .opening
            }
    }
}

@MainActor @Observable
final class OCMacScreenPlayer {
    enum Link: Equatable, Sendable { case opening, live, lost, refused(String) }

    private(set) var link = Link.opening
    var layer: AVSampleBufferDisplayLayer? { picture?.layer }
    private var picture: Picture?
    @ObservationIgnored private var runID: UUID?
    private static let firstPictureLimit: Duration = .seconds(6)
    // Hide a half-open picture after one missed heartbeat, with room for network jitter.
    private static let silenceLimit = Duration.seconds(OCScreenWire.stillEvery + 3)
    private static let snapshotLimit: CGFloat = 960
    private static let snapshotContext = CIContext(options: [.cacheIntermediates: false])

    /// A new connection gets a new decoder and layer. Neither a frame nor a notification from the old one can make it live.
    @MainActor final class Picture {
        let layer = AVSampleBufferDisplayLayer()
        fileprivate let clock = AVSampleBufferRenderSynchronizer()
        fileprivate let video: AVSampleBufferVideoRenderer.Receiver
        fileprivate let started: ContinuousClock.Instant
        fileprivate let cancel: () -> Void
        fileprivate let onSnapshot: ((CGImage) -> Void)?
        fileprivate var heard: ContinuousClock.Instant
        fileprivate var reader = OCScreenWire.Reader()
        fileprivate var format: CMVideoFormatDescription?
        fileprivate var hasKeyFrame = false
        fileprivate var readiness: NSObjectProtocol?
        fileprivate var decoderEvents: Task<Void, Never>?
        fileprivate var firstSnapshot: Task<Void, Never>?

        fileprivate init(at now: ContinuousClock.Instant, onSnapshot: ((CGImage) -> Void)?, cancel: @escaping () -> Void) {
            started = now
            heard = now
            self.cancel = cancel
            self.onSnapshot = onSnapshot
            // Otherwise the clock waits for more pictures than a resting screen sends.
            clock.delaysRateChangeUntilHasSufficientMediaData = false
            video = clock.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
            layer.videoGravity = .resizeAspect
        }
    }

    /// The Mac answered, and there is no picture.
    private struct Ended: Error { let link: Link }

    func stop() {
        runID = nil
        finish(.opening)
    }

    /// Runs until the calling view goes away. Without a live picture, the window keeps showing the stills.
    func run(_ client: OCServerChromeClient, mac: String?, pixels: Int, works: @escaping @MainActor () async throws -> Bool,
             onSnapshot: ((CGImage) -> Void)? = nil) async {
        stop()
        let run = UUID()
        runID = run
        defer {
            if runID == run {
                runID = nil
                finish(Task.isCancelled ? .opening : .lost)
            }
        }
        var failures = 0
        while runID == run && !Task.isCancelled {
            do {
                guard try await works(), runID == run, !Task.isCancelled else { return }
                // The server has no key while the Mac is out of reach.
                guard let screen = try await client.mac() else { throw URLError(.cannotConnectToHost) }
                guard runID == run, !Task.isCancelled, screen.shows(mac),
                      let address = OCServerChromeClient.stream(on: client.api.baseURL, token: screen.token) else { return }
                try await watch(client.api.transport.webSocketTask(with: address, protocols: ["binary"]),
                                pixels: pixels, works: works, onSnapshot: onSnapshot)
            } catch let ended as Ended {
                guard runID == run, !Task.isCancelled, case .refused = ended.link else { return }
                // The owner may be allowing it right now.
                try? await Task.sleep(for: .seconds(15))
            } catch let error as OCError where !error.rpcUnavailable && (400..<500).contains(error.status ?? 0) {
                // The server answered, and has no such picture. One that is still starting gets another try.
                return
            } catch {
                guard runID == run, !Task.isCancelled else { return }
                // The stills stay up meanwhile. A phone that lost its network, or a Mac that restarted, comes back.
                failures = link == .live ? 1 : failures + 1
                finish(link == .lost || failures >= 3 ? .lost : .opening)
                try? await Task.sleep(for: .seconds(min(failures, 15)))
            }
        }
    }

    private func finish(_ link: Link) {
        let old = picture
        let snapshot = self.link == .live ? old.flatMap(Self.snapshot) : nil
        picture = nil
        old?.layer.isHidden = true
        self.link = link
        guard let old else { return }
        if let readiness = old.readiness { NotificationCenter.default.removeObserver(readiness) }
        old.decoderEvents?.cancel()
        old.firstSnapshot?.cancel()
        old.cancel()
        // Remove the displayed image as well as queued frames; the layer is already hidden.
        Task { await old.video.flush(removingDisplayedImage: true) }
        if let snapshot { old.onSnapshot?(snapshot) }
    }

    func beginPicture(at now: ContinuousClock.Instant = .now, onSnapshot: ((CGImage) -> Void)? = nil,
                      cancel: @escaping () -> Void) -> Picture {
        finish(link == .live ? .opening : link)
        let fresh = Picture(at: now, onSnapshot: onSnapshot, cancel: cancel)
        picture = fresh
        fresh.readiness = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: fresh.layer, queue: nil
        ) { [weak self, weak fresh] _ in
            guard let self, let fresh else { return }
            Task { @MainActor in _ = self.check(fresh) }
        }
        let events = fresh.video.renderingEventsAfterFinishedEnqueuing
        fresh.decoderEvents = Task { [weak self, weak fresh] in
            for await _ in events {
                if !Task.isCancelled, let self, let fresh, self.picture === fresh { self.finish(.lost) }
                return
            }
        }
        return fresh
    }

    /// A quiet Mac can retain its proved picture, but regular heartbeats can't prove a first one.
    func check(_ fresh: Picture, at now: ContinuousClock.Instant = .now) -> Bool {
        guard picture === fresh else { return false }
        let ready = fresh.hasKeyFrame && fresh.layer.isReadyForDisplay
        if fresh.heard.duration(to: now) >= Self.silenceLimit
            || (link == .live ? !ready : fresh.started.duration(to: now) >= Self.firstPictureLimit) {
            finish(.lost)
            return false
        }
        if ready && link != .live {
            link = .live
            reportFirstSnapshot(fresh)
        }
        return true
    }

    private func reportFirstSnapshot(_ fresh: Picture) {
        guard fresh.onSnapshot != nil else { return }
        fresh.firstSnapshot = Task { [weak self, weak fresh] in
            // The layer can become ready just before the renderer can return its displayed pixels.
            for delay in [Duration.zero, .milliseconds(25), .milliseconds(50), .milliseconds(100), .milliseconds(250)] {
                if delay != .zero { try? await Task.sleep(for: delay) }
                guard !Task.isCancelled, let self, let fresh, self.picture === fresh, self.link == .live else { return }
                if let image = Self.snapshot(fresh) {
                    fresh.onSnapshot?(image)
                    return
                }
            }
        }
    }

    private static func snapshot(_ picture: Picture) -> CGImage? {
        guard picture.onSnapshot != nil, picture.layer.isReadyForDisplay else { return nil }
        // The renderer's displayed-pixel API requires a stopped clock. Resume before resizing the retained buffer.
        let time = picture.clock.currentTime()
        let rate = picture.clock.rate
        if rate != 0 { picture.clock.setRate(0, time: time) }
        let displayed = picture.layer.sampleBufferRenderer.displayedPixelBuffer()
        if rate != 0 { picture.clock.setRate(rate, time: time) }
        guard let displayed else { return nil }
        let frame = CIImage(cvPixelBuffer: displayed)
        let scale = min(1, snapshotLimit / max(frame.extent.width, frame.extent.height))
        let image = frame.transformed(by: .init(scaleX: scale, y: scale))
        let bounds = CGRect(x: 0, y: 0, width: max(1, image.extent.width.rounded(.down)),
                            height: max(1, image.extent.height.rounded(.down)))
        return snapshotContext.createCGImage(image, from: bounds, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false)
    }

    @discardableResult
    func receive(_ data: Data, from fresh: Picture, at now: ContinuousClock.Instant = .now) throws -> Int {
        guard check(fresh, at: now) else { throw CancellationError() }
        fresh.reader.append(data)
        var count = 0
        do {
            while let packet = try fresh.reader.next() {
                fresh.heard = now
                try show(packet, in: fresh)
                count += 1
            }
        } catch {
            finish((error as? Ended)?.link ?? .lost)
            throw error
        }
        return count
    }

    private func watch(_ socket: URLSessionWebSocketTask, pixels: Int, works: @escaping @MainActor () async throws -> Bool,
                       onSnapshot: ((CGImage) -> Void)?) async throws {
        socket.maximumMessageSize = 16 << 20
        let fresh = beginPicture(onSnapshot: onSnapshot) { socket.cancel(with: .goingAway, reason: nil) }
        // A connection that went quiet doesn't end by itself.
        let patience = Task {
            while !Task.isCancelled && check(fresh) {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        // The picture has a connection of its own, which stays when the app misses the conversation's end.
        let checks = Task {
            repeat {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            } while (try? await works()) == true
            if !Task.isCancelled && picture === fresh { finish(.lost) }
        }
        defer {
            patience.cancel()
            checks.cancel()
            // The Mac stops recording when this closes.
            socket.cancel(with: .goingAway, reason: nil)
        }
        try await withTaskCancellationHandler {
            socket.resume()
            try await socket.send(.data(OCScreenWire.Request(pixels: pixels).line))
            while true {
                guard case .data(let data) = try await socket.receive() else { throw OCScreenWire.Damaged() }
                try Task.checkCancellation()
                let count = try receive(data, from: fresh)
                if count > 0 { try await socket.send(.data(Data(repeating: OCScreenWire.received, count: count))) }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func show(_ packet: OCScreenWire.Packet, in fresh: Picture) throws {
        switch packet.kind {
        case .still: break
        case .host:
            #if os(macOS)
            // The owner sits in front of this screen. A picture of it in itself would only be in the way.
            if packet.body == OCScreenWire.thisMac { throw Ended(link: .lost) }
            #endif
        case .refused: throw Ended(link: .refused(String(decoding: packet.body, as: UTF8.self)))
        case .format:
            fresh.format = try CMVideoFormatDescription(h264ParameterSets: OCScreenWire.split(packet.body), nalUnitHeaderLength: 4)
        case .picture, .change:
            guard let format = fresh.format, !packet.body.isEmpty, packet.kind == .picture || fresh.hasKeyFrame else {
                throw OCScreenWire.Damaged()
            }
            // The system can stop the clock, for example during a call.
            if fresh.clock.rate == 0 { fresh.clock.setRate(1, time: fresh.clock.currentTime()) }
            guard case .enqueued = fresh.video.enqueueImmediately(Self.sample(packet, format, at: fresh.clock.currentTime())) else {
                throw OCScreenWire.Damaged()
            }
            fresh.hasKeyFrame = true
        }
    }

    private static func sample(_ packet: OCScreenWire.Packet, _ format: CMVideoFormatDescription,
                               at time: CMTime) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
        var marks = CMSampleBuffer.SampleAttachments()
        marks.isNotSync = packet.kind == .change
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        return CMReadySampleBuffer(CMReadySampleBuffer(
            dataBuffer: CMReadOnlyDataBlockBuffer(packet.body), formatDescription: format,
            sampleProperties: [.init(size: packet.body.count, timing: timing, attachments: marks)]))
    }
}

/// Holds the video. On the Mac it also tells when the window can't be seen, because a hidden one must not go on recording.
private struct OCMacScreenSurface: TerminalPlatformView {
    let layer: AVSampleBufferDisplayLayer?
    let covered: (Bool) -> Void

    #if os(macOS)
    func makeNSView(context: Context) -> OCMacScreenHolder { OCMacScreenHolder(layer, covered) }
    func updateNSView(_ view: OCMacScreenHolder, context: Context) { view.setVideo(layer) }
    #else
    func makeUIView(context: Context) -> OCMacScreenHolder { OCMacScreenHolder(layer) }
    func updateUIView(_ view: OCMacScreenHolder, context: Context) { view.setVideo(layer) }
    #endif
}

#if os(macOS)
private final class OCMacScreenHolder: NSView {
    private var video: AVSampleBufferDisplayLayer?
    private let covered: (Bool) -> Void

    init(_ video: AVSampleBufferDisplayLayer?, _ covered: @escaping (Bool) -> Void) {
        self.covered = covered
        super.init(frame: .zero)
        wantsLayer = true
        setVideo(video)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setVideo(_ video: AVSampleBufferDisplayLayer?) {
        guard self.video !== video else { return }
        self.video?.removeFromSuperlayer()
        self.video = video
        if let video { layer?.addSublayer(video) }
        needsLayout = true
    }

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        NotificationCenter.default.removeObserver(self)
        guard let next else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: next)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The window can be hidden already. SwiftUI is still building the view here, so it hears of that right after.
        Task { changed() }
    }

    @objc private func changed() {
        if let window { covered(!window.occlusionState.contains(.visible)) }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video?.frame = bounds
        CATransaction.commit()
    }
}
#else
private final class OCMacScreenHolder: UIView {
    private var video: AVSampleBufferDisplayLayer?

    init(_ video: AVSampleBufferDisplayLayer?) {
        super.init(frame: .zero)
        setVideo(video)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setVideo(_ video: AVSampleBufferDisplayLayer?) {
        guard self.video !== video else { return }
        self.video?.removeFromSuperlayer()
        self.video = video
        if let video { layer.addSublayer(video) }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video?.frame = bounds
        CATransaction.commit()
    }
}
#endif
