import Foundation

/// How one action reads while it runs and once it is done.
struct OCWatchWords: Equatable, Sendable {
    let symbol, doing, done: String

    private init(_ symbol: String, _ doing: String, _ done: String) {
        self.symbol = symbol
        self.doing = doing
        self.done = done
    }

    /// A call can hold several actions. NOCA sends up to 20 at a time.
    static func describe(_ call: OCWatchCall, input: OCValue) -> [Self] {
        if call.action == "act" {
            let actions = input["actions"].array.compactMap { action in
                action["do"].string.map { one($0, input: action, place: call.place) }
            }
            return actions.isEmpty ? [cursor("Using the screen", "Used the screen")] : actions
        }
        return [one(call.action, input: input, place: call.place)]
    }

    private static func one(_ action: String, input: OCValue, place: OCWatchPlace) -> Self {
        let screen = if case .mac = place { true } else { false }
        switch action {
        case "look", "see", "image", "snapshot", "screenshot", "take_screenshot", "find", "observe", "inspect_ui":
            return screen ? .init("eye", "Looking at the screen", "Looked at the screen")
                          : .init("eye", "Reading the page", "Read the page")
        case "windows", "window":
            return .init("macwindow", "Checking the open windows", "Checked the open windows")
        case "navigate", "open":
            let site = input["url"].string.flatMap(OCWatchPage.site) ?? "a page"
            return .init("globe", "Opening \(site)", "Opened \(site)")
        case "navigate_back": return .init("arrow.left", "Going back", "Went back")
        case "navigate_forward": return .init("arrow.right", "Going forward", "Went forward")
        case "reload": return .init("arrow.clockwise", "Reloading the page", "Reloaded the page")
        case "tabs": return .init("square.on.square", "Switching tabs", "Switched tabs")
        case "click", "double_click", "right_click", "focus", "check", "uncheck",
             "mouse_click_xy", "perform_action":
            // Playwright describes the element in words. NOCA and Peekaboo give a number.
            let target = place == .serverChrome ? quoted(input["element"].string) : nil
            return target.map { cursor("Clicking \($0)", "Clicked \($0)") } ?? cursor("Clicking", "Clicked")
        case "type", "press_sequentially", "set_text", "set_value", "fill", "paste":
            // Never the text, which can be a password or a code.
            return typing
        case "press" where input["element"].string != nil:
            return cursor("Clicking", "Clicked")
        case "keys", "hotkey", "press", "press_key", "keydown", "keyup":
            let keys = input["keys"].array.compactMap(\.string)
            return pressing((keys.isEmpty ? input["key"].string ?? input["keys"].string : keys.joined(separator: "+")) ?? "")
        case "fill_form": return .init("keyboard", "Filling in a form", "Filled in a form")
        case "select", "select_option": return cursor("Choosing an option", "Chose an option")
        case "select_text": return cursor("Selecting text", "Selected text")
        case "verify_state": return .init("eye", "Checking the window", "Checked the window")
        case "scroll", "mouse_wheel", "swipe": return .init("arrow.up.and.down", "Scrolling", "Scrolled")
        case "drag", "drop", "mouse_drag_xy": return cursor("Dragging", "Dragged")
        case "move", "hover", "mouse_move_xy": return cursor("Moving the pointer", "Moved the pointer")
        case "wait_for": return .init("clock", "Waiting for the page", "Waited for the page")
        case "handoff": return .init("hand.raised", "Handing Chrome to you", "Handed Chrome to you")
        default:
            return screen ? cursor("Using the screen", "Used the screen") : .init("globe", "Working in Chrome", "Worked in Chrome")
        }
    }

    private static let typing = Self("keyboard", "Typing", "Typed")

    /// Names shortcuts and keys that write nothing. Text can also arrive one key at a time.
    private static func pressing(_ keys: String) -> Self {
        let parts = keys.lowercased().split(whereSeparator: { "+, ".contains($0) }).map(String.init)
        let writes = parts.filter { $0.count == 1 }
        let named = parts.filter { $0.count > 1 }
        guard !parts.isEmpty, named.allSatisfy(keyNames.contains) else { return .init("keyboard", "Pressing a key", "Pressed a key") }
        // One letter with Command or Control is a shortcut. Several are text.
        if !writes.isEmpty, writes.count > 1 || named.allSatisfy({ $0 == "shift" }) { return typing }
        return .init("keyboard", "Pressing \(keys)", "Pressed \(keys)")
    }

