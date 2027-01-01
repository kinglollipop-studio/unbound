import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private func option(_ provider: String, context: Int, input: Int? = nil, output: Int = 0, id: String = "model") throws -> OCModelOption {
    var limit: [String: OCValue] = ["context": .number(Decimal(context)), "output": .number(Decimal(output))]
    limit["input"] = input.map { .number(Decimal($0)) }
    return try #require(OCModelOption(native: [
        "providerID": .string(provider), "id": .string(id), "enabled": true, "limit": .object(limit)
    ]))
}

@Test func theSmallerNativeLimitIsTheWindow() throws {
    #expect(try option("openai", context: 400_000, input: 272_000, output: 128_000).limit?.window == 272_000)
    #expect(try option("claude-agent", context: 432_000, input: 936_000).limit?.window == 432_000)
    #expect(try option("fixture", context: 0).limit?.window == nil)
    #expect(OCModelOption(native: ["providerID": "fixture", "id": "model", "enabled": true])?.limit == nil)
}

@Test func aWindowIsWrittenOnlyToItsModelLimit() throws {
    let claude = OCContextWindow(option: try option("claude-agent", context: 432_000, output: 64_000), configured: [:])
    let edit = claude.edit(1_000_000)
    #expect(edit.path == ["providers", "claude-agent", "models", "model", "limit"])
    #expect(edit.value == ["context": 1_000_000])

    // OpenAI's cap sets both limits, so both have to change, with room left for the reply.
    let astra = OCContextWindow(option: try option("openai", context: 400_000, input: 272_000, output: 128_000), configured: [:])
    #expect(astra.edit(500_000).value == ["input": 500_000, "context": 628_000])

    let local: OCValue = ["providers": ["omlx": ["models": ["model": ["limit": ["context": 262_144, "output": 65_536]]]]]]
    let omlx = OCContextWindow(option: try option("omlx", context: 262_144, output: 65_536), configured: local)
    #expect(omlx.edit(65_536).value == ["context": 65_536, "output": 65_536])
    #expect(!omlx.canReset)
    let studio: OCValue = ["providers": ["lmstudio": ["settings": ["baseURL": "http://127.0.0.1:1234"],
                                                      "models": ["model": ["limit": ["context": 65_536]]]]]]
    let discovered = OCContextWindow(option: try option("lmstudio", context: 65_536), configured: studio)
    #expect(discovered.isSet && discovered.canReset)
}

@Test func removingAWindowKeepsOtherSettingsAndLeavesNoEmptyEntries() throws {
    let model = try option("openai", context: 628_000, input: 500_000, output: 128_000)
    let limit: OCValue = ["input": 500_000, "context": 628_000]
    func removal(_ configured: OCValue) -> (path: [String], value: OCValue?) {
        OCContextWindow(option: model, configured: configured).edit(nil)
    }
    let alone = removal(["model": "openai/model", "providers": ["openai": ["models": ["model": ["limit": limit]]]]])
    #expect(alone.path == ["providers"] && alone.value == nil)

    let named = removal(["providers": ["openai": ["models": ["model": ["name": "Mine", "limit": limit]]]]])
    #expect(named.path == ["providers", "openai", "models", "model", "limit"] && named.value == nil)

    let sibling = removal(["providers": ["openai": ["models": ["model": ["limit": limit], "other": ["name": "Other"]]]]])
    #expect(sibling.path == ["providers", "openai", "models", "model"] && sibling.value == nil)

    let output = removal(["providers": ["openai": ["models": ["model": [
        "limit": ["input": 500_000, "context": 628_000, "output": 128_000]
    ]]]]])
    #expect(output.path.last == "limit" && output.value == ["output": 128_000])
}

@Test func savedWindowsAreConfirmedAgainstTheConfiguration() throws {
    let window = OCContextWindow(option: try option("openai", context: 400_000, input: 272_000, output: 128_000), configured: [:])
    let saved: OCValue = ["providers": ["openai": ["models": ["model": ["limit": ["input": 500_000, "context": 628_000]]]]]]
    #expect(window.matches(500_000, in: saved))
    #expect(!window.matches(272_000, in: saved))
    #expect(!window.matches(nil, in: saved))
    #expect(window.matches(nil, in: [:]))
}

@Test func offeredAmountsFollowTheModel() throws {
    #expect(OCContextWindow(option: try option("claude-agent", context: 432_000), configured: [:]).presets == [200_000, 1_000_000])
    #expect(OCContextWindow(option: try option("anthropic", context: 200_000), configured: [:]).presets.isEmpty)
    #expect(OCContextWindow(option: try option("omlx", context: 262_144), configured: [:]).presets == [65_536, 131_072])
    let set: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["context": 200_000]]]]]]
    let lowered = OCContextWindow(option: try option("claude-agent", context: 200_000), configured: set)
    #expect(lowered.isSet && lowered.canReset && lowered.presets == [200_000, 1_000_000])
    let localSet: OCValue = ["providers": ["omlx": ["models": ["model": ["limit": ["context": 131_072]]]]]]
    let local = OCContextWindow(option: try option("omlx", context: 131_072), configured: localSet, main: [:])
    #expect(local.isSet && local.canReset && local.presets == [65_536, 131_072, 262_144])
}

