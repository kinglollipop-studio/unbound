import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

private func edit(_ value: OCValue, key: String) throws -> OCSettingsEdit {
    try OCSettingsEdit(file: OCFile(directory: "/fixture", name: "opencode.jsonc", original: Data(try value.json().utf8)), key: key)
}

private func saved(_ edit: OCSettingsEdit, _ draft: OCValue?, _ schema: OCSettingsSchema) throws -> OCValue {
    let bytes = try #require(try edit.updatedBytes(draft, schema: schema, from: .controls))
    return try JSONDecoder().decode(OCValue.self, from: bytes)
}

@Test func everySettingHasAControl() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    var described = 0
    // Only what a plugin or a provider defines itself may be left to a general editor.
    let open: Set<String> = ["options", "settings", "body", "initialization", "metadata", "claims"]
    func check(_ item: OCValue, at path: [String], depth: Int) {
        guard depth < 9 else { return }
        described += 1
        switch schema.shape(item) {
        case .fields(let fields): for field in fields { check(field.schema, at: path + [field.name], depth: depth + 1) }
        case .entries(let entry): if entry != [:] { check(entry, at: path + ["*"], depth: depth + 1) }
        case .items(let entry): check(entry, at: path + ["[]"], depth: depth + 1)
        case .oneOf(let branches):
            #expect(!branches.isEmpty && branches.allSatisfy { !$0.title.isEmpty }, "\(path)")
            for branch in branches where branch.fixed == nil { check(branch.schema, at: path, depth: depth + 1) }
        case .anything: #expect(!open.isDisjoint(with: path), "\(path)")
        default: break
        }
    }
    for (key, item) in schema.properties { check(item, at: [key], depth: 0) }
    #expect(described > 200)
}

@Test func newEntriesSayWhatIsMissing() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let mcp = try #require(schema.properties["mcp"]), commands = try #require(schema.properties["commands"])
    #expect(schema.problem(["servers": ["docs": ["disabled": true]]], at: mcp, named: "Connections") != nil)
    #expect(schema.problem(["servers": ["docs": ["type": "remote", "url": ""]]], at: mcp, named: "Connections") == "Address is empty.")
    #expect(schema.problem(["servers": ["docs": ["type": "remote", "url": "https://docs.invalid", "headers": ["Authorization": .null]]]],
                           at: mcp, named: "Connections") == nil)
    #expect(schema.problem(["ship": ["description": "Ship it"]], at: commands, named: "Slash commands") == "What it says is missing.")
    // A connection starts on the web, and switching it keeps what still fits.
    let entry = try #require(mcp["properties"]["servers"].object["additionalProperties"])
    #expect(schema.start(entry)["type"] == "remote")
}

@Test func controlsKeepReplaceAndRemoveHiddenValues() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let mcp = try edit(["mcp": ["servers": ["docs": ["type": "remote", "url": "https://docs.invalid",
                                                       "headers": ["Authorization": "inert-a", "X-Team": "inert-b"]]]]], key: "mcp")
    var draft = try #require(mcp.controlValue)
    #expect(draft["servers"]["docs"]["headers"] == ["Authorization": .null, "X-Team": .null])
    draft["servers"]["docs"]["headers"] = ["Authorization": "inert-new", "X-Team": .null]
    #expect(try saved(mcp, draft, schema)["mcp"]["servers"]["docs"]["headers"] == ["Authorization": "inert-new", "X-Team": "inert-b"])
    draft["servers"]["docs"]["headers"] = ["X-Team": .null]
    #expect(try saved(mcp, draft, schema)["mcp"]["servers"]["docs"]["headers"] == ["X-Team": "inert-b"])
    // The text editor still refuses both.
    #expect(throws: OCError.self) { try mcp.updatedBytes(draft, schema: schema) }
}

@Test func hiddenValuesStayWithTheirRow() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let first: OCValue = ["package": "one", "options": ["apiKey": "inert-1", "mode": "fast"]]
    let second: OCValue = ["package": "one", "options": ["apiKey": "inert-2", "mode": "slow"]]
    let plugins = try edit(["plugins": [first, second]], key: "plugins")
    let shown = OCSettingItemList.rows(in: plugins.controlValue)
    #expect(shown.map { $0.value["options"]["apiKey"] } == [.null, .null])
    var firstRow = shown[0]
    firstRow.value["options"]["mode"] = "slow"
    let changed = OCSettingItemList.update(shown, index: 0, value: firstRow, removed: false).list
    #expect(changed[0].value == changed[1].value)
    var expected = first
    expected["options"]["mode"] = "slow"
    #expect(try saved(plugins, OCSettingItemList.value(changed), schema)["plugins"] == .array([expected, second]))
}

