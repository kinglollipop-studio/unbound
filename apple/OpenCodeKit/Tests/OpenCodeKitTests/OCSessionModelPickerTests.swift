import Testing
@testable import OpenCodeKit

@MainActor
struct OCSessionModelPickerTests {
    private let old = OCModelReference(providerID: "fixture", modelID: "original")
    private let first = OCModelReference(providerID: "fixture", modelID: "first")
    private let second = OCModelReference(providerID: "fixture", modelID: "second")
    private let last = OCModelReference(providerID: "fixture", modelID: "last")

    @Test func matchingTheProjectAgentUsesItsActualPrimaryAgentID() throws {
        let hidden = try #require(OCModelAgent(native: ["id": "hidden", "mode": "primary", "hidden": true]))
        let custom = try #require(OCModelAgent(native: ["id": "review", "name": "Release Review", "mode": "all"]))
        let build = try #require(OCModelAgent(native: ["id": "build", "mode": "primary"]))
        let catalog = OCModelCatalog(models: [], agents: [hidden, custom, build], nativeDefault: nil)

        let match = try #require(OCSessionModelPicker.projectAgentMatch(in: catalog, task: false))
        #expect(match.title == "Same as project (Release Review)")
        guard case .agent(let id) = match.selection else {
            Issue.record("Matching the project should select an explicit chat agent.")
            return
        }
        #expect(id == custom.id)
        #expect(OCSessionModelPicker.projectAgentMatch(in: nil, task: false) == nil)
    }

