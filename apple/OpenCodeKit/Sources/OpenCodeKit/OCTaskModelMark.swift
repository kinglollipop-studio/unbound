import SwiftUI

/// The maker of a model, chosen from the model itself rather than the provider selling it.
enum OCModelMaker: String, Sendable, Equatable, CaseIterable {
    case deepseek, openai, claude, grok
    /// Local models and cloud models without a bundled mark share the neutral chip.
    case local, other

    /// What VoiceOver says for the mark. Neutral chips still say whether the provider is local.
    var spokenName: String {
        switch self {
        case .deepseek: "DeepSeek"
        case .openai: "ChatGPT"
        case .claude: "Claude"
        case .grok: "Grok"
        case .local: "Local model"
        case .other: "Other model"
        }
    }
}

enum OCModelMakerResolver {
    static func maker(for session: OCSession, catalog: OCModelCatalog? = nil,
                      observed: OCModelReference? = nil) -> OCModelMaker? {
        guard let model = OCSessionModelResolution.taskModel(session: session, catalog: catalog, observed: observed)
        else { return nil }
        return maker(providerID: model.providerID, modelID: model.modelID)
    }

    static func maker(for model: OCValue) -> OCModelMaker? {
        guard let reference = OCModelReference(native: model) else { return nil }
        return maker(providerID: reference.providerID, modelID: reference.modelID)
    }

    /// Nil only when there is no model yet. A model that is local, sold through a
    /// reseller or not recognized still has a model and gets the neutral chip.
    static func maker(providerID: String, modelID: String) -> OCModelMaker? {
        let provider = providerID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !provider.isEmpty, !model.isEmpty else { return nil }
        if OCProviderName.isLocal(provider) || provider == "local" { return .local }
        if let fromModel = makerInText(model) { return fromModel }
        if let fromProvider = makerInProvider(provider) { return fromProvider }
        return .other
    }

    private static func makerInText(_ value: String) -> OCModelMaker? {
        let tokens = value.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        for token in tokens {
            let word = String(token)
            if word.hasPrefix("deepseek") { return .deepseek }
            if word.hasPrefix("claude") || word.hasPrefix("anthropic") { return .claude }
            if word == "opus" || word == "sonnet" || word == "haiku" || word == "fable" { return .claude }
            if word.hasPrefix("chatgpt") || word.hasPrefix("openai") || word.hasPrefix("gpt") { return .openai }
            if word == "o1" || word == "o3" || word == "o4" { return .openai }
            if word.hasPrefix("grok") || word == "xai" { return .grok }
        }
        // Resellers often keep the maker's dotted ID, such as "x-ai/grok-4.1-fast".
        if value.contains("x-ai/") { return .grok }
        return nil
    }

    private static func makerInProvider(_ provider: String) -> OCModelMaker? {
        switch provider {
        case "deepseek": .deepseek
        case "anthropic", "claude-agent", "claude-code": .claude
        case "openai", "openai-chatgpt", "openai-codex", "chatgpt": .openai
        case "xai", "x-ai", "grok": .grok
        default: nil
        }
    }
}

/// Whether a task row puts its mark on the quiet line or, without one, after the title.
enum OCTaskRowModelPlacement: Equatable {
    case quietLine, title

    static func place(hasSecondLine: Bool) -> Self { hasSecondLine ? .quietLine : .title }
}

/// A monochrome maker mark in the quiet text's gray. Without a known model it
/// keeps its room so a later mark cannot move the words beside it.
struct OCModelMark: View {
    let maker: OCModelMaker?
    var decorative = false

    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .footnote) private var boxWidth = 16.0
    @ScaledMetric(relativeTo: .footnote) private var boxHeight = 14.0
    @ScaledMetric(relativeTo: .footnote) private var glyph = 13.0
    @ScaledMetric(relativeTo: .footnote) private var whaleWidth = 16.0
    @ScaledMetric(relativeTo: .footnote) private var whaleHeight = 12.0
    @ScaledMetric(relativeTo: .footnote) private var chip = 14.0
    @ScaledMetric(relativeTo: .footnote) private var baselineFromCenter = 5.0

    var body: some View {
        let lift = baselineFromCenter
        Group {
            if let maker {
                mark(maker)
            } else {
                Color.clear
            }
        }
        .frame(width: boxWidth, height: boxHeight)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: maker?.spokenName ?? ""))
        .accessibilityHidden(decorative || maker == nil)
    }

    @ViewBuilder private func mark(_ maker: OCModelMaker) -> some View {
        switch maker {
        case .deepseek:
            Image("maker-deepseek", bundle: .module)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: whaleWidth, height: whaleHeight)
                .foregroundStyle(palette.muted)
        case .claude:
            makerImage("connection-claude", width: glyph, height: glyph)
        case .openai:
            makerImage("connection-openai", width: glyph, height: glyph)
        case .grok:
            makerImage("connection-grok", width: glyph, height: glyph)
        case .local, .other:
            OCModelChipShape()
                .stroke(palette.muted, style: StrokeStyle(lineWidth: chip * 1.8 / 24, lineCap: .round, lineJoin: .round))
                .frame(width: chip, height: chip)
        }
    }

    private func makerImage(_ name: String, width: CGFloat, height: CGFloat) -> some View {
        Image(name, bundle: .module)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: width, height: height)
            .foregroundStyle(palette.muted)
    }
}