@MainActor
@Test func identicalPluginRowsCanMoveAndBeRemoved() throws {
    let first: OCValue = ["package": "one", "options": ["apiKey": "inert-1"]]
    let second: OCValue = ["package": "one", "options": ["apiKey": "inert-2"]]
    let draft = try settingDraft(["plugins": [first, second]], key: "plugins")
    #expect(!draft.changed)
    draft.value = OCSettingItemList.move(draft.value, index: 0, by: 1)
    #expect(draft.value?.array == draft.edit.controlValue?.array)
    #expect(draft.changed)
    #expect(try saved(draft.edit, draft.value, draft.schema)["plugins"] == .array([second, first]))

    let rows = OCSettingItemList.rows(in: draft.value)
    let removed = OCSettingItemList.update(rows, index: 1, value: nil, removed: false)
    draft.value = OCSettingItemList.value(removed.list)
    #expect(try saved(draft.edit, draft.value, draft.schema)["plugins"] == .array([second]))

    let restored = OCSettingItemList.update(removed.list, index: 1, value: rows[1], removed: removed.removed)
    #expect(try saved(draft.edit, OCSettingItemList.value(restored.list), draft.schema)["plugins"] == .array([second, first]))
}

@Test func savingRejectsMissingOrMisplacedRowOrigins() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let entry: OCValue = ["package": "one", "options": ["left": [["apiKey": "inert-a"]], "right": [["apiKey": "inert-b"]]]]
    let plugins = try edit(["plugins": [entry]], key: "plugins")
    let controls = try #require(plugins.controlValue)
    #expect(try plugins.updatedBytes(controls, schema: schema, from: .controls) == nil)
    #expect(throws: OCError.self) { try plugins.updatedBytes(.array(controls.array), schema: schema, from: .controls) }
    #expect(throws: OCError.self) { try controls.json() }

    var rows = OCSettingItemList.rows(in: controls)
    let unmarked = OCValue.SettingRow(value: ["package": "one", "options": ["apiKey": .null]], originalPath: nil)
    #expect(throws: OCError.self) { try plugins.updatedBytes(OCSettingItemList.value(rows + [unmarked]), schema: schema, from: .controls) }

    let right = rows[0].value["options"]["right"]
    rows[0].value["options"]["left"] = right
    #expect(throws: OCError.self) { try plugins.updatedBytes(OCSettingItemList.value(rows), schema: schema, from: .controls) }
}

@Test func aMovedPluginRowCanBeEditedAfterSavingItsOptions() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let first: OCValue = ["package": "one", "options": ["apiKey": "inert-1", "mode": "before"]]
    let second: OCValue = ["package": "two", "options": ["apiKey": "inert-2"]]
    let plugins = try edit(["plugins": [first, second]], key: "plugins")
    let moved = OCSettingItemList.move(plugins.controlValue, index: 0, by: 1)
    let path = ["plugins"]
    let origin = path + ["0"]
    var rows = OCSettingItemList.rows(in: moved)
    #expect(OCSettingItemList.entry(in: moved, index: 1, originalPath: origin, savedIn: nil) == rows[1])
    rows[1].value["options"]["mode"] = "saved"
    let document = try saved(plugins, OCSettingItemList.value(rows), schema)
    let rebuilt = try edit(document, key: "plugins")

    var row = try #require(OCSettingItemList.entry(in: rebuilt.controlValue, index: 1, originalPath: origin, savedIn: path))
    #expect(row.originalPath == path + ["1"])
    #expect(row.value["options"]["mode"] == "saved")
    let movedAgain = OCSettingItemList.move(rebuilt.controlValue, index: 0, by: 1)
    #expect(OCSettingItemList.entry(in: movedAgain, index: 1, originalPath: origin, savedIn: path) == nil)

    row.value["options"]["mode"] = "edited again"
    rows = OCSettingItemList.rows(in: rebuilt.controlValue)
    rows[1] = row
    let next = try saved(rebuilt, OCSettingItemList.value(rows), schema)
    var expected = first
    expected["options"]["mode"] = "edited again"
    #expect(next["plugins"] == .array([second, expected]))
}

