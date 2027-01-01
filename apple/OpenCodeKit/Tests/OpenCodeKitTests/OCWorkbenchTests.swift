import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Test func modelPickerOnlyOffersPullToRefreshWhenItCanAwaitARead() async throws {
    var picker = OCModelChoiceSheet(title: "Model", models: [], selected: nil, automaticTitle: nil, profile: "fixture") { _ in }
    #expect(picker.pullToRefresh == nil)
    picker.retry = {}
    #expect(picker.pullToRefresh == nil)

    let completed = Mutex(false)
    picker.refresh = {
        try? await Task.sleep(for: .milliseconds(30))
        completed.withLock { $0 = true }
    }
    let refresh = try #require(picker.pullToRefresh)
    await refresh()
    #expect(completed.withLock { $0 })
}

@Test func artifactsAndComputerCanOpenBeforeAConversationIsSelected() {
    #expect(DuetTab.make.isSidebarPlace && DuetTab.sessions.isSidebarPlace)
    #expect(!DuetTab.chat.isSidebarPlace && !DuetTab.tasks.isSidebarPlace)
}

@Test func modelBrowserDoesNotSubstituteFavoritesOrRepeatRows() throws {
    let a = try #require(OCModelOption(native: ["providerID":"studio", "id":"a", "name":"Local text", "enabled":true]))
    let b = try #require(OCModelOption(native: ["providerID":"studio", "id":"b", "name":"Code", "enabled":true]))
    let c = try #require(OCModelOption(native: ["providerID":"other", "id":"b", "name":"Code", "enabled":true]))
    let favorites = Set(["studio/b", "disconnected/x"])
    let all = OCModelGroup.sections([a,b,b,c], search:"", favorites:favorites)
    #expect(all.map(\.provider) == [nil, "other", "studio"])
    #expect(all.flatMap(\.options) == [b,c,a])
    #expect(OCModelGroup.sections([a,b,c], search:" CODE  Studio ", favorites:favorites).flatMap(\.options) == [b])
    #expect(OCModelGroup.sections([a], search:"disconnected", favorites:favorites).isEmpty)
    #expect(OCModelGroup.sections([], search:"", favorites:favorites).isEmpty)
}

@Test func stagingAnArtifactPreservesTheExistingDraftAndFiles() {
    let attachment = OCComposeFile(name:"ideas.md",mime:"text/markdown",data:Data("Keep".utf8))
    var draft = OCDraftFile(text:"Prior requirements",files:[attachment])
    draft.appendIdea(" \n")
    #expect(draft.text == "Prior requirements")
    draft.appendIdea(" Make a page.\n")
    #expect(draft.text == "Prior requirements\n\nMake a page.")
    #expect(draft.files == [attachment])
    #expect(draft.pending == nil)
}

@Test func scheduleEditorBuildsOnlyCurrentSessionPrompts() throws {
    let now = Date(timeIntervalSince1970:1_800_000_000)
    var draft = OCScheduleDraft()
    #expect(throws:OCError.self) { try draft.payload(sessionID:"ses_project",now:now) }
    draft.name = "  Project review "
    draft.prompt = "Summarize project changes."
    draft.frequency = .once
    draft.date = now
    #expect(throws:OCError.self) { try draft.payload(sessionID:"ses_project",now:now) }
    draft.date = now.addingTimeInterval(300)
    draft.timeZone = "America/New_York"
    for kind in OCScheduleDraft.Frequency.allCases {
        draft.frequency = kind
        let data = try draft.payload(sessionID:"ses_project",now:now)
        #expect(data["action"]["type"] == "prompt")
        #expect(data["action"]["to"]["session"] == "ses_project")
        #expect(data["sessionID"] == "ses_project")
        #expect(data["trigger"]["tz"] == "America/New_York")
        #expect(data["name"] == "Project review")
        let field = switch kind {
        case .once: "at"
        case .interval: "every"
        case .daily, .weekdays, .weekly, .cron: "cron"
        }
        #expect(data["trigger"]["type"].string == field)
        #expect(data["trigger"][field].string != nil)
    }
}

@Test func scheduleListRefusesDuplicateAndCrossChannelResults() throws {
    let row: OCValue = ["id":"aut_example","sessionID":"ses_one","name":"Morning check","status":"active",
                        "trigger":["type":"every","every":"1 day"],"action":["type":"prompt","prompt":"Look ahead."],
                        "nextDueAt":1_790_900_120_000]
    let result = try OCScheduleItem.list(["data":[row]],sessionID:"ses_one")
    #expect(result.map(\.id) == ["aut_example"])
    #expect(result.first?.next == Date(timeIntervalSince1970:1_790_900_120))
    #expect(throws:OCError.self) { try OCScheduleItem.list(["data":[row,row]],sessionID:"ses_one") }
    #expect(throws:OCError.self) { try OCScheduleItem.list(["data":[row]],sessionID:"ses_two") }
}

@MainActor @Test func messageBoxShowsTheContextAmountChosenForThisModel() {
    let panel = OCComposerPanel()
    panel.model = .init(name: "First", key: "studio/first", effort: "low", efforts: ["low", "medium", "high"], window: 200_000, ready: true)
    #expect(panel.tokens == 200_000)
    panel.want(.window(model: "studio/first", tokens: 400_000))
    #expect(panel.tokens == 400_000)
    // A choice for another model says nothing about this one.
    panel.model.key = "studio/second"
    #expect(panel.tokens == 200_000)
}

