import Foundation

/// Why a model provider refused a reply, when the error says so clearly.
extension OCActivityProblem {
    static func provider(of message: OCMessage) -> String? {
        OCModelReference(native: message.raw["model"])?.providerID
    }

    static func providerReason(_ error: OCValue, provider: String?, locale: Locale = .current,
                               timeZone: TimeZone = .current) -> String? {
        let body = error["response"]["body"].string
        let refusal = body.flatMap { try? JSONDecoder().decode(OCValue.self, from: Data($0.utf8)) }?["error"] ?? .null
        // ChatGPT's own refusal also says which limit it was and when it resets.
        let chatGPT = (provider == nil || provider == "openai") && refusal["type"] == "usage_limit_reached"
        let name = provider.map { OCProviderName.title($0) }
        switch error["type"].string {
        case "provider.quota", "provider.chatgpt-limit", "provider.chatgpt-workspace-limit":
            if chatGPT { return chatGPTLimit(refusal, locale: locale, timeZone: timeZone) }
            if error["type"] != "provider.quota" { return String(localized: "ChatGPT’s limit is used up.") }
            return name.map { String(localized: "\($0)’s limit is used up.") }
        case "provider.auth" where error["status"].int != 403:
            return name.map { String(localized: "\($0) needs you to sign in again.") }
        case "provider.rate-limit":
            return name.map { String(localized: "\($0) is getting too many requests. Try again shortly.") }
        case "provider.internal":
            let overloaded = error["status"].int == 529 || [body, error["message"].string].contains {
                $0?.localizedCaseInsensitiveContains("overloaded") == true
            }
            return overloaded ? name.map { String(localized: "\($0) is overloaded. Try again shortly.") } : nil
        default:
            return nil
        }
    }

    /// The line that closes a failed turn. It doesn't repeat what the reply above already says.
    static func closing(_ idle: OCMessage, in rows: [OCMessage]) -> String? {
        let error = idle.raw["error"]
        let reply = rows.prefix { $0.id != idle.id }.last { $0.type == "assistant" || $0.type == "user" }
        let provider = reply.flatMap { Self.provider(of: $0) }
        if let reply, reply.raw["error"] != .null, providerReason(error, provider: provider) != nil { return nil }
        return reason(error, provider: provider)
    }

    private static func chatGPTLimit(_ refusal: OCValue, locale: Locale, timeZone: TimeZone) -> String {
        let used = switch refusal["limit_window_minutes"].int {
        case 10_080: String(localized: "ChatGPT’s weekly limit is used up.")
        case 300: String(localized: "ChatGPT’s 5-hour limit is used up.")
        default: String(localized: "ChatGPT’s limit is used up.")
        }
        guard let seconds = refusal["resets_at"].int else { return used }
        var style = Date.FormatStyle.dateTime.weekday(.wide).month(.wide).day().hour().minute()
        style.locale = locale
        style.timeZone = timeZone
        let when = Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(style)
        return used + " " + String(localized: "It resets \(when).")
    }
}