@Test func aProjectLeavesOutAConnectionWithoutItsKeys() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let off = try #require(OCSettingsEdit.switchedOff(["type": "remote", "url": "https://me:inert@docs.invalid/mcp?key=inert",
                                                       "headers": ["Authorization": "inert"]]))
    #expect(off == ["type": "remote", "url": "https://docs.invalid/mcp", "disabled": true])
    let local = try #require(OCSettingsEdit.switchedOff(["type": "local", "command": ["tool", "--token", "inert"], "environment": ["A": "inert"]]))
    #expect(local == ["type": "local", "command": ["tool"], "disabled": true])
    for entry in [off, local] {
        #expect(schema.accepts(["servers": ["docs": entry]], at: try #require(schema.properties["mcp"])))
    }
    #expect(OCSettingDraft.copy(["type": "remote", "headers": ["Authorization": .null]]) == ["type": "remote"])
}

@Test func commandsSurviveTheRoundTrip() {
    for words in [["npx", "prettier", "--write", "$FILE"], ["my tool", "a\"b", ""], ["C:\\tools\\run"]] {
        #expect(OCCommandLine.split(OCCommandLine.join(words)) == words)
    }
    #expect(OCCommandLine.split("say “two words” now") == ["say", "two words", "now"])
    #expect(OCCommandLine.split("say \"two") == nil)
}

@Test func commandArgumentsKeepTheirPunctuation() {
    let words = ["tool", "report—final", "it’s ready", "say “yes”", "„yes“", "a’b"]
    #expect(OCCommandLine.split(OCCommandLine.join(words)) == words)
    #expect(OCCommandLine.split("tool report—final") == ["tool", "report—final"])
    #expect(OCCommandLine.split("npx —yes") == ["npx", "--yes"])
    #expect(OCCommandLine.split(OCCommandLine.join(["npx", "—yes"])) == ["npx", "—yes"])
}

@MainActor
@Test func hiddenAddressReplacementUsesSecureText() throws {
    let config = try edit(["mcp": ["servers": ["docs": ["type": "remote", "url": "https://docs.invalid/mcp?key=fixture"]]]], key: "mcp")
    let address = OCSettingPlace(key: "mcp").field("servers").entry("docs").field("url")
    let hidden = config.controlValue?["servers"]["docs"]["url"] == .null
    #expect(hidden)
    #expect(OCSettingRow.hidesText(at: address.path, replacingHidden: hidden))
    #expect(!OCSettingRow.hidesText(at: address.path, replacingHidden: false))
    #expect(OCSettingRow.hidesText(at: ["mcp", "servers", "docs", "headers", "Authorization"], replacingHidden: false))
}

@MainActor
@Test func editingTheNativeDefaultModelDoesNotRewriteAgentDefinitions() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let key = "model"
    #expect(!OCSettingOptions.offered(project: false, all: [key, "default_agent"]).contains(key))
    let agents: OCValue = ["build": ["model": "fixture/sol"]]
    let config = try edit(["model": "fixture/astra", "default_agent": "build", "agents": agents], key: key)
    let document = try saved(config, "fixture/luna", schema)
    #expect(document["model"] == "fixture/luna")
    #expect(document["agents"] == agents)
}