    private static let keyNames = Set("""
        enter return tab escape esc backspace delete forwarddelete insert space capslock home end pageup pagedown up down left right \
        arrowup arrowdown arrowleft arrowright cmd command meta super win ctrl control controlormeta alt option opt altgraph shift fn
        """.split(whereSeparator: \.isWhitespace).map(String.init) + (1...24).map { "f\($0)" })

    private static func cursor(_ doing: String, _ done: String) -> Self { .init("cursorarrow", doing, done) }

    private static func quoted(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).first.map({ $0.trimmingCharacters(in: .whitespaces) }),
              !line.isEmpty else { return nil }
        return "“" + (line.count > 32 ? line.prefix(30).trimmingCharacters(in: .whitespaces) + "…" : line) + "”"
    }
}

/// The page a browser tool last reported, for a window without a picture.
struct OCWatchPage: Equatable, Sendable {
    var site: String
    var title: String?

    static func site(_ address: String) -> String? {
        guard let parts = URLComponents(string: address), let host = parts.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Playwright writes "- Page URL:" lines. Unbound's own extension answers with JSON.
    init?(reported text: String) {
        if let json = try? JSONDecoder().decode(OCValue.self, from: Data(text.utf8)), !json.object.isEmpty {
            let result = json["result"].object.isEmpty ? json : json["result"]
            guard let site = (result["url"].string ?? result["origin"].string).flatMap(Self.site) else { return nil }
            self.init(site: site, title: result["title"].string)
            return
        }
        func value(_ label: String) -> String? {
            text.split(separator: "\n").lazy.compactMap { line in
                line.range(of: label).map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) }
            }.first { !$0.isEmpty }
        }
        guard let site = value("Page URL:").flatMap(Self.site) else { return nil }
        self.init(site: site, title: value("Page Title:"))
    }

    init(site: String, title: String? = nil) {
        self.site = site
        self.title = title.flatMap { $0.isEmpty ? nil : $0 }
    }
}

struct OCWatchStep: Identifiable, Equatable, Sendable {
    let id: String
    let words: OCWatchWords
    var at: Date
    var running = true
    var failed = false

    var text: String { running ? words.doing : failed ? "Didn’t work: " + words.doing.prefix(1).lowercased() + words.doing.dropFirst() : words.done }
}

/// Compared by number, because the picture itself is large.
struct OCWatchPicture: Identifiable, Equatable, Sendable {
    let id: Int
    let file: OCMessageAttachment
    let at: Date

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

struct OCWatchStillID: Hashable, Sendable {
    let scope: UUID
    let session: String
    let attachment: Int
    let received: Date

    func isReady(_ ready: Self?) -> Bool { ready == self }
}

/// One conversation's turn at a screen.
struct OCWatchUse: Identifiable, Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case working, stopping, finished
        case paused(String)
        case stopped(String)
    }

    let sessionID: String
    var place: OCWatchPlace
    var macLiveEligible = false
    var chromePreviewStep: String?
    var chromePreviewFailed = false
    var surfaceBeganWith: String?
    var phase = Phase.working
    var steps: [OCWatchStep] = []
    var picture: OCWatchPicture?
    /// The picture is from an earlier turn. Many steps, such as listing the windows, bring none.
    var pictureIsOld = false
    var page: OCWatchPage?
    /// Why the last Stop didn't work.
    var issue: String?
    var changedAt: Date
    var actionOrder = 0
    var id: String { sessionID }

    func stillID(in scope: UUID) -> OCWatchStillID? {
        picture.map { .init(scope: scope, session: sessionID, attachment: $0.id, received: $0.at) }
    }

    var compactStep: OCWatchStep? { steps.last { !$0.failed } }
    var chromeLiveEligible: Bool { chromePreviewStep != nil }
    var canStream: Bool { !isOver && (macLiveEligible || chromeLiveEligible) }
    var canPreparePreview: Bool {
        if picture != nil, !pictureIsOld { return true }
        guard canStream else { return false }
        if place == .serverChrome { return !chromePreviewFailed }
        return running || steps.last?.failed != true
    }

    var hasWindowNotice: Bool {
        if issue != nil { return true }
        switch phase {
        case .stopping, .stopped, .paused: return true
        case .working, .finished: return false
        }
    }

    var running: Bool { steps.contains(where: \.running) }
    var isOver: Bool {
        switch phase {
        case .finished, .stopped: true
        case .working, .stopping, .paused: false
        }
    }

    /// When the window goes away if nothing more happens.
    var leavesAt: Date {
        let wait: TimeInterval = switch phase {
        case .finished: 3
        case .stopped: 6
        // The model can think for a while between two looks. A call that never reports an end must not stay for good.
        case .working, .stopping, .paused: running ? 600 : 90
        }
        return changedAt.addingTimeInterval(wait)
    }
}

