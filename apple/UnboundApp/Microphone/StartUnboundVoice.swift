import AppIntents
#if !UNBOUND_VOICE_WIDGET
import OpenCodeKit
#endif

struct StartUnboundVoice: AppIntent {
    static let title: LocalizedStringResource = "Start Unbound live voice"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !UNBOUND_VOICE_WIDGET
        if systemContext.currentMode == .foreground, !Task.isCancelled {
            OCVoiceShortcutLaunch.submit()
        }
        #endif
        return .result()
    }
}