@MainActor
@Test(arguments: [false, true])
func optionsNeedAFreshSnapshotAfterAReadFails(project: Bool) async throws {
    let fixture = try SettingsRefreshFixture()
    let directory = "/fixture/project"
    let main = SettingsRefreshFixture.main
    fixture.reply(#"{"username":"Before"}"#, in: main)
    fixture.reply(#"{"compaction":{"auto":false}}"#, in: directory)
    let files = OCSettingFiles(api: fixture.api, project: project ? directory : nil)
    let key = project ? "compaction" : "username"
    await files.load()
    let original = try #require(files.open(key))

    files.invalidate()
    #expect(files.open(key) == nil)
    fixture.reply(nil, in: main)
    fixture.reply(#"{"compaction":{"auto":true}}"#, in: directory)
    await files.load()
    #expect(files.issue != nil)
    #expect(files.file == original.edit.file)
    #expect(files.open(key) == nil)
    if project { #expect(files.mainFields["username"] == "Before") }

    fixture.reply(#"{"username":"After"}"#, in: main)
    await files.load()
    #expect(files.issue == nil)
    let reopened = try #require(files.open(key))
    #expect(reopened.edit.file != original.edit.file)
    if project {
        #expect(reopened.edit.original == ["auto": true])
        #expect(files.mainFields["username"] == "After")
    } else {
        #expect(reopened.edit.original == "After")
    }
}

@MainActor
@Test func globalOptionsTrackCatalogChangesBeforeAndAfterReadingTheFile() async throws {
    let fixture = try SettingsRefreshFixture()
    let directory = SettingsRefreshFixture.main
    fixture.reply("{}", in: directory)
    let files = OCSettingFiles(api: fixture.api, project: nil)
    let catalogs = OCCatalogChanges()

    #expect(files.revision(in: catalogs) == 0)
    #expect(catalogs.enqueue("server.connected", directory: nil))
    catalogs.publish()
    #expect(files.revision(in: catalogs) == 1)

    await files.load()
    #expect(files.canEdit)
    #expect(catalogs.enqueue("config.updated", directory: "/fixture/project"))
    catalogs.publish()
    #expect(files.revision(in: catalogs) == 1)
    #expect(catalogs.enqueue("config.updated", directory: directory))
    catalogs.publish()
    #expect(files.revision(in: catalogs) == 3)
}

@MainActor
@Test func formatterFileTypesShowWhereTheyComeFrom() throws {
    let main = try edit(["formatter": ["fixture": ["extensions": [".swift", ".m"]]]], key: "formatter")
    let inherited = main.controlValue?.object["fixture"]?.object["extensions"]
    let following = OCSettingRow.fileTypes(nil, inherited: inherited)
    #expect(following.words == [".swift", ".m"] && following.fromMain)

    let overridden = OCSettingRow.fileTypes([".mm"], inherited: inherited)
    #expect(overridden.words == [".mm"] && !overridden.fromMain)
    let empty = OCSettingRow.fileTypes([], inherited: inherited)
    #expect(empty.words.isEmpty && !empty.fromMain)
}

@MainActor
@Test func optionsShowWhatTheProjectEndsUpWith() throws {
    let all = Set(try #require(OCSettingsSchema.bundled).properties.keys)
    for project in [true, false] {
        let first = OCSettingOptions.groups(project: project).flatMap(\.keys)
        #expect(Set(first).count == first.count && all.isSuperset(of: first))
        #expect(OCSettingOptions.others(project: project, all: all).isDisjoint(with: first))
        #expect(OCSettingOptions.offered(project: project, all: all).isSuperset(of: OCSettingOptions.others(project: project, all: all)))
    }
    #expect(!OCSettingOptions.others(project: true, all: all).contains("update"))
    #expect(OCSettingOptions.others(project: false, all: all).isDisjoint(with: ["model", "compaction", "timezone", "share"]))
    #expect(OCSettingOptions.offered(project: false, all: all) == all.subtracting(["$schema", "model", "default_agent", "permissions"]))
    let main: OCValue = ["servers": ["a": ["type": "local"], "b": ["type": "local"]]]
    let own: OCValue = ["servers": ["b": ["type": "local", "disabled": true], "c": ["type": "local"]]]
    #expect(OCSettingIndex.value("mcp", OCSettingIndex.together("mcp", own: own, main: main)) == "2")
    #expect(OCSettingIndex.together("skills", own: ["b"], main: ["a"]) == ["a", "b"])
    #expect(OCSettingIndex.together("policies", own: ["b"], main: ["a"]) == ["b"])
    #expect(OCSettingIndex.value("compaction", ["auto": false]) == "Off")
}

@Test func switchesShowWhatOpenCodeDoesWithoutASetting() {
    #expect(OCSettingIndex.isOn("compaction", nil) && OCSettingIndex.isOn("snapshots", nil))
    #expect(!OCSettingIndex.isOn("formatter", nil) && !OCSettingIndex.isOn("warming", nil))
    #expect(!OCSettingIndex.isOn("compaction", ["auto": false]) && OCSettingIndex.isOn("compaction", ["buffer": 9000]))
    #expect(OCSettingIndex.isSwitch("compaction", ["buffer": 9000]) && OCSettingIndex.isSwitch("lsp", true))
    #expect(!OCSettingIndex.isSwitch("formatter", ["prettier": ["disabled": true]]))
}

@MainActor
@Test func serverAdvancedKeepsChatsFilesAndCodeInOrder() {
    let groups = OCSettingOptions.groups(project: false)
    #expect(groups.map(\.title) == ["Chats", "Files", "Code"])
    #expect(groups.map(\.keys) == [
        ["compaction", "warming", "tool_output", "media"],
        ["snapshots"],
        ["formatter", "lsp", "watcher", "worktree"]
    ])
}

@MainActor
@Test func projectAdvancedShowsOneOrderedCatalogWithoutServerOnlyOptions() throws {
    let all = Set(try #require(OCSettingsSchema.bundled).properties.keys)
    let projectKeys = OCSettingOptions.offered(project: true, all: all)
    #expect(OCSettingOptions.advancedKeys(projectKeys) == [
        "agents", "providers", "identities", "skills", "plugins", "automations", "policies", "enterprise",
        "shell", "references", "username", "experimental", "snapshots", "share", "tool_output", "compaction",
        "warming", "media", "formatter", "lsp", "watcher", "worktree", "mcp", "commands", "websearch", "instructions", "timezone"
    ])
}

@Test(arguments: [
    ["compaction", "Shorten earlier messages", "Summarize long chats"],
    ["warming", "Keep chats warm", "Keep recent chats ready"],
    ["tool_output", "Long output", "Tool result limits"],
    ["media", "Large pictures", "Resize large pictures"],
    ["artifact-version-history", "Earlier versions of artifacts", "Artifact version history"],
    ["snapshots", "Undo", "Keep copies for undo"],
    ["formatter", "Tidy files after changes", "Format code after changes"],
    ["watcher", "Folders to ignore", "Ignore file changes in"],
    ["worktree", "Separate copies", "Working copies folder"],
    ["agents", "Agents & roles", "Agent definitions"],
    ["providers", "Providers", "Model providers"],
    ["identities", "Identities", "Company sign-ins"],
    ["plugins", "Plugins", "Plugin settings"],
    ["automations", "Automations", "Allow automations"],
    ["policies", "Policies", "Access policies"],
    ["enterprise", "Enterprise", "Company sharing service"],
    ["shell", "Shell", "Command shell"],
    ["references", "References", "Reference folders and repositories"],
    ["username", "Display name", "Name in chats"],
    ["mcp", "Connections", "Tool connections"],
    ["instructions", "Instruction sources", "Additional instruction files"],
    ["share", "Sharing", "Chat links"],
    ["update", "OpenCode updates", "Server updates"]
]) func advancedConfigNamesFindTheSameNativeKey(_ naming: [String]) {
    let key = naming[0], old = naming[1], title = naming[2]
    #expect(OCSettingIndex.label(key).1 == title)
    #expect(OCSettingIndex.matches(old, key: key, field: nil))
    #expect(OCSettingIndex.matches(title, key: key, field: nil))
}

@MainActor
@Test func experimentPlacesKeepTheirFieldNameForChildEditors() {
    let relays = OCExperimentPage.place(for: "machine_relays")
    #expect(relays.path == ["experimental", "machine_relays"])
    #expect(relays.name == "machine_relays")
    #expect(relays.parent == "experimental")
    #expect(relays.title == "Machine relays")
    #expect(OCSettingWords.entry(relays.name) == "relay")

    let policies = OCExperimentPage.place(for: "policies")
    #expect(policies.path == ["experimental", "policies"])
    #expect(policies.name == "policies")
    #expect(policies.parent == "experimental")
    #expect(policies.title == "Action policies")
    #expect(OCSettingWords.entry(policies.name) == "rule")
}

@MainActor
@Test func openEditTracksNestedEditorsAndInvokesDiscardWhenCleared() {
    let edit = OCOpenEdit()
    let parent = UUID()
    let child = UUID()
    var discarded: [String] = []

    edit.update(parent, changed: true) { discarded.append("parent") }
    #expect(edit.changed)

    edit.update(child, changed: false) { discarded.append("child") }
    edit.remove(child)
    #expect(edit.changed)

    edit.update(child, changed: true) { discarded.append("child") }
    edit.remove(child)
    #expect(edit.changed && discarded.isEmpty)

    edit.changed = false
    #expect(!edit.changed && discarded == ["parent"])
    edit.changed = false
    #expect(discarded == ["parent"])
}

@MainActor
@Test func openEditBlocksDiscardUntilTheSaveFinishes() {
    let edit = OCOpenEdit()
    let parent = UUID()
    let child = UUID()
    var discarded: [String] = []

    edit.update(parent, changed: true) { discarded.append("parent") }
    edit.update(child, changed: true, saving: true) { discarded.append("child") }
    #expect(edit.changed && edit.saving)
    #expect(!edit.discard())
    #expect(edit.changed && discarded.isEmpty)

    edit.update(child, changed: true) { discarded.append("child") }
    #expect(edit.changed && !edit.saving)
    #expect(edit.discard())
    #expect(!edit.changed && discarded.sorted() == ["child", "parent"])
}

@MainActor
@Test func iPadSettingsKeepTheCurrentStackWhileEditing() {
    let edit = OCOpenEdit()
    let page = UUID()

    edit.update(page, changed: true) {}
    #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit))
    #expect(!OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit))

    edit.update(page, changed: false, saving: true) {}
    #expect(!edit.changed && edit.saving)
    #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit))

    edit.remove(page)
    #expect(!OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit))
    #expect(OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit))
}

@MainActor
@Test func iPadSettingsKeepTheCurrentStackWhileASubpageIsOpen() {
    let edit = OCOpenEdit()
    // A page pushed inside either layout owns state that switching layouts would remove.
    #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit, subpage: true))
    #expect(!OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit, subpage: true))
    #expect(!OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit, subpage: false))
    #expect(OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit, subpage: false))
}

@MainActor
@Test func pushedPageTrackerStopsFreezingAfterTheLastSubpageCloses() {
    let stack = OCPageStack()
    let first = UUID()
    let second = UUID()
    #expect(!stack.isPushed)
    stack.opened(first)
    stack.opened(second)
    #expect(stack.isPushed)
    stack.closed(first)
    #expect(stack.isPushed)
    stack.closed(second)
    #expect(!stack.isPushed)
    stack.closed(second)
    #expect(!stack.isPushed)
}

@MainActor
@Test func settingsStayInTheirLayoutUntilBothPresentedSubpagesAreRemoved() {
    let edit = OCOpenEdit()
    let pages = OCPageStack()
    var first: OCPageStack.Scope? = OCPageStack.Scope()
    var second: OCPageStack.Scope? = OCPageStack.Scope()
    first?.update(in: pages, pushed: true)
    second?.update(in: pages, pushed: true)
    #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit, subpage: pages.isPushed))
    first = nil
    #expect(pages.isPushed)
    second = nil
    #expect(!OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit, subpage: pages.isPushed))
}

@MainActor
@Test func aScheduleDraftAndSaveRegisterSeparatelyInSettings() {
    let edit = OCOpenEdit()
    let schedule = OCOpenEdit.Scope()
    let other = UUID()
    var discarded = false

    schedule.update(in: edit, changed: true, saving: false) { discarded = true }
    #expect(edit.changed && !edit.saving)
    #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit))
    #expect(edit.discard() && discarded)

    schedule.update(in: edit, changed: false, saving: true) {}
    #expect(!edit.changed && edit.saving)
    #expect(!OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit))
    #expect(!edit.discard())

    edit.update(other, changed: true) {}
    schedule.remove()
    #expect(edit.changed && !edit.saving)
}

@Test func copyStripsHiddenValuesInsideArrays() {
    let copied = OCSettingDraft.copy([
        "variants": [
            ["id": "fast", "headers": ["Authorization": .null]],
            .null,
            ["id": "deep", "settings": ["x": "ok", "apiKey": .null]]
        ]
    ])
    #expect(copied == [
        "variants": [
            ["id": "fast"],
            ["id": "deep", "settings": ["x": "ok"]]
        ]
    ])
}

@MainActor
@Test func mainDisabledServerHasNoProjectSwitchedOffSentinel() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-token")
    let main = try edit(["mcp": ["servers": [
        "off": ["type": "remote", "url": "https://docs.invalid/mcp", "disabled": true, "headers": ["Authorization": "inert"]],
        "on": ["type": "remote", "url": "https://docs.invalid/mcp"]
    ]]], key: "mcp")
    let project = try edit([:], key: "mcp")
    let draft = OCSettingDraft(api: api, project: "/project", edit: project, main: main, schema: schema) { _, _ in }
    #expect(draft.switchedOff("off") == nil)
    #expect(draft.switchedOff("on") == ["type": "remote", "url": "https://docs.invalid/mcp", "disabled": true])
}

