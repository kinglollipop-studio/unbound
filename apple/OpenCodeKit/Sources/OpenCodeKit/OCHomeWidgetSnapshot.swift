import Foundation

/// The entire wire format shared with the Home Screen extension.
struct OCHomeWidgetSnapshot: Codable, Equatable, Sendable {
    static let kinds = ["UnboundLauncher", "UnboundNeedsYou", "UnboundActivity"]

    struct Count: Codable, Equatable, Sendable {
        let value: Int
        let verifiedAt: Date
        var expiresAt: Date { verifiedAt.addingTimeInterval(30 * 60) }

        func current(at date: Date) -> Int? {
            value >= 0 && verifiedAt <= date && date < expiresAt ? value : nil
        }
    }

    private(set) var schema = 1
    let revision: UUID
    let project: String?
    let needs: Count?
    let activity: Count?

    static func decode(_ bytes: Data) -> Self? {
        guard bytes.count <= 8_192, let saved = try? JSONDecoder().decode(Self.self, from: bytes),
              saved.schema == 1 else { return nil }
        return saved
    }

    #if os(iOS)
    static var file: URL? {
        guard let appGroup = Bundle.main.object(forInfoDictionaryKey: "UnboundWidgetApplicationGroup") as? String,
              appGroup.hasPrefix("group.") else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appending(path: "Library/Caches/UnboundHomeWidgets/snapshot.json")
    }

    static func read() -> Self? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return decode(data)
    }
    #endif
}

struct OCHomeWidgetRoute: Equatable, Sendable {
    enum Action: String, Sendable {
        case launcher, project, message, dictation, needs, activity

        var requiresFavorite: Bool {
            switch self {
            case .project, .message, .dictation: true
            case .launcher, .needs, .activity: false
            }
        }
    }

    let action: Action
    let revision: UUID?

    init(action: Action, revision: UUID? = nil) {
        self.action = action
        self.revision = revision
    }

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "unbound", parts.host == "home-widget",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let action = Action(rawValue: String(parts.percentEncodedPath.dropFirst())),
              parts.percentEncodedPath == "/" + action.rawValue else { return nil }
        let revision: UUID?
        if let query = parts.queryItems {
            guard query.count == 1, let item = query.first, item.name == "r",
                  let value = item.value, let uuid = UUID(uuidString: value) else { return nil }
            revision = uuid
        } else {
            revision = nil
        }
        guard !action.requiresFavorite || revision != nil else { return nil }
        self.init(action: action, revision: revision)
    }

    var url: URL {
        URL(string: "unbound://home-widget/\(action.rawValue)" + (revision.map { "?r=\($0.uuidString)" } ?? ""))!
    }

    func matches(_ current: UUID?) -> Bool {
        if let revision { return revision == current }
        return !action.requiresFavorite
    }
}
