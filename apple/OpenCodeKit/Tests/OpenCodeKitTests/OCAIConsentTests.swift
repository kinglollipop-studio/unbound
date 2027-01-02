import Testing
import Foundation
@testable import OpenCodeKit

struct OCAIConsentTests {
    @Test func consentUsesTheExactSentenceAndButton() {
        #expect(OCAIConsent.statement == "Your server sends your messages, files and recordings to the AI services set up on it.")
        #expect(OCAIConsent.buttonTitle == "Allow and connect")
    }

    @Test func namesAreTrimmedUniqueAndNeverInvented() {
        #expect(OCAIConsent.normalized(["  OpenAI ", "", "openai", "Anthropic"]) == ["OpenAI", "Anthropic"])
        #expect(OCAIConsent.serviceLine([]) == nil)
        #expect(OCAIConsent.serviceLine(["  ", ""]) == nil)
        let line = OCAIConsent.serviceLine(["OpenAI", " Anthropic ", "openai"])
        #expect(line?.contains("OpenAI") == true)
        #expect(line?.contains("Anthropic") == true)
        #expect(line?.lowercased().components(separatedBy: "openai").count == 2)
    }

    @Test func onlyReadyProvidersReportedByTheServerAreNamed() {
        let unconfigured = OCProviderEntry(id: "openai", name: "OpenAI", integration: nil, available: true)
        let local = OCProviderEntry(id: "ollama", name: "Ollama", integration: nil, available: true, hasLocalModels: true)
        let appService = OCProviderEntry(id: "device-router", name: "Device Router", integration: nil, available: true, hasLocalModels: true)
        #expect(OCAIConsent.serviceNames(from: [unconfigured, local, appService]) == ["Ollama"])
    }
}