@MainActor
@Test(arguments: [true, false]) func disablingAnInheritedConnectionClearsItsHiddenTimeoutError(inheritsTimeout: Bool) throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-token")
    let server: OCValue = ["type": "remote", "url": "https://docs.invalid/mcp", "timeout": 5_000]
    let main = try edit(["mcp": ["servers": ["docs": server]]], key: "mcp")
    let projectServer: OCValue = ["type": "remote", "url": "https://docs.invalid/mcp"]
    let project = try edit(inheritsTimeout ? [:] : ["mcp": ["servers": ["docs": projectServer]]], key: "mcp")
    let draft = OCSettingDraft(api: api, project: "/project", edit: project, main: main, schema: schema) { _, _ in }
    let path = ["mcp", "servers", "docs"]
    let timeout = path + ["timeout"]
    let off = try #require(draft.switchedOff("docs"))
    #expect(OCNumberField.take("bad", at: timeout, title: "Timeout", required: false, accepts: { $0 > 0 }, draft: draft) == nil)
    #expect(draft.problem != nil)
    let visible = inheritsTimeout ? OCSettingDraft.copy(server) : projectServer
    let disabled = draft.disabledConnection(visible, inherited: server, off: off, at: path)
    #expect(disabled == off)
    draft.value = ["servers": ["docs": disabled]]
    #expect(draft.unfinishedText(at: timeout) == nil && draft.problem == nil)
}