@MainActor @Test func messageBoxSavesTheLatestAmountForEachModel() {
    let panel = OCComposerPanel()
    panel.want(.window(model: "studio/first", tokens: 200_000))
    panel.want(.window(model: "studio/first", tokens: 400_000))
    panel.want(.window(model: "studio/second", tokens: 100_000))
    #expect(panel.wanted == [.window(model: "studio/first", tokens: 400_000),
                             .window(model: "studio/second", tokens: 100_000)])
    #expect(panel.nextWanted() == .window(model: "studio/first", tokens: 400_000))
    #expect(panel.wanted.count == 1)
    panel.saving = .window(model: "studio/first", tokens: 400_000)
    panel.reset()
    #expect(panel.wanted.isEmpty && panel.saving == nil)
}

@MainActor @Test func messageBoxPanelAlwaysOpensAtItsStart() {
    let panel = OCComposerPanel()
    panel.open = true
    panel.page = .models
    panel.open = false
    #expect(panel.page == .models)
    panel.open = true
    #expect(panel.page == .menu)
}

@MainActor @Test func customContextStaysInTheEditorUntilItsSaveSucceeds() {
    let panel = OCComposerPanel()
    panel.page = .amount
    let page = panel.pageID
    let choice = OCComposerPanel.Choice.window(model: "studio/first", tokens: 128_000)
    panel.saveAmount(128_000, model: "studio/first")
    #expect(panel.page == .amount && panel.amountChoice == choice)
    #expect(panel.nextWanted() == choice)

    panel.finishAmount(from: page, problem: "Connection lost.")
    #expect(panel.page == .amount && panel.amountProblem == "Connection lost.")
    #expect(panel.pageID == page && panel.amountChoice == nil)

    panel.saveAmount(128_000, model: "studio/first")
    #expect(panel.amountProblem == nil && panel.nextWanted() == choice)
    panel.finishAmount(from: page)
    #expect(panel.page == .menu && panel.amountChoice == nil)
}

@MainActor @Test func lateModelOrAgentSaveLeavesTheCustomContextEditorInPlace() {
    let panel = OCComposerPanel()
    panel.open = true
    panel.page = .models
    let picker = panel.pageID
    panel.page = .menu
    panel.page = .amount
    let editor = panel.pageID

    panel.finishModelChoice(from: picker)
    #expect(panel.page == .amount && panel.pageID == editor)

    panel.page = .models
    panel.finishModelChoice(from: picker)
    #expect(panel.page == .models)
    panel.finishModelChoice(from: panel.pageID)
    #expect(panel.page == .menu)
}

@Test func chatListsTheProjectsModelsFirstAndEachOnce() throws {
    let options = try ["one", "two", "three"].map { id in
        try #require(OCModelOption(native: ["id": .string(id), "providerID": "studio", "name": .string(id), "enabled": true]))
    }
    let all = OCModelGroup.forChat(options, used: ["studio/two", "studio/gone"], search: "", favorites: ["studio/two", "studio/three"])
    #expect(all.used.map(\.id) == ["studio/two"])
    #expect(all.others.map(\.id).first == "studio/three")
    #expect(Set(all.others.map(\.id)) == ["studio/one", "studio/three"])
    let found = OCModelGroup.forChat(options, used: ["studio/two"], search: "one", favorites: [])
    #expect(found.used.isEmpty && found.others.map(\.id) == ["studio/one"])
}

@Test func stepDetailsShowTheCommandThenItsResult() throws {
    let step = try #require(OCToolCard(raw: ["id": "one", "name": "bash", "state": [
        "status": "completed", "input": ["command": "npm test"], "content": [["type": "text", "text": "3 passed\n"]],
    ]]))
    #expect(step.transcript == "$ npm test\n\n3 passed")
    let failed = try #require(OCToolCard(raw: ["id": "two", "name": "read", "state": [
        "status": "error", "input": [:], "error": ["type": "unknown", "message": "File not found"],
    ]]))
    #expect(failed.transcript == "File not found")
}

@Test func longStepOutputStartsShort() {
    let log = (1...40).map(String.init).joined(separator: "\n")
    #expect(OCStepDetails.opening(log)?.split(separator: "\n").count == 14)
    #expect(OCStepDetails.opening("one\ntwo") == nil)
    #expect(OCStepDetails.opening(String(repeating: "x", count: 5_000))?.count == 1_200)
}

@Test func expandedStepOutputShowsWhenItReachesTheLimit() {
    let limit = String(repeating: "x", count: 20_000)
    let long = limit + "The end."
    let preview = OCStepDetails.display(long, whole: false)
    #expect(preview.action == "Show more" && preview.capped)
    let expanded = OCStepDetails.display(long, whole: true)
    #expect(expanded.text == limit && expanded.capped && expanded.action == "Show less")
    #expect(OCStepDetails.display(limit, whole: false).action == "Show all")
    #expect(!OCStepDetails.display(limit, whole: true).capped)
}
