import SwiftUI

@main
struct UnboundWatchApp: App {
    @State private var model: WatchModel
    @Environment(\.scenePhase) private var phase

    @MainActor
    init() {
        let model = WatchModel()
        _model = State(initialValue: model)
        WatchNotificationRouter.shared.attach(model)
        model.startPhoneHandoff()
    }

    var body: some Scene {
        WindowGroup {
            let request = model.faceVoiceDeadline
            WatchRoot(model: model)
                .tint(WatchStyle.spark)
                .preferredColorScheme(.dark)
                .onOpenURL { model.openFaceVoice($0) }
                .onChange(of: phase, initial: true) { previous, phase in
                    switch phase {
                    case .active:
                        model.faceVoiceSceneChanged(.active)
                    case .inactive:
                        model.faceVoiceSceneChanged(.inactive)
                    case .background:
                        if previous != phase { model.faceVoiceSceneChanged(.background) }
                    @unknown default:
                        model.faceVoiceSceneChanged(.background)
                    }
                }
                .task(id: request) {
                    if let request { await model.checkFaceVoice(request) }
                }
                .task(id: request) {
                    guard let request else { return }
                    do { try await Task.sleep(until: request) } catch { return }
                    model.expireFaceVoice(request)
                }
        }
    }
}

struct WatchRoot: View {
    @Bindable var model: WatchModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed

    // Always On can dim before the scene goes inactive.
    private var visible: Bool { phase == .active && !dimmed }

    /// The cover presents its own notice while a call is open.
    private var rootNotice: Binding<WatchApprovalNotice?> {
        Binding(get: { model.call == nil ? model.approvalNotice : nil },
                set: { model.approvalNotice = $0 })
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            Group {
                if model.api == nil { WatchLinkView(model: model) } else { WatchHome(model: model) }
            }
            .navigationTitle("Unbound")
            .navigationDestination(for: WatchPlace.self) { place in
                switch place {
                case .chat(let id): WatchChatView(model: model, sessionID: id)
                case .ask(let id): WatchAskView(model: model, askID: id)
                }
            }
        }
        .fullScreenCover(item: $model.call) { call in
            WatchCallView(model: model, call: call)
                // A live call covers the root, so its result notice belongs inside the cover.
                .sheet(item: $model.approvalNotice) { notice in
                    WatchApprovalNoticeView(model: model, notice: notice)
                        .preferredColorScheme(.dark)
                }
        }
        .sheet(item: rootNotice) { notice in
            WatchApprovalNoticeView(model: model, notice: notice)
                .preferredColorScheme(.dark)
        }
        .onChange(of: visible, initial: true) { _, visible in model.setForeground(visible) }
        .task(id: visible ? model.api?.scopeID : nil) {
            if visible { await model.runForeground() }
        }
    }
}
