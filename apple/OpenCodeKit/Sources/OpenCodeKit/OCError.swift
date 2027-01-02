import Foundation

/// What a model provider refused or failed, as OpenCode reports a typed ProviderRequestError.
/// Only the classification is kept; provider messages may repeat request details.
struct OCProviderRequestFailure: Equatable, Sendable {
    let providerID: String?
    let reason: String
    let status: Int?
}

struct OCError: LocalizedError, Sendable {
    let status: Int?
    let errorDescription: String?
    let rpcUnavailable: Bool
    let rpcMethodMissing: Bool
    /// The folder a request named no longer exists on the server.
    let folderMissing: Bool
    let serverReason: String?
    let unavailableService: String?
    /// OpenCode confirmed the artifact record is gone.
    let artifactMissing: Bool
    let messageMissing: Bool
    /// The server named this exact session in a typed refusal.
    let missingSessionID: String?
    /// OpenCode no longer has this permission request.
    let permissionMissing: Bool
    let promptRejected: Bool
    /// OpenCode answered this prompt POST with an error response.
    let promptRequestFailed: Bool
    /// Creating the task's session was refused before any prompt was sent.
    let sessionCreationRefused: Bool
    /// Artifacts proved this exact review decision never reached native admission.
    let reviewNotAdmitted: Bool
    let providerRequest: OCProviderRequestFailure?
    init(_ message: String, status: Int? = nil, rpcUnavailable: Bool = false, folderMissing: Bool = false,
         serverReason: String? = nil, unavailableService: String? = nil, artifactMissing: Bool = false,
         messageMissing: Bool = false, missingSessionID: String? = nil, permissionMissing: Bool = false, promptRejected: Bool = false,
         promptRequestFailed: Bool = false, sessionCreationRefused: Bool = false,
         reviewNotAdmitted: Bool = false, rpcMethodMissing: Bool = false,
         providerRequest: OCProviderRequestFailure? = nil) {
        self.status = status
        self.rpcUnavailable = rpcUnavailable
        self.rpcMethodMissing = rpcMethodMissing
        self.folderMissing = folderMissing
        self.serverReason = serverReason
        self.unavailableService = unavailableService
        self.artifactMissing = artifactMissing
        self.messageMissing = messageMissing
        self.missingSessionID = missingSessionID
        self.permissionMissing = permissionMissing
        self.promptRejected = promptRejected
        self.promptRequestFailed = promptRequestFailed
        self.sessionCreationRefused = sessionCreationRefused
        self.reviewNotAdmitted = reviewNotAdmitted
        self.providerRequest = providerRequest
        errorDescription = message
    }
}

extension Error {
    /// Apple's networking reports that this request could not have reached OpenCode.
    ///
    /// These failures happen before any HTTP request bytes are sent: no usable route or
    /// interface, DNS did not resolve the host, TCP could not connect, or a local policy
    /// blocked the connection. Timeouts, dropped connections and cancellation can happen
    /// after a request was sent, so they stay uncertain. Through the Tailscale route the
    /// request first reaches the app's local CONNECT proxy; when that proxy cannot be
    /// reached these codes still prove no request reached OpenCode. Once the proxy is
    /// connected, a failed upstream attempt surfaces as a lost connection and stays
    /// uncertain.
    var provesRequestWasNotSent: Bool {
        guard let error = self as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
             .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return true
        default:
            return false
        }
    }
}

extension OCError {
    /// A timeout can be transient. A provider's own refusal or limit is not a dropped connection.
    var providerRefusal: Bool {
        guard let providerRequest else { return false }
        guard let status = providerRequest.status else {
            return providerRequest.reason == "authentication" || providerRequest.reason == "rate_limit"
        }
        return (400..<500).contains(status) && status != 408
    }

    /// OpenCode refused this prompt POST attempt itself, rather than failing after
    /// admission or refusing a call to another endpoint.
    var promptRefusal: Bool {
        if promptRejected { return true }
        guard let status, (400..<500).contains(status), status != 408, status != 429 else { return false }
        return promptRequestFailed
    }
}