/// Where the owner put the window, as a share of the room around it. It stays in view when the room changes, for
/// example when the device turns or the keyboard opens.
struct OCWatchSpot: Equatable, Sendable {
    var x, y: Double

    static let margin: CGFloat = 8

    /// The window's top left corner.
    func origin(of window: CGSize, in room: CGSize) -> CGPoint {
        CGPoint(x: Self.margin + CGFloat(x) * Self.free(window.width, room.width),
                y: Self.margin + CGFloat(y) * Self.free(window.height, room.height))
    }

    init(x: Double, y: Double) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
    }

    init(origin: CGPoint, of window: CGSize, in room: CGSize) {
        let across = Self.free(window.width, room.width), down = Self.free(window.height, room.height)
        self.init(x: across > 0 ? Double((origin.x - Self.margin) / across) : 0,
                  y: down > 0 ? Double((origin.y - Self.margin) / down) : 0)
    }

    func moved(by distance: CGSize, window: CGSize, in room: CGSize) -> Self {
        let start = origin(of: window, in: room)
        return Self(origin: CGPoint(x: start.x + distance.width, y: start.y + distance.height), of: window, in: room)
    }

    /// Whether the owner pushed the window over the left or right edge to put it away. A quick flick goes further than
    /// the finger, but the window has to touch the edge first, so a throw across the screen only moves it.
    func putsAway(by distance: CGSize, flick: CGSize, window: CGSize, in room: CGSize) -> OCWatchSpot? {
        let start = origin(of: window, in: room).x
        let left = start + distance.width, going = start + flick.width
        let side: Double? = if left < 0, min(left, going) < -window.width / 2 {
            0
        } else if left + window.width > room.width, max(left, going) + window.width / 2 > room.width {
            1
        } else {
            nil
        }
        return side.map { Self(x: $0, y: moved(by: distance, window: window, in: room).y) }
    }

    private static func free(_ window: CGFloat, _ room: CGFloat) -> CGFloat { max(0, room - window - 2 * margin) }
}

/// Follows OpenCode's events and keeps what each conversation is doing on a screen. Everything it needs is already in
/// the one event stream the app reads, so it asks the server for nothing.
struct OCWatchLog: Equatable, Sendable {
    /// In the order they began.
    private(set) var uses: [OCWatchUse] = []
    /// Windows the owner closed. They come back with the conversation's next turn.
    private(set) var hidden: Set<String> = []
    private(set) var hiddenShared: [String: Set<String>] = [:]
    private(set) var hiddenPictures: Set<String> = []
    private var calls: [CallKey: Call] = [:]
    private var pictures = 0
    private var actionOrder = 0
    private var recentActions: [ScreenAction] = []
    /// The last picture of each conversation, for a turn that brings none. Only a few, because they are large.
    private var kept: [Kept] = []
    /// A screenshot can still be loading after its turn leaves the ordinary roster.
    private(set) var retiredStills: [OCWatchUse] = []
    private(set) var recentDeletions: [String: Date] = [:]
    static let stepLimit = 30
    static let recentUseWindow: TimeInterval = 180
    static let pictureHold: TimeInterval = 75

    private struct ScreenAction: Equatable, Sendable {
        let session, step: String
        let place: OCWatchPlace
        let at: Date
        var completed = false

        var expires: Date { at.addingTimeInterval(OCWatchLog.recentUseWindow) }
    }

    /// Call numbers start again in every message.
    private struct CallKey: Hashable, Sendable {
        let session, message, call: String
    }

    private struct Kept: Equatable, Sendable {
        let session: String
        let place: OCWatchPlace
        let picture: OCWatchPicture
    }

    private struct Call: Equatable, Sendable {
        let name: String
        var surfaceBeganWith: String?
        /// How many of a script's calls have their steps already.
        var begun = 0
    }

