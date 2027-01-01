import Foundation

/// Only fields used in model rows. Account pins and arbitrary provider fields stay out.
struct OCModelCatalogCopy: OCSettingsDisplaySnapshot {
    private let models: [OCValue]
    private let agents: [OCValue]
    private let preferred: OCValue

    init(_ catalog: OCModelCatalog) {
        models = catalog.models.map { option in
            var row = option.reference.native
            row["name"] = .string(option.name)
            row["enabled"] = true
            row["variants"] = .array(option.variants.map { ["id": .string($0)] })
            row["providerName"] = option.providerName.map(OCValue.string) ?? .null
            if let limit = option.limit {
                row["limit"] = ["context": Self.number(limit.context), "output": Self.number(limit.output),
                                "input": limit.input.map(Self.number) ?? .null]
            }
            return row
        }
        agents = catalog.agents.map(\.modelSettingsDisplayRow)
        preferred = Self.summary(catalog.nativeDefault)
    }

    var catalog: OCModelCatalog {
        .init(models: models.compactMap { row in
            guard var model = OCModelOption(native: row) else { return nil }
            model.providerName = row["providerName"].string
            return model
        }, agents: agents.compactMap(OCModelAgent.init(native:)), nativeDefault: OCModelDefault(native: preferred))
    }

    fileprivate static func summary(_ model: OCModelDefault?) -> OCValue {
        guard let model else { return .null }
        var row = model.reference.native
        row["name"] = model.name.map(OCValue.string) ?? .null
        return row
    }

    private static func number(_ value: Int) -> OCValue { .number(Decimal(value)) }
}

struct OCModelPreferencesCopy: OCSettingsDisplaySnapshot {
    private struct Main: Codable, Sendable {
        let directory: String
        let configured: OCValue
        let catalog: OCModelCatalogCopy
    }

    private let directory: String
    private let configured: OCValue
    private let catalog: OCModelCatalogCopy
    private let preferred: OCValue
    private let main: Main?

    init(_ preferences: OCModelPreferences) {
        directory = preferences.file.directory
        configured = Self.summary(preferences.configured)
        catalog = OCModelCatalogCopy(preferences.global)
        preferred = OCModelCatalogCopy.summary(preferences.channelDefault)
        main = preferences.main.map {
            Main(directory: $0.directory, configured: Self.summary($0.configured), catalog: OCModelCatalogCopy($0.catalog))
        }
    }

    var display: OCModelPreferences {
        OCModelPreferences(file: OCFile(directory: directory, name: "opencode.jsonc", original: nil, displayOnly: true),
                           configured: configured, global: catalog.catalog, channelDefault: OCModelDefault(native: preferred),
                           main: main.map { .init(directory: $0.directory, configured: $0.configured, catalog: $0.catalog.catalog) })
    }

    /// Retain selections and their limits, not source bytes, provider URLs or authentication material.
    private static func summary(_ config: OCValue) -> OCValue {
        var result: OCValue = [:]
        if let model = OCModelReference(configured: config["model"]) { result["model"] = model.configured(preserving: [:]) }
        if let agent = config["default_agent"].string { result["default_agent"] = .string(agent) }
        result["agents"] = .object(config["agents"].object.compactMapValues { value in
            OCModelReference(configured: value["model"]).map { ["model": $0.configured(preserving: [:])] }
        })
        result["providers"] = .object(config["providers"].object.mapValues { provider in
            var snapshot: OCValue = [:]
            if provider["package"] != .null { snapshot["package"] = true }
            var settings: [String: OCValue] = [:]
            if provider["settings"]["baseURL"] != .null { settings["baseURL"] = true }
            let labels = provider["settings"]["unboundAccountNames"].object.compactMapValues { $0.string.flatMap(OCClaudeAccountNames.validName) }
            if !labels.isEmpty { settings["unboundAccountNames"] = .object(labels.mapValues { OCValue.string($0) }) }
            if !settings.isEmpty { snapshot["settings"] = .object(settings) }
            snapshot["models"] = .object(provider["models"].object.compactMapValues { model in
                let limit = model["limit"].object.filter { ["input", "context", "output"].contains($0.key) && $0.value.int != nil }
                return limit.isEmpty ? nil : ["limit": .object(limit)]
            })
            return snapshot
        })
        result["compaction"] = .object(config["compaction"].object.filter {
            ($0.key == "auto" && $0.value.bool != nil) || ($0.key == "buffer" && $0.value.int != nil)
        })
        return result
    }
}

struct OCFallbackSettingsCopy: OCSettingsDisplaySnapshot {
    private let display: OCValue

    init(_ settings: OCFallbackSettings?) {
        guard let settings else { display = .null; return }
        var rows: OCValue = ["agents": .object(settings.roleChoices), "fallback": settings.standard?.configured(preserving: [:]) ?? .null]
        if settings.offersPlanLimit { rows["planLimit"] = .string(settings.planLimit.rawValue) }
        // The server's revision needed for a save is never part of a copy.
        display = ["revision": -1, "settings": rows]
    }

    var settings: OCFallbackSettings? { OCFallbackSettings(display) }
}

extension OCAPI {
    func modelSettingsCopyKey(directory: String, project: Bool) -> OCSettingsDisplayCopies.Key {
        settingsCopyKey(surface: project ? "project-models" : "main-models", directory: directory)
    }
}
