import Foundation
import Testing
@testable import OpenCodeKit

@Test func modelProvidersReadAsPeopleNameThem() {
    #expect(OCProviderName.title("omlx") == "oMLX")
    #expect(OCProviderName.title("google-ai-plan", reported: "google-ai-plan") == "Google AI Plan")
    #expect(OCProviderName.title("openai", reported: "openai") == "OpenAI")
    #expect(OCProviderName.title("openai", reported: "Work account") == "Work account")
    // An ID that the owner made up stays as written.
    #expect(OCProviderName.title("studio-2") == "studio-2")
    #expect(OCProviderName.symbol("omlx") == "desktopcomputer")
    #expect(OCProviderName.symbol("anthropic") == "cloud")
}

@Test func aScheduleNeedsANameAndAPrompt() {
    var draft = OCScheduleDraft()
    #expect(!draft.ready)
    draft.name = "Morning summary"
    draft.prompt = " \n"
    #expect(!draft.ready)
    draft.prompt = "Summarize what changed."
    #expect(draft.ready)
}

@MainActor @Test func onlyMarkdownFilesOpenAsReadingPages() {
    #expect(OCMarkdownPage.covers("Brief.md"))
    #expect(OCMarkdownPage.covers("NOTES.MARKDOWN"))
    #expect(!OCMarkdownPage.covers("Brief.md.swift"))
    #expect(!OCMarkdownPage.covers("README"))
}