    var current: OCWatchUse? { latest { _ in true } }

    func latest(where includes: (OCWatchUse) -> Bool) -> OCWatchUse? {
        uses.filter { !hidden.contains($0.id) && includes($0) }
            .max { $0.actionOrder < $1.actionOrder }
    }

    /// Recent observed actions, newest first. A late completion is not a new
    /// action, and a tool call doesn't identify the tab whose pixels we see.
    func recentUsers(at now: Date = .now, where includes: (OCWatchPlace) -> Bool) -> [String] {
        var seen: Set<String> = []
        return recentActions.reversed().compactMap { action in
            guard action.expires > now, includes(action.place), !hidden.contains(action.session),
                  seen.insert(action.session).inserted else { return nil }
            return action.session
        }
    }

    /// The next time a window goes away. One that the owner is looking at closely stays.
    func nextChange(keeping opened: String?) -> Date? {
        let deadlines = uses.filter { $0.id != opened }.map(\.leavesAt) + recentActions.map(\.expires)
        return (deadlines + retiredStills.map { $0.changedAt.addingTimeInterval(Self.pictureHold) }
                + recentDeletions.values.map { $0.addingTimeInterval(Self.pictureHold) }).min()
    }

    subscript(sessionID: String) -> OCWatchUse? { uses.first { $0.id == sessionID } }

    static func follows(_ kind: String) -> Bool {
        switch kind {
        case "session.tool.input.started", "session.tool.called", "session.tool.progress", "session.tool.success",
             "session.tool.failed", "session.execution.started", "session.execution.succeeded", "session.execution.failed",
             "session.execution.interrupted", "session.deleted": true
        default: false
        }
    }

    mutating func accept(_ kind: String, _ data: OCValue, now: Date) {
        guard let session = data["sessionID"].string else { return }
        switch kind {
        case "session.execution.started":
            hidden.remove(session)
            hiddenPictures.remove(session)
            for key in Array(hiddenShared.keys) {
                hiddenShared[key]?.remove(session)
                if hiddenShared[key]?.isEmpty == true { hiddenShared.removeValue(forKey: key) }
            }
        case "session.execution.succeeded":
            end(session, .finished, now)
        case "session.execution.failed":
            forgetUnfinishedActions(session)
            end(session, .finished, now)
        case "session.execution.interrupted":
            forgetUnfinishedActions(session)
            end(session, .stopped("Stopped"), now)
        case "session.deleted":
            uses.removeAll { $0.id == session }
            kept.removeAll { $0.session == session }
            retiredStills.removeAll { $0.id == session }
            recentDeletions[session] = now
            recentActions.removeAll { $0.session == session }
            hidden.remove(session)
        default:
            guard let message = data["assistantMessageID"].string, let id = data["id"].string else { return }
            let key = CallKey(session: session, message: message, call: id)
            if kind == "session.tool.input.started" {
                guard let name = data["name"].string, name == "execute" || OCWatchCall(name) != nil else { return }
                calls[key] = Call(name: name)
            } else if var call = calls[key] {
                follow(kind, &call, message + id, session, data, now)
                calls[key] = kind == "session.tool.success" || kind == "session.tool.failed" ? nil : call
            }
        }
    }