@Test func shorteningMatchesOpenCodesReserve() throws {
    let model = try option("claude-agent", context: 432_000)
    let window = OCContextWindow(option: model, configured: [:])
    #expect(window.shortensAt(432_000) == 367_200)
    #expect(window.shortensAt(64_000) == 48_000)
    #expect(OCContextWindow(option: model, configured: ["compaction": ["buffer": 8_000]]).shortensAt(432_000) == nil)
    #expect(OCContextWindow(option: model, configured: ["compaction": ["auto": false]]).shortensAt(432_000) == nil)
}

@Test func typedAmountsAcceptCommonForms() {
    #expect(OCContextWindow.parse("131,072") == 131_072)
    #expect(OCContextWindow.parse("128k") == 128_000)
    #expect(OCContextWindow.parse(" 1.5M ") == 1_500_000)
    for text in ["", "K", "abc", "1000", "99M", "-200000", "1.2.3M"] { #expect(OCContextWindow.parse(text) == nil) }
    #expect(OCContextWindow.short(65_536) == "64K")
    #expect(OCContextWindow.short(131_072) == "128K")
    #expect(OCContextWindow.short(262_144) == "256K")
    #expect(OCContextWindow.short(1_048_576) == "1M")
    #expect(OCContextWindow.short(128_000) == "128K")
    #expect(OCContextWindow.short(200_000) == "200K")
    #expect(OCContextWindow.short(1_000_000) == "1M")
}

@Test func menuShowsExactTokenCountsWhenShortLabelsCollide() throws {
    let window = OCContextWindow(option: try option("omlx", context: 128_000), configured: [:], main: [:], full: 262_144)
    #expect(window.amounts == [262_144, 131_072, 128_000, 65_536])
    #expect(window.amounts.map(window.amountTitle) == ["256K", 131_072.formatted(), 128_000.formatted(), "64K"])
}

@Test func aProjectKeepsItsOwnWindowAndCanGoBackToTheMainSettings() throws {
    let limit: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["context": 200_000]]]]]]
    let model = try option("claude-agent", context: 200_000, output: 64_000)
    let inherited = OCContextWindow(option: model, configured: [:], main: limit)
    #expect(!inherited.isSet && inherited.canReset)
    // The amount in the main settings must not hide the larger one.
    #expect(inherited.presets == [1_000_000])
    #expect(inherited.edit(1_000_000).path == ["providers", "claude-agent", "models", "model", "limit"])
    let input: OCValue = ["providers": ["claude-agent": ["models": ["model": [
        "limit": ["input": 200_000, "context": 264_000, "output": 64_000]
    ]]]]]
    let reserve: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["output": 128_000]]]]]]
    let projectReserve = OCContextWindow(option: model, configured: reserve, main: input)
    #expect(projectReserve.edit(200_000).value == ["input": 200_000, "context": 328_000, "output": 128_000])
    let own = OCContextWindow(option: model, configured: limit, main: [:])
    #expect(own.isSet && own.canReset)
    #expect(own.edit(nil).path == ["providers"] && own.edit(nil).value == nil)
    #expect(OCContextWindow(option: model, configured: [:], main: ["compaction": ["auto": false]]).shortensAt(200_000) == nil)
    #expect(OCContextWindow(option: model, configured: ["compaction": ["auto": true]],
                            main: ["compaction": ["auto": false]]).shortensAt(200_000) == 170_000)
}

@Test func menuAmountsFollowFullWindowLocalProvidersCustomValuesAndUnknownLimits() throws {
    let million = try option("claude-agent", context: 1_000_000)
    #expect(OCContextWindow(option: million, configured: [:], main: [:], full: 1_000_000).amounts == [1_000_000, 400_000, 200_000])

    // A custom amount in use stays in the list in descending order without duplicating presets.
    let custom = try option("claude-agent", context: 300_000)
    #expect(OCContextWindow(option: custom, configured: [:], main: [:], full: 1_000_000).amounts == [1_000_000, 400_000, 300_000, 200_000])

    // ChatGPT-like model: context 400K, input 272K, output 128K.
    let chatgpt = try option("openai", context: 400_000, input: 272_000, output: 128_000)
    let chatgptWindow = OCContextWindow(option: chatgpt, configured: [:], main: [:], full: 272_000)
    #expect(chatgptWindow.amounts == [272_000, 200_000])
    #expect(chatgptWindow.edit(200_000).value == ["input": 200_000, "context": 328_000])
    let savedChatGPT: OCValue = ["providers": ["openai": ["models": ["model": ["limit": ["input": 200_000, "context": 328_000]]]]]]
    #expect(chatgptWindow.matches(200_000, in: savedChatGPT))
    let loweredChatGPT = try option("openai", context: 328_000, input: 200_000, output: 128_000)
    let resetChatGPT = OCContextWindow(option: loweredChatGPT, configured: savedChatGPT, main: [:], full: 272_000).edit(nil)
    #expect(resetChatGPT.path == ["providers"] && resetChatGPT.value == nil)

    // Main settings holding a smaller amount than the model's own.
    let mainLimit: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["context": 300_000]]]]]]
    let cappedByMain = OCContextWindow(option: custom, configured: [:], main: mainLimit, full: 300_000)
    #expect(cappedByMain.mainIsSet)
    #expect(cappedByMain.amounts == [300_000, 200_000])
    let projectLimit: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["context": 600_000]]]]]]
    let raisedAboveMain = OCContextWindow(option: custom, configured: projectLimit, main: mainLimit, full: 300_000)
    #expect(raisedAboveMain.amounts == [600_000, 300_000, 200_000])
    let outputOnlyMain: OCValue = ["providers": ["claude-agent": ["models": ["model": ["limit": ["output": 64_000]]]]]]
    #expect(!OCContextWindow(option: million, configured: [:], main: outputOnlyMain, full: 1_000_000).mainIsSet)
    #expect(!OCContextWindow(option: million, configured: [:], main: nil, full: 1_000_000).mainIsSet)

    // Local models use 1,024-based steps.
    let local256 = try option("omlx", context: 262_144)
    #expect(OCContextWindow(option: local256, configured: [:], main: [:], full: 262_144).amounts == [262_144, 131_072, 65_536])
    let local128 = try option("omlx", context: 131_072)
    #expect(OCContextWindow(option: local128, configured: [:], main: [:], full: 131_072).amounts == [131_072, 65_536])
    let localCustom = try option("omlx", context: 98_304)
    #expect(OCContextWindow(option: localCustom, configured: [:], main: [:], full: 131_072).amounts == [131_072, 98_304, 65_536])

    // Unknown window.
    let unknownCloud = try option("claude-agent", context: 0)
    #expect(OCContextWindow(option: unknownCloud, configured: [:], main: [:], full: nil).amounts == [1_000_000, 400_000, 200_000])
    let unknownCloudCustom = try option("claude-agent", context: 150_000)
    #expect(OCContextWindow(option: unknownCloudCustom, configured: [:], main: [:], full: nil).amounts == [1_000_000, 400_000, 200_000, 150_000])
    let unknownLocal = try option("omlx", context: 0)
    #expect(OCContextWindow(option: unknownLocal, configured: [:], main: [:], full: nil).amounts == [262_144, 131_072, 65_536])
    #expect(OCContextWindow(option: localCustom, configured: [:], main: [:], full: nil).amounts == [262_144, 131_072, 98_304, 65_536])
}

