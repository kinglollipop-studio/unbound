import Foundation

/// A face tap is permission for one foreground start, not a preference to start on the next launch.
struct OCWatchVoiceLaunch {
    // WidgetKit delivers this directly to its containing app. Never register this scheme as a URL type.
    static let widgetURL = URL(string: "unbound-watch-widget://live-voice")!

    enum Scene { case active, inactive, background }
    enum Check: Equatable { case ready, offline(String), noConversation }
    enum Result: Equatable { case start, unavailable(Check), timedOut }

    private(set) var deadline: ContinuousClock.Instant?
    private var scene: Scene = .inactive
    private var check: Check?

    mutating func receive(_ url: URL, linked: Bool, inCall: Bool, now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard url == Self.widgetURL, linked, !inCall, deadline == nil else { return nil }
        let request = now + .seconds(5)
        deadline = request
        return request
    }

    mutating func sceneChanged(to next: Scene, now: ContinuousClock.Instant) -> Result? {
        // The Watch can go briefly inactive while bringing a complication's app forward.
        // Don't start there, but drop the tap only if the app actually goes to the background.
        if next == .background { cancel() }
        scene = next
        return resolve(now)
    }

    mutating func checked(_ check: Check, for request: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Result? {
        guard deadline == request else { return nil }
        self.check = check
        return resolve(now)
    }

    mutating func expire(_ request: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Result? {
        guard deadline == request, now >= request else { return nil }
        return resolve(now)
    }

    mutating func cancel() {
        deadline = nil
        check = nil
    }

    private mutating func resolve(_ now: ContinuousClock.Instant) -> Result? {
        guard let deadline else { return nil }
        if now >= deadline {
            cancel()
            return .timedOut
        }
        guard scene == .active, let check else { return nil }
        cancel()
        return check == .ready ? .start : .unavailable(check)
    }
}
