import Foundation
import WebKit
#if os(iOS)
import AVFoundation
#endif

/// Lets a caller stop waiting for WebKit once a bounded time has passed.
private actor OCArtifactGate {
    private var done = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        if done { return }
        await withCheckedContinuation { continuation in
            if done { continuation.resume() } else { waiting = continuation }
        }
    }

    func finish() {
        guard !done else { return }
        done = true
        waiting?.resume()
        waiting = nil
    }
}

/// Pauses artifact pages when the artifact closes, the app leaves the screen or voice needs the microphone.
/// It never changes the app's AVAudioSession category or route; pages must ask for sound again with a tap.
@MainActor
final class OCArtifactPlayback {
    static let shared = OCArtifactPlayback()

    @MainActor
    final class Hold {
        private let id: UUID
        private weak var playback: OCArtifactPlayback?
        private let waits: [Task<Void, Never>]
        private var released = false

        fileprivate init(_ id: UUID, _ playback: OCArtifactPlayback, waits: [Task<Void, Never>]) {
            self.id = id
            self.playback = playback
            self.waits = waits
        }

        /// Wait until the artifact pages that were open when the hold began have suspended
        /// their media. WebKit answers within a short bound, so a silent page cannot hold a call.
        func ready() async {
            for wait in waits { await wait.value }
        }

        func release() {
            guard !released else { return }
            released = true
            playback?.release(id)
            playback = nil
        }

        isolated deinit { release() }
    }

    @MainActor
    private final class Page {
        weak var view: WKWebView?
        var sceneActive: Bool
        var closed = false
        private(set) var blocked = false
        /// Whether this page currently has a suspension that still needs its matching resume.
        private var suspended = false
        private var pending: Task<Void, Never>?
        #if os(iOS)
        private var flagTask: Task<Void, Never>?
        #endif

        init(_ view: WKWebView, sceneActive: Bool) {
            self.view = view
            self.sceneActive = sceneActive
        }

        func apply(_ blocked: Bool) {
            guard self.blocked != blocked else { return }
            self.blocked = blocked
            syncFlag()
            if blocked, let view { view.pauseAllMediaPlayback(completionHandler: nil) }
            let previous = pending
            pending = Task { [weak self, weak view] in
                await previous?.value
                guard let self, let view else { return }
                await self.reconcile(view)
            }
        }

        /// Suspends and resumes in pairs. If the desired state changes while a call is
        /// in flight, the loop sends the matching opposite call before it settles.
        private func reconcile(_ view: WKWebView) async {
            while suspended != blocked {
                let target = blocked
                // Unblocking never authorizes the page to continue sound from before.
                if !target { view.pauseAllMediaPlayback(completionHandler: nil) }
                await Self.setSuspended(view, target)
                suspended = target
            }
        }

        func syncFlag() {
            #if os(iOS)
            guard let view else { return }
            let value = blocked ? "true" : "false"
            let previous = flagTask
            flagTask = Task { [weak view] in
                await previous?.value
                guard let view else { return }
                _ = try? await view.callAsyncJavaScript(
                    "if (window.__unboundArtifactAudio) window.__unboundArtifactAudio.blocked = \(value);",
                    arguments: [:], in: nil, contentWorld: .defaultClient)
            }
            #endif
        }

        var suspension: Task<Void, Never>? { pending }

        private static func setSuspended(_ view: WKWebView, _ suspended: Bool) async {
            let gate = OCArtifactGate()
            view.setAllMediaPlaybackSuspended(suspended) { Task { await gate.finish() } }
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                await gate.finish()
            }
            await gate.wait()
        }
    }

    private var views: [ObjectIdentifier: Page] = [:]
    private var voiceHolds: Set<UUID> = []
    // The OS can deactivate the audio session before the scene changes, for example on a phone call.
    private var interrupted = false

    #if os(iOS)
    private var inactive: (any NSObjectProtocol)?
    private var resumption: (any NSObjectProtocol)?
    private var routeChange: (any NSObjectProtocol)?

    init() {
        inactive = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main
        ) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            MainActor.assumeIsolated {
                guard let self, context?.source == .system else { return }
                self.audioSessionInterrupted(true)
            }
        }
        resumption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.audioSessionInterrupted(false) }
        }
        routeChange = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                self.pauseForRouteChange()
            }
        }
    }
    #else
    init() {}
    #endif

    private func isBlocked(sceneActive: Bool) -> Bool {
        if interrupted { return true }
        return !sceneActive || !voiceHolds.isEmpty
    }

    private func shouldBlock(_ page: Page) -> Bool {
        page.closed || isBlocked(sceneActive: page.sceneActive)
    }

    private func pruneReleasedPages() {
        views = views.filter { $0.value.view != nil }
    }

    func register(_ view: WKWebView, sceneActive: Bool) {
        pruneReleasedPages()
        let id = ObjectIdentifier(view)
        let page: Page
        if let existing = views[id] {
            existing.closed = false
            existing.sceneActive = sceneActive
            page = existing
        } else {
            page = Page(view, sceneActive: sceneActive)
            views[id] = page
        }
        if sceneActive { setInterrupted(false) }
        page.apply(shouldBlock(page))
    }

    func pageLoaded(_ view: WKWebView) {
        guard let page = views[ObjectIdentifier(view)], !page.closed else { return }
        // A new document gets its own JavaScript flag. The existing native suspension
        // stays on the web view, so forcing another would need an extra resume.
        page.syncFlag()
    }

    func sceneChanged(_ view: WKWebView, active: Bool) {
        guard let page = views[ObjectIdentifier(view)], !page.closed else { return }
        page.sceneActive = active
        if active { setInterrupted(false) }
        page.apply(shouldBlock(page))
    }

    func close(_ view: WKWebView) {
        pruneReleasedPages()
        // Stop even if SwiftUI holds the web view beyond dismantling the representable.
        // Keep the page's suspension state so reopening the same view can balance it.
        if let page = views[ObjectIdentifier(view)] {
            page.closed = true
            page.apply(true)
        }
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    func holdForVoice() -> Hold {
        pruneReleasedPages()
        let id = UUID()
        voiceHolds.insert(id)
        let pages = Array(views.values)
        for page in pages { page.apply(true) }
        return Hold(id, self, waits: pages.compactMap(\.suspension))
    }

    private func release(_ id: UUID) {
        guard voiceHolds.remove(id) != nil, voiceHolds.isEmpty else { return }
        pruneReleasedPages()
        for page in views.values { page.apply(shouldBlock(page)) }
    }

    /// The OS deactivated the audio session or made it usable again.
    func audioSessionInterrupted(_ value: Bool) {
        setInterrupted(value)
    }

    /// iOS does not always recommend resuming an interrupted session, such as after an answered
    /// call or another app taking the audio, so an active scene also ends the interruption.
    private func setInterrupted(_ value: Bool) {
        guard interrupted != value else { return }
        interrupted = value
        for page in views.values { page.apply(shouldBlock(page)) }
    }

    #if os(iOS)
    private func pauseForRouteChange() {
        for page in views.values { page.view?.pauseAllMediaPlayback(completionHandler: nil) }
    }
    #endif
}