@Suite(.serialized)
struct OCContextWindowClientTests {
    @MainActor @Test func contextListKeepsCachedAmountsAndShowsTheErrorUntilItCanRefresh() async throws {
        let client = OCModelClient(api: try makeAPI()), directory = ContextWindowWire.project
        let changes = OCCatalogChanges(), main = ContextWindowWire.mainDirectory
        func trigger(_ refresh: Int = 0, editing: Bool = false) -> OCCatalogRead<Int>? {
            OCContextWindowList.readTrigger(refresh, editing: editing, catalogs: changes, directory: directory, including: main)
        }
        let before = trigger()
        #expect(before != nil && trigger(editing: true) == nil && trigger(1) != before)
        ContextWindowWire.state.withLock {
            $0 = .init(mainModels: [Self.nativeModel("omlx", context: 262_144)])
        }
        let cached = try await client.preferences(directory: directory)
        ContextWindowWire.state.withLock { $0.failModelRead = true }
        let failed = await OCContextWindowList.read(using: client, directory: directory, forProject: false, keeping: cached)
        #expect(failed.error != nil && failed.preferences?.global.models.first?.limit?.window == 262_144)

        #expect(changes.enqueue("server.connected", directory: nil))
        changes.publish()
        let afterReconnect = trigger()
        #expect(afterReconnect != before)
        #expect(changes.enqueue("model.updated", directory: main))
        changes.publish()
        #expect(trigger() != afterReconnect)
        ContextWindowWire.state.withLock {
            $0.failModelRead = false
            $0.mainModels = [Self.nativeModel("omlx", context: 131_072)]
        }
        let refreshed = await OCContextWindowList.read(using: client, directory: directory, forProject: false, keeping: failed.preferences)
        #expect(refreshed.error == nil && refreshed.preferences?.global.models.first?.limit?.window == 131_072)
    }