/// The neutral chip drawn for local and unknown models, from the approved 24-unit outline.
struct OCModelChipShape: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        let offsetX = (rect.width - 24 * scale) / 2
        let offsetY = (rect.height - 24 * scale) / 2
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: offsetX + x * scale, y: offsetY + y * scale)
        }
        var path = Path()
        path.addRoundedRect(in: CGRect(x: offsetX + 4.5 * scale, y: offsetY + 4.5 * scale,
                                       width: 15 * scale, height: 15 * scale),
                            cornerSize: CGSize(width: 3 * scale, height: 3 * scale))
        path.addRoundedRect(in: CGRect(x: offsetX + 8.5 * scale, y: offsetY + 8.5 * scale,
                                       width: 7 * scale, height: 7 * scale),
                            cornerSize: CGSize(width: scale, height: scale))
        for (from, to) in [
            ((9.0, 2.0), (9.0, 4.5)), ((15.0, 2.0), (15.0, 4.5)),
            ((9.0, 19.5), (9.0, 22.0)), ((15.0, 19.5), (15.0, 22.0)),
            ((2.0, 9.0), (4.5, 9.0)), ((2.0, 15.0), (4.5, 15.0)),
            ((19.5, 9.0), (22.0, 9.0)), ((19.5, 15.0), (22.0, 15.0)),
        ] {
            path.move(to: point(from.0, from.1))
            path.addLine(to: point(to.0, to.1))
        }
        return path
    }
}

/// Model display names, connection names and Claude account names the open task can read.
struct OCTaskModelLineData: Sendable, Equatable {
    var modelNames: [String: String]
    var providerNames: [String: String]
    var claudeAccountPins: [String: [String: String]]
    var claudeAccountNames: [String: String]

    init(modelNames: [String: String] = [:], providerNames: [String: String] = [:],
         claudeAccountPins: [String: [String: String]] = [:], claudeAccountNames: [String: String] = [:]) {
        self.modelNames = modelNames
        self.providerNames = providerNames
        self.claudeAccountPins = claudeAccountPins
        self.claudeAccountNames = claudeAccountNames
    }
}

struct OCTaskModelLine: Equatable, Sendable {
    let maker: OCModelMaker
    let modelName: String
    let connectionName: String

