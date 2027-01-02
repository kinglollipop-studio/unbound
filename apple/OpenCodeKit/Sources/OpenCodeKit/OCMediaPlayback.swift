import Foundation
#if os(iOS)
import AVFAudio
#endif

/// The pieces of an audio session the media players use, so session rules can
/// be tested without a real device.
struct OCPlaybackSessionState: Equatable {
    var category: String
    var mode: String
    var options: UInt

    static let playbackCategory = "playback"
    static let defaultMode = "default"
    static let voiceChatMode = "voiceChat"
    static let ambient = OCPlaybackSessionState(category: "soloAmbient", mode: defaultMode, options: 0)
    static let playback = OCPlaybackSessionState(category: playbackCategory, mode: defaultMode, options: 0)
}

@MainActor
protocol OCPlaybackAudioSession: AnyObject {
    var state: OCPlaybackSessionState { get }
    func setCategory(_ category: String, mode: String, options: UInt) throws
    func setActive(_ active: Bool, notifyOthers: Bool) throws
}

enum OCMediaPlaybackError: Error {
    case microphoneInUse
}

#if os(iOS)
@MainActor
private final class OCDevicePlaybackSession: OCPlaybackAudioSession {
    private let session = AVAudioSession.sharedInstance()

    var state: OCPlaybackSessionState {
        .init(category: session.category.rawValue, mode: session.mode.rawValue,
              options: session.categoryOptions.rawValue)
    }

    func setCategory(_ category: String, mode: String, options: UInt) throws {
        try session.setCategory(AVAudioSession.Category(rawValue: category),
                                mode: AVAudioSession.Mode(rawValue: mode),
                                options: AVAudioSession.CategoryOptions(rawValue: options))
    }

    func setActive(_ active: Bool, notifyOthers: Bool) throws {
        try session.setActive(active, options: notifyOthers ? .notifyOthersOnDeactivation : [])
    }
}
#endif

/// One owner plays audio at a time. Playback takes the device's playback
/// category only while playing, never over a call or recording, and gives the
/// earlier category back when paused or closed.
@MainActor
final class OCMediaPlaybackSession {
    #if os(iOS)
    static let shared = OCMediaPlaybackSession(session: OCDevicePlaybackSession())
    #else
    static let shared = OCMediaPlaybackSession(session: nil)
    #endif

    private let session: (any OCPlaybackAudioSession)?
    private weak var owner: AnyObject?
    private var pauseOwner: (() -> Void)?
    private var restore: (() -> Void)?

    init(session: (any OCPlaybackAudioSession)?) {
        self.session = session
    }

    /// Records whether this owner is playing. A refused start leaves the
    /// session alone and returns false so the player can stop again.
    @discardableResult
    func update(owner: AnyObject, playing: Bool, pause: @escaping () -> Void) -> Bool {
        if playing {
            do {
                try begin(owner, pause: pause)
                return true
            } catch {
                return false
            }
        }
        end(owner)
        return true
    }

    func begin(_ owner: AnyObject, pause: @escaping () -> Void) throws {
        if self.owner === owner {
            pauseOwner = pause
            return
        }
        if self.owner != nil {
            let stop = pauseOwner
            pauseOwner = nil
            stop?()
            finish()
        }
        try activate()
        self.owner = owner
        pauseOwner = pause
    }

    func end(_ owner: AnyObject) {
        guard self.owner === owner else { return }
        finish()
    }

    /// Stops whichever player is active, for example before dictation records.
    func pauseActive() {
        let stop = pauseOwner
        stop?()
    }

    private func finish() {
        owner = nil
        pauseOwner = nil
        let restore = self.restore
        self.restore = nil
        restore?()
    }

    private func activate() throws {
        guard let session else { return }
        let original = session.state
        // A call or dictation owns the session until it finishes.
        guard original.category != "record", original.category != "playAndRecord",
              original.category != "multiRoute", original.mode != OCPlaybackSessionState.voiceChatMode else {
            throw OCMediaPlaybackError.microphoneInUse
        }
        func restoreOriginal() {
            guard session.state.category == OCPlaybackSessionState.playbackCategory,
                  session.state.mode == OCPlaybackSessionState.defaultMode,
                  session.state.options == 0 else { return }
            try? session.setCategory(original.category, mode: original.mode, options: original.options)
        }
        try session.setCategory(OCPlaybackSessionState.playbackCategory,
                                mode: OCPlaybackSessionState.defaultMode, options: 0)
        do {
            try session.setActive(true, notifyOthers: false)
        } catch {
            restoreOriginal()
            throw error
        }
        restore = {
            guard session.state.category == OCPlaybackSessionState.playbackCategory,
                  session.state.mode == OCPlaybackSessionState.defaultMode,
                  session.state.options == 0 else { return }
            try? session.setActive(false, notifyOthers: true)
            try? session.setCategory(original.category, mode: original.mode, options: original.options)
        }
    }
}
