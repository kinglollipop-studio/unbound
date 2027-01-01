import SwiftUI
import UserNotifications
import WatchKit

/// Receives alert taps and Allow/Decline actions forwarded to the Watch app.
@MainActor
final class WatchNotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = WatchNotificationRouter()
    private var model: WatchModel?

    func attach(_ model: WatchModel) {
        self.model = model
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        OCApprovalNotifications.register()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let request = response.notification.request
        let action = OCApprovalAction(notificationActionIdentifier: response.actionIdentifier)
        let target = OCApprovalTarget(userInfo: request.content.userInfo)
        let isDefault = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let thread = request.content.threadIdentifier
        let notificationID = request.identifier
        Task { @MainActor in
            guard let model = WatchNotificationRouter.shared.model else {
                completionHandler()
                return
            }
            if let action {
                if let target {
                    let outcome = await model.performApprovalAction(target, action)
                    // Keep the alert while the request is still open; it is the reminder to try again.
                    if !outcome.stillOpen {
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationID])
                    }
                } else {
                    model.showApprovalFailure(String(localized: "This alert is missing its request. Open Unbound to answer."))
                }
            } else if isDefault {
                if let target {
                    completionHandler()
                    // Keep the reminder until the request is actually shown or known to be settled.
                    if await model.openApproval(target) {
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationID])
                    }
                    return
                }
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationID])
                if !thread.isEmpty {
                    model.path = [.chat(thread)]
                }
            }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }
}

/// The result of an alert action, shown without changing the approval screen's look.
struct WatchApprovalNoticeView: View {
    let model: WatchModel
    let notice: WatchApprovalNotice

    /// The same notice once the answer comes back, even while the sheet stays up.
    private var current: WatchApprovalNotice {
        if let latest = model.approvalNotice, latest.id == notice.id { return latest }
        return notice
    }

    var body: some View {
        let notice = current
        Group {
            if let outcome = notice.outcome {
                ScrollView {
                    VStack(spacing: 8) {
                        Image(systemName: outcome.symbol).font(.largeTitle)
                            .foregroundStyle(WatchStyle.muted).accessibilityHidden(true)
                        Text(verbatim: notice.otherServer ? String(localized: "Another server") : outcome.title).font(.headline)
                        Text(verbatim: notice.otherServer ? WatchModel.otherServer : outcome.detail).font(.footnote)
                            .foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
                        VStack(spacing: 6) {
                            if outcome.stillOpen, let target = notice.target {
                                Button(notice.otherServer ? "Connect again" : "Open request") {
                                    Task {
                                        if notice.otherServer { await model.connectAgain(for: target) }
                                        else { await model.openApproval(target) }
                                    }
                                }
                                .buttonStyle(WatchButtonStyle(kind: .main))
                            }
                            Button("Done") { model.approvalNotice = nil }
                                .buttonStyle(WatchButtonStyle(kind: outcome.stillOpen && notice.target != nil ? .plain : .main))
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Answering…").font(.headline)
                        Text(verbatim: "Sending your answer to OpenCode.").font(.footnote)
                            .foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
}