    var text: String {
        [modelName, connectionName].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum OCTaskModelLineResolver {
    static func resolve(model: OCModelReference, data: OCTaskModelLineData?) -> OCTaskModelLine? {
        guard let maker = OCModelMakerResolver.maker(providerID: model.providerID, modelID: model.modelID) else { return nil }
        let key = model.providerID + "/" + model.modelID
        let modelName = nonEmpty(data?.modelNames[key]) ?? model.modelID
        var connection = nonEmpty(data?.providerNames[model.providerID]) ?? OCProviderName.title(model.providerID)
        if model.providerID == "claude-agent",
           let account = claudeAccount(for: model, key: key, data: data),
           let name = nonEmpty(data?.claudeAccountNames[account]) {
            connection = name
        }
        return OCTaskModelLine(maker: maker, modelName: modelName, connectionName: connection)
    }

    static func claudeAccount(for model: OCModelReference, key: String, data: OCTaskModelLineData?) -> String? {
        guard let pins = data?.claudeAccountPins[key] else { return nil }
        // A selected variant can override the account route; only its own pin proves the account.
        return nonEmpty(pins[model.variant ?? ""])
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// A task's maker mark, including an inherited model. The folder's catalog is
/// loaded once and shared, never requested by each row.
struct OCSessionModelMark: View {
    let session: OCSession
    let models: OCTaskModels?
    var decorative = false

    var body: some View {
        let request = models?.catalogRequest(for: session)
        OCModelMark(maker: models?.maker(for: session) ?? OCModelMakerResolver.maker(for: session),
                    decorative: decorative)
            .task(id: request) {
                guard let models else { return }
                await models.prepare(for: session)
            }
    }
}

/// A quiet task line with its maker mark at the front. The mark is an overlay so a
/// row keeps exactly the height its words had before.
struct OCModelQuietLine<Content: View>: View {
    let maker: OCModelMaker?
    let content: Content
    @ScaledMetric(relativeTo: .footnote) private var inset = 21.0

    init(maker: OCModelMaker?, @ViewBuilder content: () -> Content) {
        self.maker = maker
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, inset)
            .overlay(alignment: .topLeading) {
                OCModelMark(maker: maker)
            }
    }
}

/// A quiet line whose mark can come from an inherited task model.
struct OCSessionModelQuietLine<Content: View>: View {
    let session: OCSession
    let models: OCTaskModels?
    let content: Content

    init(session: OCSession, models: OCTaskModels?, @ViewBuilder content: () -> Content) {
        self.session = session
        self.models = models
        self.content = content()
    }

    var body: some View {
        let request = models?.catalogRequest(for: session)
        OCModelQuietLine(maker: models?.maker(for: session) ?? OCModelMakerResolver.maker(for: session)) {
            content
        }
        .task(id: request) {
            guard let models else { return }
            await models.prepare(for: session)
        }
    }
}

/// The line under an open task's title: mark, model name and the connection it uses.
struct OCTaskModelDetailLine: View {
    let line: OCTaskModelLine
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            OCModelMark(maker: line.maker, decorative: true)
            Text(verbatim: line.text)
                .font(.subheadline)
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Reads the names an open task needs once per directory and catalog revision. Task rows
/// keep using the session's model alone, so scrolling them never requests anything.
actor OCTaskModelDetailsReader {
    static let shared = OCTaskModelDetailsReader()

    private struct Key: Hashable {
        let server: UUID
        let directory: String
        let revision: UInt64
        let claudeNames: Bool
    }

    private var cache: [Key: OCTaskModelLineData] = [:]
    private var order: [Key] = []

    func cached(api: OCAPI, directory: String, revision: UInt64, needsClaudeNames: Bool) -> OCTaskModelLineData? {
        cache[Key(server: api.scopeID, directory: directory, revision: revision, claudeNames: needsClaudeNames)]
    }

    func read(api: OCAPI, directory: String, revision: UInt64, online: Bool,
              needsClaudeNames: Bool) async -> OCTaskModelLineData? {
        let key = Key(server: api.scopeID, directory: directory, revision: revision, claudeNames: needsClaudeNames)
        if let cached = cache[key] { return cached }
        guard online, !directory.isEmpty, !Task.isCancelled else { return nil }
        async let rows = fetchModels(api: api, directory: directory)
        async let names = fetchProviderNames(api: api, directory: directory)
        let accountNames: [String: String]
        if needsClaudeNames { accountNames = await fetchClaudeAccountNames(api: api) }
        else { accountNames = [:] }
        let (modelRows, providerNames) = await (rows, names)
        guard let modelRows else { return nil }
        var data = OCTaskModelLineData(providerNames: providerNames, claudeAccountNames: accountNames)
        for row in modelRows {
            guard let providerID = row["providerID"].string, !providerID.isEmpty,
                  let id = row["id"].string, !id.isEmpty else { continue }
            let modelKey = providerID + "/" + id
            let name = row["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
            data.modelNames[modelKey] = name.flatMap { $0.isEmpty ? nil : $0 } ?? id
            if providerID == "claude-agent" {
                let pins = OCClaudeAccountNames.accountPins(for: row)
                if !pins.isEmpty { data.claudeAccountPins[modelKey] = pins }
            }
        }
        cache[key] = data
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > 32 {
            cache.removeValue(forKey: order.removeFirst())
        }
        return data
    }

    private nonisolated func fetchModels(api: OCAPI, directory: String) async -> [OCValue]? {
        do {
            let reply = try await api.get("/api/model", query: OCAPI.location(directory))
            guard reply["location"]["directory"].string == directory,
                  case .array(let rows) = reply["data"] else { return nil }
            return rows
        } catch {
            return nil
        }
    }

    private nonisolated func fetchProviderNames(api: OCAPI, directory: String) async -> [String: String] {
        do {
            return try await OCIntegrationAuth(api: api, directory: directory).pickerProviders().names
        } catch {
            return [:]
        }
    }

    private nonisolated func fetchClaudeAccountNames(api: OCAPI) async -> [String: String] {
        do {
            let file = try await OCGlobalConfig(api: api).file()
            let names = OCClaudeAccountNames(try file.document.value)
            var found: [String: String] = [:]
            for slot in ["claude-1", "claude-2"] {
                if let name = names.name(for: slot) { found[slot] = name }
            }
            return found
        } catch {
            return [:]
        }
    }
}