@MainActor
@Test func aNameWaitingToBeAddedIsAnUnfinishedEdit() throws {
    let draft = try settingDraft([:], key: "references")
    let path = ["references"]
    #expect(!draft.changed)

    draft.nameEntry("notes", at: path)
    #expect(draft.changed)
    #expect(draft.problem != nil)
    #expect(draft.value == nil)
    #expect(draft.unfinishedText(at: path) == "notes")

    draft.nameEntry("", at: path)
    #expect(!draft.changed && draft.problem == nil)
    draft.nameEntry("notes", at: path)
    draft.forget(below: [])
    #expect(!draft.changed && draft.unfinishedText(at: path) == nil)
}

@MainActor
@Test func unfinishedExperimentNumberLivesWithTheDraft() throws {
    let draft = try settingDraft(["experimental": ["subagent_depth": 2]], key: "experimental")
    let place = OCExperimentPage.place(for: "subagent_depth")
    func type(_ text: String) -> Decimal? {
        OCNumberField.take(text, at: place.path, title: place.title, required: false, accepts: { $0 > 0 }, draft: draft)
    }

    #expect(type(" abc ") == nil)
    #expect(draft.changed && draft.problem != nil)
    #expect(draft.value?["subagent_depth"] == 2)
    #expect(draft.unfinishedText(at: OCExperimentPage.place(for: "subagent_depth").path) == " abc ")
    #expect(type("3") == 3)
    #expect(draft.unfinishedText(at: place.path) == nil)
    #expect(!draft.changed && draft.problem == nil)
}

