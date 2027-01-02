import UserNotifications

/// Replaces the relay's generic banner with the message OpenCode encrypted for this
/// device. The generic banner stays when the message can't be opened, such as before
/// the first unlock after a restart.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let envelope = OCPushEnvelope(userInfo: request.content.userInfo),
              let identity = try? OCPushKeychain().loadEnrolled(deviceID: envelope.deviceID),
              let message = envelope.open(identity: identity), let summary = message.notificationBody,
              let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            return contentHandler(request.content)
        }
        if let title = message.notificationTitle, !title.isEmpty { content.title = title }
        content.body = summary
        if let sessionID = message.sessionID { content.threadIdentifier = sessionID }
        if message.isTimeSensitive { content.interruptionLevel = .timeSensitive }
        if let target = message.approvalTarget {
            let origin = try? OCPushKeychain().enrolledOrigin(deviceID: envelope.deviceID)
            let carried = OCApprovalTarget(
                conversationID: target.conversationID, sessionID: target.sessionID,
                requestID: target.requestID, kind: target.kind,
                directory: target.directory, origin: origin)
            content.userInfo[OCApprovalNotifications.targetKey] = carried.userInfo
            if target.kind == .permission {
                content.categoryIdentifier = OCApprovalNotifications.permissionCategory
            }
        }
        contentHandler(content)
    }
}