    private mutating func follow(_ kind: String, _ source: inout Call, _ id: String, _ session: String, _ data: OCValue, _ now: Date) {
        let failed = kind == "session.tool.failed"
        let ended = failed || kind == "session.tool.success"
        var touched = false
        var showsContent = true
        var showsImage = true
        if source.name == "execute" {
            // A script reports the whole list of its calls each time.
            let innerCalls = data["metadata"]["toolCalls"].array.compactMap(OCInnerCall.init)
            let calls = innerCalls.map { OCWatchCall($0.tool, input: $0.input) }
            // Only a script that looked at the screen can have brought a picture of it.
            showsImage = calls.contains { $0?.canSupplyScriptScreenshot == true }
            for (index, inner) in innerCalls.enumerated() {
                guard let call = calls[index] else { continue }
                touched = true
                let step = "\(id).\(index)"
                if index >= source.begun {
                    source.begun = index + 1
                    begin(step, call, input: inner.input, session, now)
                    source.surfaceBeganWith = self[session]?.surfaceBeganWith
                }
                if ended || !inner.running {
                    finishAction(step, failed: !inner.completed, session)
                    finish(step, failed: !inner.completed, session, now)
                }
            }
            // The script's result doesn't say which of two screens an attachment shows.
            if ended, let place = self[session]?.place {
                showsContent = calls.allSatisfy { $0 == nil || $0?.place == place }
            }
        } else if let call = OCWatchCall(source.name, input: data["input"]) {
            touched = true
            if kind == "session.tool.called" {
                begin(id, call, input: data["input"], session, now)
                source.surfaceBeganWith = self[session]?.surfaceBeganWith
            }
            if ended {
                finishAction(id, failed: failed || data["metadata"]["error"].bool == true, session)
                finish(id, failed: failed, session, now)
            }
            // NOCA's way of saying that the conversation is done with the Mac.
            if kind == "session.tool.success", call.action == "done" { end(session, .finished, now) }
        }
        guard ended, touched, let index = uses.firstIndex(where: { $0.id == session }),
              let surface = source.surfaceBeganWith, surface == uses[index].surfaceBeganWith else { return }
        let content = showsContent ? data["content"].array : []
        let images = showsImage ? content.compactMap { part -> OCMessageAttachment? in
            guard part["type"] == "file", let file = OCMessageAttachment(id: id, raw: part),
                  file.mimeType.hasPrefix("image/") else { return nil }
            return file
        } : []
        if let file = images.last {
            pictures += 1
            let picture = OCWatchPicture(id: pictures, file: file, at: now)
            uses[index].picture = picture
            uses[index].pictureIsOld = false
            kept.removeAll { $0.session == session }
            kept = kept.suffix(3) + [Kept(session: session, place: uses[index].place, picture: picture)]
        }
        for part in content {
            if let text = part["text"].string, let page = OCWatchPage(reported: text) {
                uses[index].page = page
            }
        }
        let words = [data["error"]["message"].string] + data["content"].array.map { $0["text"].string }
        guard failed || data["metadata"]["error"].bool == true, !uses[index].isOver, uses[index].phase != .stopping,
              let reason = words.lazy.compactMap({ $0.flatMap(Self.pause) }).first else { return }
        uses[index].phase = reason
    }

    /// The few refusals worth a name, in the words of the tools that send them.
    static func pause(_ text: String) -> OCWatchUse.Phase? {
        if text.contains("The person at the computer pressed Escape") { return .stopped("Stopped with Escape") }
        if text.contains("The person at the computer is using the mouse or keyboard") { return .paused("Paused while you use the Mac") }
        if text.contains("Another chat is using this computer") { return .paused("Waiting for another chat") }
        if text.contains("The owner has taken over this Chrome") { return .paused("Paused while you have Chrome") }
        return nil
    }

    private mutating func begin(_ step: String, _ call: OCWatchCall, input: OCValue, _ session: String, _ now: Date) {
        if let use = self[session], use.isOver {
            retireStill(use, at: now)
            uses.removeAll { $0.id == session }
        }
        if self[session] == nil {
            // `done` alone is not a reason to show a window.
            guard call.action != "done" else { return }
            let old = kept.last { $0.session == session && $0.place == call.place }?.picture
            uses.append(OCWatchUse(sessionID: session, place: call.place, surfaceBeganWith: step,
                                   picture: old, pictureIsOld: old != nil, changedAt: now))
        }
        guard let index = uses.firstIndex(where: { $0.id == session }), call.action != "done",
              !uses[index].steps.contains(where: { $0.id.hasPrefix(step + "/") }) else { return }
        if uses[index].place != call.place {
            uses[index].place = call.place
            uses[index].surfaceBeganWith = step
            uses[index].picture = nil
            uses[index].pictureIsOld = false
            uses[index].page = nil
            uses[index].chromePreviewStep = nil
        }
        uses[index].macLiveEligible = call.macLiveEligible
        if call.place == .serverChrome, !call.stillOnly {
            uses[index].chromePreviewStep = step
            uses[index].chromePreviewFailed = false
        }
        if uses[index].phase != .stopping { uses[index].phase = .working }
        uses[index].changedAt = now
        actionOrder += 1
        uses[index].actionOrder = actionOrder
        if call.action != "windows", !(call.stillOnly && ["window", "tabs"].contains(call.action)) {
            recentActions.removeAll { $0.expires <= now }
            recentActions.append(.init(session: session, step: step, place: call.place, at: now))
        }
        for (number, words) in OCWatchWords.describe(call, input: input).enumerated() {
            uses[index].steps.append(OCWatchStep(id: "\(step)/\(number)", words: words, at: now))
        }
        if let site = input["url"].string.flatMap(OCWatchPage.site), uses[index].page?.site != site {
            uses[index].page = OCWatchPage(site: site)
        }
        uses[index].steps.removeFirst(max(0, uses[index].steps.count - Self.stepLimit))
    }