@MainActor
@Test func experimentResetKeepsExplicitReleaseFlags() throws {
    let draft = try settingDraft(["experimental": ["opencode_api": false, "todo": false, "subagent_depth": 2]], key: "experimental")
    draft.note("Finish this number.", at: ["experimental", "subagent_depth"])
    draft.reset()
    #expect(draft.changed && draft.problem == nil)
    #expect(!draft.canReset)
    #expect(try saved(draft.edit, draft.value, draft.schema)["experimental"] == ["opencode_api": false])

    let editable = try settingDraft(["experimental": ["todo": false]], key: "experimental")
    editable.reset()
    #expect(try saved(editable.edit, editable.value, editable.schema).object["experimental"] == nil)
}

@MainActor
@Test func confirmedRuleRemovalReturnsToTheUncommittedOrder() throws {
    let first: OCValue = ["action": "read", "resource": "a", "effect": "allow"]
    let second: OCValue = ["action": "read", "resource": "b", "effect": "allow"]
    let third: OCValue = ["action": "read", "resource": "c", "effect": "allow"]
    let original: OCValue = .array([first, second, third])
    let draft = try settingDraft(["permissions": original], key: "permissions")
    draft.value = .array([second, first, third])
    let entry = Binding<OCValue?>(get: { draft.value?.array.last }, set: { value in
        let update = OCSettingItemList.update(draft.value?.array ?? [], index: 2, value: value, removed: false)
        draft.value = .array(update.list)
    })
    let path = ["permissions", "2"]
    draft.note("Finish this rule.", at: path)
    var returned = false

    OCSettingEntryPage.confirmRemoval(in: draft, at: path, value: entry) { returned = true }

    #expect(returned)
    #expect(draft.changed)
    #expect(draft.edit.controlValue == original)
    #expect(draft.revision == 0)
    #expect(draft.value == .array([second, first]))
    #expect(draft.problem == nil)
}