    @Test func modelAndEffortStayDistinctWhenTheModelAlreadyNamesAnEffort() throws {
        let option = try #require(OCModelOption(native: [
            "providerID": "fixture", "id": "first", "name": "Medium-ready", "variants": [["id": "medium"]], "enabled": true,
        ]))
        let catalog = OCModelCatalog(models: [option], agents: [], nativeDefault: nil)

        #expect(first.withVariant("medium").projectSettingsName(in: catalog) == "Medium-ready · Medium")
        #expect(first.withVariant("xhigh").projectSettingsName(in: catalog) == "Medium-ready · Extra high")
        #expect(first.projectSettingsName(in: catalog) == "Medium-ready · Default")
    }

    @Test func showsNewestChoiceWhileSavingAndSkipsTheSupersededTap() async throws {
        let original = try session(old), confirmed = try session(first), final = try session(last)
        let queue = OCSessionModelChanges()
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var sent: [OCModelReference] = []

        queue.choose(.init(model: first))
        #expect(queue.desired == first)
        let write = Task {
            defer { started.finish() }
            return await queue.save(session: original, isCurrent: { true }) { choice, expected in
                sent.append(choice.model)
                if choice.model == first {
                    #expect(expected == original)
                    started.yield(())
                    var gate = releases.makeAsyncIterator()
                    _ = await gate.next()
                    return confirmed
                }
                #expect(choice.model == last)
                #expect(expected == confirmed)
                return final
            }
        }

        var startsIterator = starts.makeAsyncIterator()
        _ = try #require(await startsIterator.next())
        queue.choose(.init(model: second))
        queue.choose(.init(model: last))
        #expect(queue.desired == last)
        #expect(sent == [first])

        release.finish()
        let result = try #require(await write.value)
        #expect(result.confirmed == final)
        #expect(result.failure == nil)
        #expect(sent == [first, last])
        #expect(queue.desired == nil)
    }

    @Test func failureRestoresTheLastConfirmedChoice() async throws {
        let original = try session(old), confirmed = try session(first)
        let queue = OCSessionModelChanges()
        queue.choose(.init(model: first))
        let result = try #require(await queue.save(session: original, isCurrent: { true }) { choice, expected in
            if choice.model == first {
                queue.choose(.init(model: last))
                return confirmed
            }
            #expect(expected == confirmed)
            throw OCError("Server rejected the choice.")
        })

        #expect(result.confirmed == confirmed)
        #expect(result.failure?.choice.model == last)
        #expect(result.failure?.expected == confirmed)
        #expect(result.failure?.choice.confirmingOnly == false)
        #expect(queue.desired == nil)
    }

    @Test func doneAppliesOnlyAnEditedEffortForTheCurrentDefault() throws {
        let inherited = try #require(OCModelDefault(native: first.native))
        var sheet = OCModelChoiceSheet(title: "Choose a model", models: [], selected: nil, automaticTitle: nil,
                                       profile: "fixture", nativeDefault: inherited, savesDefaultEffortOnDone: true) { _ in }
        let high = first.withVariant("high")
        let other = second.withVariant("medium")

        #expect(sheet.effortOnDone(kept: [high.key: high, other.key: other], reviewedDefault: first) == high)
        #expect(sheet.effortOnDone(kept: [other.key: other], reviewedDefault: first) == nil)
        #expect(sheet.effortOnDone(kept: [first.key: first], reviewedDefault: first) == nil)

        sheet.showsDefault = false
        #expect(sheet.effortOnDone(kept: [high.key: high], reviewedDefault: first) == nil)
        sheet.showsDefault = true
        sheet.savesDefaultEffortOnDone = false
        #expect(sheet.effortOnDone(kept: [high.key: high], reviewedDefault: first) == nil)
    }

    @Test func doneEditsTheLastAssistantModelNotTheNewFolderDefault() throws {
        let catalog = try inheritedCatalog()
        let earlier = try OCMessage(raw: ["id": "old", "type": "assistant", "model": second.native, "finish": "stop"])
        let latest = try OCMessage(raw: ["id": "step", "type": "assistant", "model": first.withVariant("medium").native])
        let switchNotice = try OCMessage(raw: ["id": "notice", "type": "model-switched", "model": second.native])
        let inherited = try #require(OCSessionModelPicker.inheritedChoice(
            in: catalog, rows: [earlier, latest, switchNotice], historyIsCurrent: true, historyMayBeIncomplete: true
        ))
        #expect(inherited.reference == first.withVariant("medium"))
        let sheet = OCModelChoiceSheet(title: "Choose a model", models: catalog.models, selected: nil, automaticTitle: nil,
                                       profile: "fixture", nativeDefault: inherited, savesDefaultEffortOnDone: true) { _ in }
        let high = first.withVariant("high")
        let other = second.withVariant("high")
        #expect(sheet.effortOnDone(kept: [other.key: other], reviewedDefault: nil) == nil)
        #expect(sheet.effortOnDone(kept: [high.key: high, other.key: other], reviewedDefault: second) == nil)
        #expect(sheet.effortOnDone(kept: [high.key: high, other.key: other], reviewedDefault: inherited.reference) == high)
    }

    @Test func noAssistantInCompleteLiveHistoryAllowsTheFolderDefault() throws {
        let catalog = try inheritedCatalog()
        let missingModel = try OCMessage(raw: ["id": "latest", "type": "assistant"])
        let unavailableModel = try OCMessage(raw: ["id": "latest", "type": "assistant", "model": old.native])
        #expect(OCSessionModelPicker.inheritedChoice(in: catalog, rows: [], historyIsCurrent: false, historyMayBeIncomplete: false) == nil)
        #expect(OCSessionModelPicker.inheritedChoice(in: catalog, rows: [], historyIsCurrent: true, historyMayBeIncomplete: true) == nil)
        #expect(OCSessionModelPicker.inheritedChoice(in: catalog, rows: [missingModel], historyIsCurrent: true, historyMayBeIncomplete: false) == nil)
        #expect(OCSessionModelPicker.inheritedChoice(in: catalog, rows: [unavailableModel], historyIsCurrent: true, historyMayBeIncomplete: false) == nil)
        #expect(OCSessionModelPicker.inheritedChoice(in: catalog, rows: [], historyIsCurrent: true, historyMayBeIncomplete: false)?.reference == second)
    }

    private func inheritedCatalog() throws -> OCModelCatalog {
        let variants: OCValue = [["id": "medium"], ["id": "high"]]
        let options = try [first, second].map { model in
            try #require(OCModelOption(native: [
                "providerID": .string(model.providerID), "id": .string(model.modelID), "enabled": true, "variants": variants,
            ]))
        }
        return .init(models: options, agents: [], nativeDefault: OCModelDefault(native: second.native))
    }

    @Test func repeatingTheDefaultModelEffortWhilePendingWritesOnlyOnce() async throws {
        let original = try OCSession(raw: ["id": "session", "location": ["directory": "/fixture"], "agent": "build"])
        let high = first.withVariant("high")
        var saved = original.raw
        saved["model"] = high.native
        let confirmed = try OCSession(raw: saved)
        let queue = OCSessionModelChanges()
        var writes: [OCModelReference] = []

        queue.choose(.init(model: high))
        let result = try #require(await queue.save(session: original, isCurrent: { true }) { choice, expected in
            #expect(expected == original)
            writes.append(choice.model)
            queue.choose(.init(model: high))
            return confirmed
        })

        #expect(writes == [high])
        #expect(result.confirmed == confirmed)
        #expect(result.failure == nil)
        #expect(queue.desired == nil)
    }

    @Test func unconfirmedWriteLeavesOnlyAReadOnlyRetry() async throws {
        let original = try session(old)
        let queue = OCSessionModelChanges()
        queue.choose(.init(model: first))
        let result = try #require(await queue.save(session: original, isCurrent: { true }) { choice, _ in
            #expect(choice.model == first)
            queue.choose(.init(model: last))
            throw OCModelClient.SessionSelectionUnconfirmed(cause: OCError("Connection lost."))
        })

        #expect(result.confirmed == nil)
        #expect(result.failure?.choice.model == first)
        #expect(result.failure?.choice.confirmingOnly == true)
        #expect(queue.desired == nil)
    }

    @Test func leavingTheScopeDropsTheResultAndDoesNotWriteTheQueuedChoice() async throws {
        let original = try session(old), confirmed = try session(first)
        let queue = OCSessionModelChanges()
        var isCurrent = true
        queue.choose(.init(model: first))
        let result = await queue.save(session: original, isCurrent: { isCurrent }) { choice, _ in
            #expect(choice.model == first)
            queue.choose(.init(model: last))
            isCurrent = false
            return confirmed
        }

        #expect(result == nil)
        #expect(queue.desired == nil)
    }

    @Test func aConfirmedEffortIsRememberedEvenIfTheNextChoiceChangesModel() async throws {
        let effort = old.withVariant("high")
        let original = try session(old), confirmedEffort = try session(effort), confirmedModel = try session(last)
        let queue = OCSessionModelChanges()
        queue.choose(.init(model: effort, remembersEffort: true))

        let result = try #require(await queue.save(session: original, isCurrent: { true }) { choice, expected in
            if choice.model == effort {
                #expect(expected == original)
                queue.choose(.init(model: last))
                return confirmedEffort
            }
            #expect(expected == confirmedEffort)
            return confirmedModel
        })
        #expect(result.confirmed == confirmedModel)
        #expect(result.savedEfforts == [effort])
    }

    private func session(_ model: OCModelReference) throws -> OCSession {
        try OCSession(raw: ["id": "session", "location": ["directory": "/fixture"], "model": model.native])
    }
}