    private mutating func finish(_ step: String, failed: Bool, _ session: String, _ now: Date) {
        guard let index = uses.firstIndex(where: { $0.id == session }) else { return }
        for place in uses[index].steps.indices
        where uses[index].steps[place].running && uses[index].steps[place].id.hasPrefix(step + "/") {
            uses[index].steps[place].running = false
            uses[index].steps[place].failed = failed
            uses[index].steps[place].at = now
            uses[index].changedAt = now
            if uses[index].chromePreviewStep == step { uses[index].chromePreviewFailed = failed }
        }
    }

    private mutating func forgetUnfinishedActions(_ session: String) {
        recentActions.removeAll { $0.session == session && !$0.completed }
    }

    private mutating func finishAction(_ step: String, failed: Bool, _ session: String) {
        guard let index = recentActions.lastIndex(where: { $0.session == session && $0.step == step }) else { return }
        if failed { recentActions.remove(at: index) }
        else { recentActions[index].completed = true }
    }

    mutating func end(_ session: String, _ phase: OCWatchUse.Phase, _ now: Date) {
        guard let index = uses.firstIndex(where: { $0.id == session }), !uses[index].isOver else { return }
        for place in uses[index].steps.indices where uses[index].steps[place].running {
            uses[index].steps[place].running = false
            uses[index].steps[place].failed = phase != .finished
        }
        uses[index].phase = phase
        uses[index].issue = nil
        uses[index].changedAt = now
    }

    mutating func hide(_ session: String) { hidden.insert(session) }

    mutating func hidePicture(_ session: String) { hiddenPictures.insert(session) }

    mutating func hideShared(_ screen: String, sessions: [String]) {
        let active = sessions.filter { self[$0] != nil }
        if !active.isEmpty { hiddenShared[screen, default: []].formUnion(active) }
    }

    mutating func markStopping(_ session: String) {
        guard let index = uses.firstIndex(where: { $0.id == session }), !uses[index].isOver else { return }
        uses[index].phase = .stopping
        uses[index].issue = nil
    }

    mutating func stopFailed(_ session: String, _ issue: String) {
        guard let index = uses.firstIndex(where: { $0.id == session }), !uses[index].isOver else { return }
        uses[index].phase = .working
        uses[index].issue = issue
    }

    /// Events were missed while the connection was down, so no call is known to be running any more.
    mutating func reconnected() {
        calls.removeAll()
        recentActions.removeAll()
        for index in uses.indices {
            for place in uses[index].steps.indices { uses[index].steps[place].running = false }
        }
    }

    mutating func expire(now: Date, keeping opened: String? = nil) {
        recentActions.removeAll { $0.expires <= now }
        recentDeletions = recentDeletions.filter { $0.value.addingTimeInterval(Self.pictureHold) > now }
        retiredStills.removeAll { $0.changedAt.addingTimeInterval(Self.pictureHold) <= now }
        let expired = uses.filter { $0.id != opened && $0.leavesAt <= now }
        for use in expired { retireStill(use, at: now) }
        uses.removeAll { $0.id != opened && $0.leavesAt <= now }
        let active = Set(uses.map(\.id))
        hiddenPictures.formIntersection(active)
        hiddenShared = hiddenShared.mapValues { $0.intersection(active) }.filter { !$0.value.isEmpty }
    }

    private mutating func retireStill(_ use: OCWatchUse, at now: Date) {
        guard use.picture != nil, !use.pictureIsOld,
              !hidden.contains(use.id), !hiddenPictures.contains(use.id) else { return }
        var still = use
        if !still.isOver {
            still.phase = .finished
            still.changedAt = use.leavesAt
        }
        guard still.changedAt.addingTimeInterval(Self.pictureHold) > now else { return }
        retiredStills = Array(retiredStills.suffix(3)) + [still]
    }
}
