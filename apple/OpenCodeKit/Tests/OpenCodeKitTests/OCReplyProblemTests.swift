import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCReplyProblemTests {
    private let eastern = TimeZone(identifier: "America/New_York")!
    private let english = Locale(identifier: "en_US")

    /// The shape of ChatGPT's refusal as stock OpenCode 2.6.7 keeps it.
    private let usedUp: OCValue = [
        "type": "provider.quota", "message": "The usage limit has been reached",
        "response": ["body": .string(#"{"type":"error","status_code":429,"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","resets_at":1799104978,"limit_window_minutes":10080}}"#)],
    ]

    private func reason(_ error: OCValue, _ provider: String? = nil) -> String? {
        // The system puts narrow spaces around AM and PM.
        OCActivityProblem.reason(error, provider: provider, locale: english, timeZone: eastern)?
            .replacingOccurrences(of: "\u{202f}", with: " ")
    }

    private func error(_ type: String, status: Int? = nil, message: String = "Refused", body: String? = nil) -> OCValue {
        var raw: [String: OCValue] = ["type": .string(type), "message": .string(message)]
        if let status { raw["status"] = .number(Decimal(status)) }
        if let body { raw["response"] = ["body": .string(body)] }
        return .object(raw)
    }

    @Test func chatGPTSaysWhichLimitAndWhenItResets() {
        let expected = "ChatGPT’s weekly limit is used up. It resets Monday, January 4 at 6:22 PM."
        #expect(reason(usedUp, "openai") == expected)
        // The entry that closes the turn names no model.
        #expect(reason(usedUp) == expected)
    }

    @Test func otherLimitsNameOnlyTheProvider() {
        let claude = error("provider.quota", body: #"{"status":"rejected","resetsAt":1799104978,"rateLimitType":"seven_day"}"#)
        #expect(reason(claude, "claude-agent") == "Claude Agent’s limit is used up.")
        #expect(reason(error("provider.quota", status: 429), "openrouter") == "OpenRouter’s limit is used up.")
        #expect(reason(error("provider.chatgpt-limit"), "openai") == "ChatGPT’s limit is used up.")
    }

    @Test func signInTooManyRequestsAndOverload() {
        #expect(reason(error("provider.auth", status: 401), "anthropic") == "Anthropic needs you to sign in again.")
        #expect(reason(error("provider.rate-limit", status: 429), "openai") == "OpenAI is getting too many requests. Try again shortly.")
        let overloaded = error("provider.internal", body: #"{"type":"error","error":{"type":"service_unavailable_error","code":"server_is_overloaded"}}"#)
        #expect(reason(overloaded, "openai") == "OpenAI is overloaded. Try again shortly.")
    }

    @Test func otherFailuresStayAsTheyWere() {
        #expect(reason(error("provider.transport", message: "WebSocket closed with code 1012"), "openai") == nil)
        #expect(reason(error("provider.content-filter"), "openai") == nil)
        #expect(reason(error("provider.internal"), "openai") == nil)
        #expect(reason(error("provider.internal", status: 503), "openai") == "The service couldn’t complete the request.")
        #expect(reason(error("provider.auth", status: 403), "openai") == "Access was denied.")
        // With nobody to name, it says nothing new.
        #expect(reason(error("provider.quota")) == nil)
    }

    @Test func theClosingEntryDoesNotRepeatTheReply() throws {
        func row(_ type: String, _ id: String, _ error: OCValue = .null) throws -> OCMessage {
            var raw: [String: OCValue] = ["id": .string(id), "type": .string(type), "time": ["created": 1]]
            if type == "assistant" { raw["model"] = ["providerID": "openai", "id": "gpt"] }
            if error != .null { raw["error"] = error }
            if type == "idle" { raw["outcome"] = "failed" }
            return try OCMessage(raw: .object(raw))
        }
        let limited = error("provider.quota")
        let idle = try row("idle", "msg_3", limited)
        let said = try [row("user", "msg_1"), row("assistant", "msg_2", limited), idle]
        #expect(OCActivityProblem.closing(idle, in: said) == nil)
        let alone = try [row("assistant", "msg_0"), row("user", "msg_1"), idle]
        #expect(OCActivityProblem.closing(idle, in: alone) == nil)
        let unsaid = try [row("user", "msg_1"), row("assistant", "msg_2"), idle]
        #expect(OCActivityProblem.closing(idle, in: unsaid) == "OpenAI’s limit is used up.")
    }
}