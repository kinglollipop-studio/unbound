#if os(macOS)
import AppKit
import OpenCodeKit

@MainActor
final class OCMacApplicationDelegate: NSObject, NSApplicationDelegate {
    private var app: OpenCodeApplication?

    func application(makeVoicePeer: @escaping @MainActor () -> any OCLiveAudioPeer) -> OpenCodeApplication {
        if let app { return app }
        let app = OpenCodeApplication(makeVoicePeer: makeVoicePeer)
        self.app = app
        return app
    }

    func applicationWillTerminate(_ notification: Notification) {
        app?.stop()
    }
}
#endif