@MainActor
private func settingDraft(_ config: OCValue, key: String) throws -> OCSettingDraft {
    let schema = try #require(OCSettingsSchema.bundled)
    let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-token")
    return OCSettingDraft(api: api, project: nil, edit: try edit(config, key: key), main: nil, schema: schema) { _, _ in }
}

@Test func itemListRestoreReinsertsRemovedEntryInsteadOfOverwritingNext() {
    let first: OCValue = ["action": "read", "resource": "a"]
    let second: OCValue = ["action": "edit", "resource": "b"]
    let removed = OCSettingItemList.update([first, second], index: 0, value: nil, removed: false)
    #expect(removed.removed && removed.list == [second])
    let unchanged = OCSettingItemList.update(removed.list, index: 0, value: nil, removed: removed.removed)
    #expect(unchanged.removed && unchanged.list == [second])
    let restored = OCSettingItemList.update(removed.list, index: 0, value: first, removed: removed.removed)
    #expect(!restored.removed && restored.list == [first, second])
}

@Test func referenceUnionBranchesAndEnumsStartValid() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let references = try #require(schema.properties["references"])
    let entry = try #require(references.object["additionalProperties"])
    guard case .oneOf(let branches) = schema.shape(entry) else {
        Issue.record("Expected reference union branches.")
        return
    }
    let git = try #require(branches.first { $0.schema["required"].array.contains("repository") })
    let local = try #require(branches.first { $0.schema["required"].array.contains("path") })
    let startedLocal = schema.start(local.schema, keeping: ["repository": "https://git.invalid/repo", "description": "docs"])
    #expect(startedLocal == ["path": "", "description": "docs"])
    #expect(schema.branch(of: startedLocal, in: branches)?.id == local.id)
    let startedGit = schema.start(git.schema, keeping: startedLocal)
    #expect(startedGit == ["repository": "", "description": "docs"])
    #expect(schema.branch(of: startedGit, in: branches)?.id == git.id)

    let tokenSchema = try #require(schema.definitions.object["Config.Identity.Token"])
    #expect(schema.start(tokenSchema) == "access")
    #expect(schema.start(tokenSchema, keeping: "id") == "id")
}

@Test func disabledLanguageServerCanStartACustomCommand() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let lsp = try #require(schema.properties["lsp"])
    let entry = try #require(lsp["anyOf"].array.first { $0["type"] == "object" }?.object["additionalProperties"])
    guard case .oneOf(let branches) = schema.shape(entry) else {
        Issue.record("Expected language server choices.")
        return
    }
    let disabled: OCValue = ["disabled": true]
    #expect(schema.branch(of: disabled, in: branches)?.fixed == disabled)
    let custom = try #require(branches.first { $0.fixed == nil })
    var started = schema.start(custom.schema, keeping: disabled)
    #expect(started["disabled"] == true)
    #expect(started["command"] == .array([]))
    #expect(schema.branch(of: started, in: branches)?.id == custom.id)
    #expect(schema.problem(started, at: entry, named: "Language server") != nil)
    started["command"] = ["fixture-lsp"]
    #expect(schema.problem(started, at: entry, named: "Language server") == nil)
}

@Test func waitFormattingAndValidationHandleExtremeValues() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let mcp = try #require(schema.properties["mcp"])
    let startup = try #require(mcp["properties"]["timeout"]["properties"].object["startup"])
    #expect(OCSettingWords.acceptsWait(try #require(Decimal(string: "1.5")), schema: startup, in: schema))
    #expect(!OCSettingWords.acceptsWait(try #require(Decimal(string: "1.2345")), schema: startup, in: schema))
    #expect(!OCSettingWords.acceptsWait(try #require(Decimal(string: "100000000000000000000")), schema: startup, in: schema))
    #expect(!OCSettingWords.wait(try #require(Decimal(string: "100000000000000000000000"))).isEmpty)
    #expect(!OCSettingWords.wait(.nan).isEmpty)
}
