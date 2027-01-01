/// The identity of the broadcast, not the identity of a chat using it.
enum OCWatchSharedScreen: Equatable, Sendable {
    case chrome, desktop, studio, mac(String)

    init?(_ place: OCWatchPlace) {
        switch place {
        case .serverChrome: self = .chrome
        case .macChrome: return nil
        case .mac(let name):
            let key = name?.lowercased().filter { $0.isLetter || $0.isNumber } ?? ""
            self = key == "macstudio" ? .studio : .mac(key)
        }
    }

    var id: String {
        switch self {
        case .chrome: "shared.chrome"
        case .desktop: "shared.desktop"
        case .studio: "shared.studio"
        case .mac(let key): "shared.mac.\(key)"
        }
    }

    var name: String {
        switch self {
        case .chrome: "Shared Chrome"
        case .desktop: "Server desktop"
        case .studio: "Studio screen"
        case .mac: "Shared Mac screen"
        }
    }
}

/// A pure projection of existing activity and takeover requests. A shared row never supplies
/// a member's still as its own picture, and a chat row never opens a shared broadcast.
struct OCWatchRoster: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let screen: OCWatchSharedScreen?
        var sessions: [String] = []
        var attention: Set<String> = []
        var use: OCWatchUse?
        var broadcasting = false
        var mayOpen = false

        var finished: Bool { !broadcasting && attention.isEmpty && use?.phase == .finished }
    }

    private(set) var ids: [String] = []
    private var entries: [String: Entry] = [:]
    let requests: Set<String>

    subscript(_ id: String) -> Entry? { entries[id] }

    static func chatID(_ session: String) -> String { "session." + session }

    init(uses: [OCWatchUse] = [], asks: [OCTakeoverAsk] = [], decisions: Set<String> = [],
         previous: OCWatchRoster? = nil, hidden: Set<String> = [], hiddenAsks: Set<String> = [],
         hiddenShared: [String: Set<String>] = [:], hiddenPictures: Set<String> = []) {
        requests = Set(asks.map(\.sessionID)).union(decisions)
        for use in uses where !hidden.contains(use.id) {
            let screen = OCWatchSharedScreen(use.place)
            let wasShared = screen.map { previous?[$0.id]?.sessions.contains(use.id) == true } ?? false
            let shared = screen != nil && ((use.canStream && use.canPreparePreview) || wasShared)
            if let screen, shared {
                add(screen.id, screen: screen, session: use.id, use: use, waiting: !use.isOver && decisions.contains(use.id))
            }
            let id = Self.chatID(use.id)
            let wasShown = previous?[id]?.use?.surfaceBeganWith == use.surfaceBeganWith && previous?[id] != nil
            let picture = use.picture != nil && (!use.pictureIsOld || wasShown)
            let notice = !shared && (use.hasWindowNotice || (!use.isOver && decisions.contains(use.id)))
            if !hiddenPictures.contains(use.id), picture || notice || wasShown {
                add(id, screen: nil, session: use.id, use: use, waiting: !use.isOver && decisions.contains(use.id))
            }
        }
        var requestedScreens: Set<String> = []
        for ask in asks where !hiddenAsks.contains(ask.id) && !hidden.contains(ask.sessionID) {
            let screen: OCWatchSharedScreen = ask.screen == .chrome ? .chrome : .desktop
            requestedScreens.insert(screen.id)
            add(screen.id, screen: screen, session: ask.sessionID, use: nil, waiting: true)
        }
        for id in ids where !requestedScreens.contains(id) {
            if let members = entries[id]?.sessions, let hidden = hiddenShared[id], members.allSatisfy(hidden.contains) {
                entries.removeValue(forKey: id)
            }
        }
        ids.removeAll { entries[$0] == nil }
    }

    private mutating func add(_ id: String, screen: OCWatchSharedScreen?, session: String, use: OCWatchUse?, waiting: Bool) {
        if entries[id] == nil {
            ids.append(id)
            entries[id] = Entry(id: id, screen: screen)
        }
        guard var entry = entries[id] else { return }
        if !entry.sessions.contains(session) { entry.sessions.append(session) }
        if waiting { entry.attention.insert(session) }
        if let use {
            if let current = entry.use {
                if (current.isOver && !use.isOver) || (current.canStream == use.canStream && current.leavesAt < use.leavesAt)
                    || (!current.canStream && use.canStream) { entry.use = use }
            } else { entry.use = use }
        }
        entry.broadcasting = screen != nil && (entry.use?.canStream == true || (use == nil && waiting) || entry.broadcasting)
        entry.mayOpen = screen != nil && ((use.map { $0.canStream && $0.canPreparePreview } ?? waiting) || entry.mayOpen)
        entries[id] = entry
    }
}