    @MainActor @Test func quickMenuClearsAnOverrideThatMatchesTheMainSettings() async throws {
        let client = OCModelClient(api: try makeAPI())
        let limit = Data(#"{"providers":{"claude-agent":{"models":{"model":{"limit":{"input":200000,"context":264000}}}}}}"#.utf8)
        let native = Self.nativeModel("claude-agent", context: 264_000, input: 200_000, output: 64_000)
        ContextWindowWire.state.withLock {
            $0 = .init(mainFile: limit, projectFile: limit, mainModels: [native], projectModels: [native])
        }
        let model = try option("claude-agent", context: 264_000, input: 200_000, output: 64_000)
        let (_, settings) = try await client.contextWindow(model, project: ContextWindowWire.project)
        let panel = OCComposerPanel()
        panel.model = .init(key: model.id, window: model.limit?.window)
        panel.window = settings
        #expect(settings.isSet && settings.mainIsSet && settings.full == panel.tokens)
        #expect(!panel.isWindowSelected(200_000))

        panel.want(.window(model: model.id, tokens: 128_000))
        panel.want(panel.windowChoice(200_000, model: model.id))
        #expect(panel.isWindowSelected(200_000))
        panel.want(panel.windowChoice(200_000, model: model.id))
        let choice = try #require(panel.nextWanted())
        #expect(choice == .window(model: model.id, tokens: nil))
        panel.saving = choice
        #expect(panel.windowChoice(200_000, model: model.id) == .window(model: model.id, tokens: nil, repairing: true))
        guard case .window(_, let tokens, let repairing) = choice else { return }
        _ = try await client.setProjectContextWindow(tokens, option: model, project: ContextWindowWire.project, repairing: repairing)
        let saved = try #require(ContextWindowWire.state.withLock { $0.projectFile })
        #expect(try OCJSONDocument(saved).value["providers"] == .null)
        #expect(ContextWindowWire.state.withLock { $0.mainFile } == limit)
    }

    @Test func aProviderOnlyTheProjectHasIsNotLookedForInTheMainSettings() async throws {
        let client = OCModelClient(api: try makeAPI())
        let added = Data(#"{"providers":{"claude-agent":{"package":"example","models":{"model":{"limit":{"context":200000}}}}}}"#.utf8)
        ContextWindowWire.state.withLock {
            $0 = .init(projectFile: added, projectModels: [Self.nativeModel("claude-agent", context: 200_000, output: 64_000)])
        }
        let (_, loaded) = try await client.contextWindow(option("claude-agent", context: 200_000, output: 64_000),
                                                         project: ContextWindowWire.project)
        #expect(loaded.full == nil && loaded.main != nil)
        #expect(loaded.limit?.window == 200_000)
        #expect(ContextWindowWire.state.withLock { $0.mainModelReads } == 0)
    }

    @Test func aProjectInTheMainSettingsFolderHasNoAmountOfItsOwn() async throws {
        let client = OCModelClient(api: try makeAPI())
        ContextWindowWire.state.withLock {
            $0 = .init(mainModels: [Self.nativeModel("claude-agent", context: 200_000, output: 64_000)])
        }
        let (_, loaded) = try await client.contextWindow(option("claude-agent", context: 200_000, output: 64_000),
                                                         project: ContextWindowWire.mainDirectory)
        #expect(loaded.main == nil)
    }

    @Test(arguments: [true, false]) func tasksInARepositoryGetTheProjectsWindow(on: Bool) async throws {
        let api = try makeAPI(), client = OCModelClient(api: api)
        let references = Data(#"""
        {"references":{"a":{"path":"/copies/one","description":"GitHub repository me/one. Shared copy."},
        "b":{"path":"/copies/two","description":"GitHub repository me/two. Shared copy."},
        "c":{"path":"/copies/missing","description":"GitHub repository me/three. Shared copy."}}}
        """#.utf8)
        let rows = OCProjectRepositories.rows(in: try OCJSONDocument(references))
        #expect(rows.count == 3)
        let model = try option("claude-agent", context: 1_000_000, output: 64_000)
        let native = Self.nativeModel("claude-agent", context: 1_000_000, output: 64_000)
        let main = Data((on ? #"{"experimental":{"project_overlay":true}}"# : "{}").utf8)
        let kept = Data(#"{"model":"claude-agent/model"}"#.utf8)
        ContextWindowWire.state.withLock {
            $0 = .init(mainFile: main, projectFile: references, taskFiles: ["project/second/opencode.jsonc": kept],
                       mainModels: [native], projectModels: [native])
        }
        let (file, settings) = try await client.contextWindow(model, project: ContextWindowWire.project)
        let saved = try await client.setContextWindow(400_000, settings: settings, file: file)
        var files = ContextWindowWire.state.withLock { $0.taskFiles }
        guard on else {
            #expect(files == ["project/second/opencode.jsonc": kept])
            return
        }
        #expect(files.count == 2)
        for data in files.values { #expect(settings.matches(400_000, in: try OCJSONDocument(data).value)) }

        try await client.setContextWindow(nil, settings: settings, file: saved)
        files = ContextWindowWire.state.withLock { $0.taskFiles }
        let second = try OCJSONDocument(try #require(files["project/second/opencode.jsonc"])).value
        #expect(second["providers"] == .null && second["model"] == "claude-agent/model")
    }

    @MainActor @Test func retryFinishesTaskOverlaysAfterTheProjectReportsTheSavedPreset() async throws {
        let client = OCModelClient(api: try makeAPI())
        let project = Data(#"""
        {"references":{"a":{"path":"/copies/one","description":"GitHub repository me/one. Shared copy."},
        "b":{"path":"/copies/two","description":"GitHub repository me/two. Shared copy."}}}
        """#.utf8)
        let first = "project/first/opencode.jsonc", second = "project/second/opencode.jsonc"
        let model = try option("claude-agent", context: 400_000)
        let native = Self.nativeModel("claude-agent", context: 400_000)
        ContextWindowWire.state.withLock {
            $0 = .init(mainFile: Data(#"{"experimental":{"project_overlay":true}}"#.utf8), projectFile: project,
                       mainModels: [native], projectModels: [native], failTaskWrite: second)
        }
        let (file, settings) = try await client.contextWindow(model, project: ContextWindowWire.project)
        #expect(settings.presets.contains(1_000_000))
        let changes = OCContextWindowChanges()
        let source = try await client.contextWindowFiles(project: ContextWindowWire.project)
        changes.remember(source, readAt: changes.revision)
        await #expect(throws: OCError.self) {
            _ = try await client.setContextWindow(1_000_000, settings: settings, file: file) { saved, before in
                changes.saved(saved, replacing: before, option: model)
            }
        }
        #expect(changes.settings(for: model, project: ContextWindowWire.project)?.limit?.window == 1_000_000)
        let partial = ContextWindowWire.state.withLock { $0 }
        #expect(partial.taskFiles[first] != nil && partial.taskFiles[second] == nil)
        let written = try #require(partial.projectFile)
        #expect(settings.matches(1_000_000, in: try OCJSONDocument(written).value))

        ContextWindowWire.state.withLock {
            $0.failTaskWrite = nil
            $0.projectModels = [Self.nativeModel("claude-agent", context: 1_000_000)]
        }
        try await client.retryContextWindow(1_000_000, option: model, project: ContextWindowWire.project, reviewed: file)
        let saved = ContextWindowWire.state.withLock { $0 }
        #expect(saved.projectWrites == 1 && saved.taskFiles[first] == partial.taskFiles[first])
        let overlay = try #require(saved.taskFiles[second])
        #expect(settings.matches(1_000_000, in: try OCJSONDocument(overlay).value))
    }

    @Test func conflictRefreshKeepsTheSavedContextWindowAvailableForOverlayRetry() async throws {
        let client = OCModelClient(api: try makeAPI()), project = ContextWindowWire.project
        let source = Data(#"{"references":{"a":{"path":"/copies/one","description":"GitHub repository me/one. Shared copy."}}}"#.utf8)
        let model = try option("claude-agent", context: 400_000)
        let native = Self.nativeModel("claude-agent", context: 400_000)
        ContextWindowWire.state.withLock {
            $0 = .init(mainFile: Data(#"{"experimental":{"project_overlay":true}}"#.utf8), projectFile: source,
                       mainModels: [native], projectModels: [native])
        }
        let (reviewed, settings) = try await client.contextWindow(model, project: project)
        let edit = settings.edit(1_000_000)
        let updated = try reviewed.document.editing(edit.path, value: edit.value)
        ContextWindowWire.state.withLock {
            $0.projectFile = updated
            $0.projectModels = [Self.nativeModel("claude-agent", context: 1_000_000)]
        }
        await #expect(throws: OCContextWindowConflict.self) {
            _ = try await client.setContextWindow(1_000_000, settings: settings, file: reviewed)
        }

        let (freshFile, freshSettings) = try await client.contextWindow(model, project: project)
        #expect(freshSettings.limit?.window == 1_000_000)
        let retry = try #require(OCContextWindowPage.retryAfterRefresh(1_000_000, file: freshFile, settings: freshSettings))
        #expect(retry.file == freshFile && retry.file != reviewed)
        try await client.retryContextWindow(retry.window, option: model, project: project, reviewed: retry.file)

        let result = ContextWindowWire.state.withLock { $0 }
        #expect(result.projectWrites == 0 && result.projectFile == updated)
        let overlay = try #require(result.taskFiles["project/first/opencode.jsonc"])
        #expect(settings.matches(1_000_000, in: try OCJSONDocument(overlay).value))
    }

    @MainActor @Test(arguments: [false, true]) func selectingTheReportedPresetOnlyRepairsTheStillSavedAmount(stale: Bool) async throws {
        let client = OCModelClient(api: try makeAPI()), project = ContextWindowWire.project
        let saved = Data(#"""
        {"providers":{"claude-agent":{"models":{"model":{"limit":{"context":1000000}}}}},
        "references":{"a":{"path":"/copies/one","description":"GitHub repository me/one. Shared copy."}}}
        """#.utf8)
        let model = try option("claude-agent", context: 1_000_000)
        ContextWindowWire.state.withLock {
            $0 = .init(mainFile: Data(#"{"experimental":{"project_overlay":true}}"#.utf8), projectFile: saved,
                       mainModels: [Self.nativeModel("claude-agent", context: 400_000)],
                       projectModels: [Self.nativeModel("claude-agent", context: 1_000_000)])
        }
        let (file, settings) = try await client.contextWindow(model, project: project)
        let panel = OCComposerPanel()
        panel.model = .init(key: model.id, window: model.limit?.window)
        panel.window = settings
        #expect(panel.isWindowSelected(1_000_000))
        panel.want(panel.windowChoice(1_000_000, model: model.id))
        let choice = try #require(panel.nextWanted())
        try #require(choice == .window(model: model.id, tokens: 1_000_000, repairing: true))
        guard case .window(_, let tokens, let repairing) = choice else { return }

        if stale {
            let edit = settings.edit(200_000)
            let newer = try file.document.editing(edit.path, value: edit.value)
            ContextWindowWire.state.withLock { $0.projectFile = newer }
            await #expect(throws: OCContextWindowConflict.self) {
                _ = try await client.setProjectContextWindow(tokens, option: model, project: project, repairing: repairing)
            }
            let result = ContextWindowWire.state.withLock { $0 }
            #expect(result.projectWrites == 0 && result.projectFile == newer && result.taskFiles.isEmpty)
            return
        }

        _ = try await client.setProjectContextWindow(tokens, option: model, project: project, repairing: repairing)
        let result = ContextWindowWire.state.withLock { $0 }
        #expect(result.projectWrites == 0 && result.projectFile == saved)
        let overlay = try #require(result.taskFiles["project/first/opencode.jsonc"])
        #expect(settings.matches(1_000_000, in: try OCJSONDocument(overlay).value))
    }

    @Test(arguments: [false, true]) func aContextWindowConflictRequiresAFreshReview(retrying: Bool) async throws {
        let client = OCModelClient(api: try makeAPI()), project = ContextWindowWire.project
        let native = Self.nativeModel("claude-agent", context: 400_000)
        let model = try option("claude-agent", context: 400_000)
        ContextWindowWire.state.withLock {
            $0 = .init(projectFile: Data("{}".utf8), mainModels: [native], projectModels: [native])
        }
        let (reviewed, settings) = try await client.contextWindow(model, project: project)
        let updated = Data(#"{"compaction":{"auto":false}}"#.utf8)
        ContextWindowWire.state.withLock { $0.projectFile = updated }

        await #expect(throws: OCContextWindowConflict.self) {
            if retrying { try await client.retryContextWindow(200_000, option: model, project: project, reviewed: reviewed) }
            else { _ = try await client.setContextWindow(200_000, settings: settings, file: reviewed) }
        }
        let (freshFile, freshSettings) = try await client.contextWindow(model, project: project)
        #expect(freshFile.original == updated)
        #expect(ContextWindowWire.state.withLock { $0.projectWrites } == 0)
        let saved = try await client.setContextWindow(200_000, settings: freshSettings, file: freshFile)
        let config = try saved.document.value
        #expect(freshSettings.matches(200_000, in: config) && config["compaction"]["auto"] == false)
    }

    @Test func contextWindowReadsFullFromMainFolderAndHandlesResetAndChatGPTLimits() async throws {
        let client = OCModelClient(api: try makeAPI())
        let project = ContextWindowWire.project

        // Project sets 200K while main folder reports 1M.
        let projectFile = Data("{\"providers\":{\"claude-agent\":{\"models\":{\"model\":{\"limit\":{\"context\":200000}}}}}}\n".utf8)
        ContextWindowWire.state.withLock {
            $0 = .init(
                mainFile: Data("{}".utf8),
                projectFile: projectFile,
                mainModels: [Self.nativeModel("claude-agent", context: 1_000_000, output: 64_000)],
                projectModels: [Self.nativeModel("claude-agent", context: 200_000, output: 64_000)],
                mainLoads: 2
            )
        }
        let stale = try option("claude-agent", context: 1_000_000, output: 64_000)
        let (file, initial) = try await client.contextWindow(stale, project: project)
        #expect(initial.full == nil && initial.limit?.window == 200_000)
        #expect(ContextWindowWire.state.withLock { $0.mainModelReads } == 0)
        // The panel can learn the main model's own amount separately, without delaying the editor.
        let main = ContextWindowWire.mainDirectory
        let missing = try await client.reportedContextModel(stale.id, in: main)
        #expect(missing == nil)
        ContextWindowWire.state.withLock { $0.mainLoads = 0 }
        let reported = try await client.reportedContextModel(stale.id, in: main)
        let loaded = OCContextWindow(option: stale, configured: initial.configured, main: initial.main,
                                     mainReported: reported?.limit)
        #expect(loaded.full == 1_000_000)
        #expect(loaded.limit?.window == 200_000)
        #expect(loaded.isSet && !loaded.mainIsSet)
        #expect(loaded.amounts == [1_000_000, 400_000, 200_000])

        let reset = try await client.setContextWindow(nil, settings: loaded, file: file)
        #expect(try reset.document.value == [:])

        // Main amount smaller than model's own (300K in main), with custom 250K in project.
        let mainSmall = Data("{\"providers\":{\"claude-agent\":{\"models\":{\"model\":{\"limit\":{\"context\":300000}}}}}}\n".utf8)
        let projectCustom = Data("{\"providers\":{\"claude-agent\":{\"models\":{\"model\":{\"limit\":{\"context\":250000}}}}}}\n".utf8)
        ContextWindowWire.state.withLock {
            $0 = .init(
                mainFile: mainSmall,
                projectFile: projectCustom,
                mainModels: [Self.nativeModel("claude-agent", context: 300_000, output: 64_000)],
                projectModels: [Self.nativeModel("claude-agent", context: 250_000, output: 64_000)]
            )
        }
        let (_, capped) = try await client.contextWindow(stale, project: project)
        #expect(capped.full == 300_000)
        #expect(capped.limit?.window == 250_000)
        #expect(capped.mainIsSet && capped.isSet)
        #expect(capped.amounts == [300_000, 250_000, 200_000])

        // ChatGPT-like model (context 400K, input 272K, output 128K) keeps both limits right on write and leaves no empty entries on reset.
        ContextWindowWire.state.withLock {
            $0 = .init(
                mainFile: Data("{}".utf8),
                projectFile: nil,
                mainModels: [Self.nativeModel("openai", context: 400_000, input: 272_000, output: 128_000)],
                projectModels: [Self.nativeModel("openai", context: 400_000, input: 272_000, output: 128_000)]
            )
        }
        let chatgpt = try option("openai", context: 400_000, input: 272_000, output: 128_000)
        let (emptyFile, initialChatGPT) = try await client.contextWindow(chatgpt, project: project)
        let reportedChatGPT = try await client.reportedContextModel(chatgpt.id, in: main)
        let chatgptSettings = OCContextWindow(option: chatgpt, configured: initialChatGPT.configured,
                                              main: initialChatGPT.main, mainReported: reportedChatGPT?.limit)
        #expect(chatgptSettings.full == 272_000 && !chatgptSettings.mainIsSet)
        #expect(chatgptSettings.amounts == [272_000, 200_000])
        let written = try await client.setContextWindow(200_000, settings: chatgptSettings, file: emptyFile)
        #expect(try written.document.value["providers"]["openai"]["models"]["model"]["limit"]
                == ["input": 200_000, "context": 328_000])
        ContextWindowWire.state.withLock {
            $0.projectModels = [Self.nativeModel("openai", context: 328_000, input: 200_000, output: 128_000)]
        }
        let (reopenedFile, reopened) = try await client.contextWindow(chatgpt, project: project)
        #expect(reopened.limit?.window == 200_000 && reopened.isSet)
        #expect(reopened.edit(250_000).value == ["input": 250_000, "context": 378_000])
        let cleared = try await client.setContextWindow(nil, settings: reopened, file: reopenedFile)
        #expect(try cleared.document.value == [:])

        // Unknown window at main settings folder.
        ContextWindowWire.state.withLock {
            $0 = .init(
                mainFile: Data("{}".utf8),
                projectFile: nil,
                mainModels: [Self.nativeModel("claude-agent", context: 0)],
                projectModels: [Self.nativeModel("claude-agent", context: 0)]
            )
        }
        let unknown = try option("claude-agent", context: 0)
        let (_, unknownSettings) = try await client.contextWindow(unknown, project: project)
        #expect(unknownSettings.full == nil && unknownSettings.limit?.window == nil)
        #expect(unknownSettings.amounts == [1_000_000, 400_000, 200_000])
    }

    @MainActor @Test func listShowsTheSavedAmountWhileOpenCodeStillReportsTheOldWindow() async throws {
        let client = OCModelClient(api: try makeAPI()), directory = ContextWindowWire.mainDirectory
        let stale = Self.nativeModel("claude-agent", context: 500_000, input: 500_000, output: 64_000)
        let saved = Data(#"{"providers":{"claude-agent":{"models":{"model":{"limit":{"input":432000,"context":496000}}}}}}"#.utf8)
        ContextWindowWire.state.withLock { $0 = .init(mainFile: saved, mainModels: [stale]) }
        let read = await OCContextWindowList.read(using: client, directory: directory, forProject: false, keeping: nil)
        let preferences = try #require(read.preferences)
        let option = try #require(preferences.global.models.first)
        let settings = OCContextWindow(option: option, configured: preferences.configured)
        #expect(OCContextWindowList.contextValue(settings, forProject: false) == "432K")
    }

    @MainActor @Test func aVerifiedResetDoesNotReuseTheRemovedCatalogAmount() async throws {
        let client = OCModelClient(api: try makeAPI()), changes = OCContextWindowChanges()
        let stale = try option("claude-agent", context: 500_000, input: 500_000)
        let old = Data(#"{"providers":{"claude-agent":{"models":{"model":{"limit":{"input":432000,"context":496000}}}}}}"#.utf8)
        ContextWindowWire.state.withLock { $0 = .init(mainFile: old, mainLoads: 100) }
        let before = try await client.contextWindowFiles(project: nil)
        let stamp = changes.revision
        changes.remember(before, readAt: stamp)
        let window = try #require(changes.settings(for: stale, project: nil))
        #expect(window.limit?.window == 432_000)

        let saved = try await client.setContextWindow(nil, settings: window, file: before.file)
        changes.saved(saved, replacing: window, option: stale)
        changes.remember(before, readAt: stamp) // An earlier file read must not undo the receipt.
        let clearing = try #require(changes.settings(for: stale, project: nil))
        #expect(clearing.limit?.window == nil)
        #expect(OCContextWindowList.contextValue(clearing, forProject: false) == "OpenCode’s choice")
        let current = try option("claude-agent", context: 264_000, input: 200_000)
        #expect(changes.settings(for: current, project: nil)?.limit?.window == 200_000)
    }

    @Test func anotherContextEditorOpensWithoutWaitingForMissingCatalogRows() async throws {
        let client = OCModelClient(api: try makeAPI())
        let stale = try option("claude-agent", context: 500_000, input: 500_000, output: 64_000)
        let saved = Data(#"{"providers":{"claude-agent":{"models":{"model":{"limit":{"input":200000,"context":264000}}}}}}"#.utf8)
        ContextWindowWire.state.withLock { $0 = .init(mainFile: saved, mainLoads: 100) }
        let (_, settings) = try await client.contextWindow(stale)
        #expect(settings.limit?.window == 200_000)
        #expect(ContextWindowWire.state.withLock { $0.mainModelReads } == 0)
    }

    @Test func threeSuccessiveWritesUseTheLatestFileWhileTheCatalogIsHeld() async throws {
        let client = OCModelClient(api: try makeAPI())
        let models = ["terra", "sol", "astra"]
        let amounts = [200_000, 432_000, 432_000]
        ContextWindowWire.state.withLock { $0 = .init(mainLoads: 100, freezeMainConfig: true) }
        for (id, amount) in zip(models, amounts) {
            let model = try option("claude-agent", context: 500_000, input: 500_000, output: 64_000, id: id)
            let (file, settings) = try await client.contextWindow(model)
            _ = try await client.setContextWindow(amount, settings: settings, file: file)
        }
        let saved = try #require(ContextWindowWire.state.withLock { $0.mainFile })
        let document = try OCJSONDocument(saved).value
        #expect(models.map { document["providers"]["claude-agent"]["models"][$0]["limit"]["input"].int } == amounts)
        #expect(ContextWindowWire.state.withLock { $0.mainModelReads } == 0)
    }

    @MainActor @Test func aPendingProjectResetDoesNotShowTheOldNumberAsTheDefault() throws {
        let model = try option("claude-agent", context: 432_000)
        let panel = OCComposerPanel()
        panel.model = .init(key: model.id, window: 432_000)
        panel.window = OCContextWindow(option: model, configured: [
            "providers": ["claude-agent": ["models": ["model": ["limit": ["context": 432_000]]]]]
        ], main: [:])
        #expect(panel.tokens == 432_000)
        panel.want(.window(model: model.id, tokens: nil))
        #expect(panel.tokens == nil)
    }

    @Test(arguments: [403, 204]) func anUnverifiedWriteLeavesTheRealAmountAvailableWhileReloadIsHeld(status: Int) async throws {
        let client = OCModelClient(api: try makeAPI())
        let model = try option("claude-agent", context: 500_000, input: 500_000, output: 64_000)
        let saved = Data(#"{"providers":{"claude-agent":{"models":{"model":{"limit":{"input":200000,"context":264000}}}}}}"#.utf8)
        ContextWindowWire.state.withLock { $0 = .init(mainFile: saved, failModelRead: true, mainWriteRejection: status) }
        let (file, settings) = try await client.contextWindow(model)
        await #expect(throws: OCError.self) { _ = try await client.setContextWindow(432_000, settings: settings, file: file) }
        let (actual, actualSettings) = try await client.contextWindow(model)
        #expect(actual.original == saved && actualSettings.limit?.window == 200_000)
        #expect(actualSettings.edit(432_000).value == ["input": 432_000, "context": 496_000])
    }

    private static func nativeModel(_ provider: String, context: Int, input: Int? = nil, output: Int = 0) -> OCValue {
        var limit: [String: OCValue] = ["context": .number(Decimal(context)), "output": .number(Decimal(output))]
        limit["input"] = input.map { .number(Decimal($0)) }
        return ["providerID": .string(provider), "id": "model", "enabled": true, "limit": .object(limit)]
    }

    private func makeAPI() throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ContextWindowWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://context-window.invalid")),
                         token: "fixture-only", transport: URLSession(configuration: config))
    }
}

private final class ContextWindowWire: URLProtocol {
    struct State: Sendable {
        var mainFile: Data? = Data("{}".utf8)
        var projectFile: Data?
        /// OpenCode's personal folders, by their path under the main one.
        var taskFiles: [String: Data] = [:]
        var mainModels: [OCValue] = []
        var projectModels: [OCValue] = []
        /// Answers that leave the main folder's model out, because it still loads.
        var mainLoads = 0
        var mainModelReads = 0
        var failModelRead = false
        var failTaskWrite: String?
        var projectWrites = 0
        var freezeMainConfig = false
        var mainWriteRejection: Int?
    }

    static let mainDirectory = "/fixture/.config/opencode"
    static let project = "/fixture/project"
    static let state = Mutex(State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "context-window.invalid",
              let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let directory = query.first { $0.name == "location[directory]" }?.value
        let body = requestBody()
        let (status, bytes) = Self.state.withLock { state -> (Int, Data) in
            switch (method, url.path) {
            case ("GET", "/api/config"):
                var entries: [OCValue] = []
                if let mainFile = state.mainFile, let info = try? OCJSONDocument(mainFile).value {
                    entries.append(["type": "document", "path": .string(Self.mainDirectory + "/opencode.jsonc"), "info": state.freezeMainConfig ? [:] : info])
                } else {
                    entries.append(["type": "directory", "path": .string(Self.mainDirectory)])
                }
                if directory == Self.project, let projectFile = state.projectFile,
                   let info = try? OCJSONDocument(projectFile).value {
                    entries.append(["type": "document", "path": .string(Self.project + "/opencode.jsonc"), "info": info])
                }
                return (200, Self.json(.array(entries)))
            case ("GET", "/api/location"):
                let ids = [Self.project: "global", "/copies/one": "first", "/copies/two": "second"]
                guard let id = directory.flatMap({ ids[$0] }) else { return (404, Data()) }
                return (200, Self.json(["project": ["id": .string(id)]]))
            case ("GET", let path) where path.hasPrefix("/api/fs/read/project/") && directory == Self.mainDirectory:
                let file = state.taskFiles[String(path.dropFirst("/api/fs/read/".count))]
                return file.map { (200, $0) } ?? (404, Data())
            case ("POST", "/api/experimental/fs/write") where directory == Self.mainDirectory:
                if query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")), let body {
                    if let rejection = state.mainWriteRejection { return (rejection, Data()) }
                    state.mainFile = body
                    return (204, Data())
                }
                guard let path = query.first(where: { $0.name == "path" })?.value, path.hasPrefix("project/"),
                      let body else { return (400, Data()) }
                if path == state.failTaskWrite { return (503, Data()) }
                state.taskFiles[path] = body
                return (204, Data())
            case ("GET", "/api/fs/read/opencode.jsonc"):
                let file = directory == Self.mainDirectory ? state.mainFile : state.projectFile
                return file.map { (200, $0) } ?? (404, Data())
            case ("GET", "/api/fs/read/opencode.json"):
                return (404, Data())
            case ("POST", "/api/experimental/fs/write"):
                guard directory == Self.project,
                      query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")),
                      let body else { return (400, Data()) }
                state.projectFile = body
                state.projectWrites += 1
                return (204, Data())
            case ("GET", "/api/model"):
                guard let directory else { return (400, Data()) }
                if state.failModelRead { return (503, Data()) }
                var rows = directory == Self.mainDirectory ? state.mainModels : state.projectModels
                if directory == Self.mainDirectory { state.mainModelReads += 1 }
                if directory == Self.mainDirectory, state.mainLoads > 0 { state.mainLoads -= 1; rows = [] }
                return (200, Self.json(["location": ["directory": .string(directory)], "data": .array(rows)]))
            case ("GET", "/api/model/default"), ("GET", "/api/agent"):
                guard let directory else { return (400, Data()) }
                return (200, Self.json(["location": ["directory": .string(directory)], "data": url.path == "/api/agent" ? [] : .null]))
            default:
                return (404, Data())
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ value: OCValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            result.append(contentsOf: buffer.prefix(read))
        }
        return result
    }
}
