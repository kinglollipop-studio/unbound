import Foundation

/// The demo's one conversation: what it holds, what the person decided, and what happens next.
/// It keeps the records OpenCode would keep, so the app's own screens show them without knowing it's a demo.
/// It does no input or output. `OCDemoServer` carries its records, events and delays.
struct OCDemoStory: Sendable {
    enum Work: String, CaseIterable, Sendable {
        case fix, tests, dark

        var sessionID: String { "ses_demo_" + rawValue }
        static func of(_ session: String) -> Work? { allCases.first { $0.sessionID == session } }
    }

    enum Stage: Int, Comparable, Sendable {
        case start, question, permission, working, done
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    enum Beat: Equatable, Sendable {
        /// The next words of a message.
        case words(String)
        case finish(Work, run: Int)
    }

    struct Later: Equatable, Sendable {
        let seconds: Double
        let beat: Beat
    }

    /// What one step told the app and what it starts.
    struct Outcome: Sendable {
        var events: [OCValue] = []
        var later: [Later] = []
    }

    private struct TaskState: Sendable {
        let started: Int
        var ended: Int?
        /// Every time the task was sent off again.
        var run = 1
        var viewed: Int?
    }

    private enum Turn: Equatable, Sendable {
        case opening, honest, askAgain, commented, code, rerun, reran, report, notRun, changed
    }

    private enum AfterWords: Equatable, Sendable { case nothing, ask, startTasks, retest }

    private struct Writing: Sendable {
        let row: String
        let words: [String]
        var shown = 0
        let tail: String
        let after: AfterWords
    }

    static let rootID = "ses_demo_driftwood"
    static let taskDelays: [Work: Double] = [.fix: 1.65, .tests: 3.05, .dark: 4.35]
    static let rerunDelay = 1.85
    static let wordDelay = 0.1

    private(set) var stage = Stage.start
    private(set) var link: OCDemoContent.Link?
    private(set) var rows: [OCValue] = []
    private(set) var form: OCValue?
    private(set) var permission: OCValue?
    private(set) var saved: [OCValue] = []
    /// The checkout tests ran at least once.
    private(set) var tested = false
    private(set) var testRuns = 0
    private var allowed = "Allowed once"
    private var tasks: [Work: TaskState] = [:]
    private var writing: Writing?
    private var waiting: [Turn] = []
    private var questions = 0, permissions = 0, launches = 0, messages = 0
    private var rerunning = false
    private var title = OCDemoContent.project
    private var metadata: OCValue = [OCSidebarPresentation.key: [
        "icon": "number", "color": "gray", "project": true, "order": 1, "description": "A sample shop built with React and TypeScript"
    ]]
    private let began: Int
    private var clock: Int
    private var idleAt: Int?
    private var viewedAt: Int?
    private var outcome = Outcome()

    init(now: Date = .now) {
        began = Int(now.timeIntervalSince1970 * 1_000)
        clock = began
    }

    // MARK: Records

    /// The reply is being written, or a card waits for the person.
    var active: Set<String> {
        var ids = Set(tasks.filter { $0.value.ended == nil }.map(\.key.sessionID))
        if writing != nil || form != nil || permission != nil { ids.insert(Self.rootID) }
        return ids
    }

    var root: OCValue {
        session(Self.rootID, title: title, parent: nil, created: began, updated: clock, idle: idleAt, viewed: viewedAt,
                outcome: idleAt == nil ? nil : "succeeded", metadata: metadata)
    }

    var children: [OCValue] { Work.allCases.compactMap(child) }

    func session(_ id: String) -> OCValue? {
        id == Self.rootID ? root : Work.of(id).flatMap(child)
    }

    func history(_ id: String) -> [OCValue]? {
        if id == Self.rootID { return rows }
        return Work.of(id).flatMap(taskRows)
    }

    func name(of work: Work) -> String {
        switch work {
        case .fix: "Fix the empty cart crash"
        case .tests: tested ? "Test the checkout" : "Review test cases"
        case .dark: "Sketch dark mode"
        }
    }

    var diff: [OCValue] {
        guard let link, tasks[.fix]?.ended != nil else { return [] }
        return [["file": "src/Checkout.tsx", "status": "modified", "additions": number(OCDemoContent.addedLines(link).count), "deletions": 0,
                 "patch": .string(OCDemoContent.patch(link))]]
    }

    /// The shop page, once its task has finished.
    var artifact: OCValue? {
        guard let link, let ended = tasks[.dark]?.ended else { return nil }
        return [
            "info": ["id": .string(OCDemoContent.artifactID), "title": .string(OCDemoContent.artifactTitle), "entry": "index.html",
                     "provider": "local", "visibility": "private", "sessionID": .string(Self.rootID),
                     "time": ["created": number(ended), "updated": number(max(ended, linkedAt ?? 0))]],
            "files": ["index.html": .string(OCDemoContent.shop(link))]
        ]
    }

    private var linkedAt: Int?
    /// What was written in a task, with its answers.
    private var notes: [Work: [OCValue]] = [:]

    private func session(_ id: String, title: String, parent: String?, created: Int, updated: Int, idle: Int?, viewed: Int?,
                         outcome: String?, metadata: OCValue) -> OCValue {
        var time: OCValue = ["created": number(created), "updated": number(updated)]
        if let idle { time["idle"] = number(idle) }
        if let viewed { time["viewed"] = number(viewed) }
        var row: OCValue = ["id": .string(id), "title": .string(title), "projectID": .string(OCDemoContent.projectID),
                            "location": ["directory": .string(OCDemoContent.directory)], "agent": "demo",
                            "model": Self.model, "time": time, "metadata": metadata]
        if let parent { row["parentID"] = .string(parent) }
        if let outcome { row["outcome"] = .string(outcome) }
        return row
    }

    static let model: OCValue = ["providerID": "demo", "id": "prepared-replies"]

    private func child(_ work: Work) -> OCValue? {
        guard let task = tasks[work] else { return nil }
        return session(work.sessionID, title: name(of: work), parent: Self.rootID, created: task.started,
                       updated: task.ended ?? task.started, idle: task.ended, viewed: task.viewed,
                       outcome: task.ended == nil ? nil : "succeeded", metadata: [:])
    }

    private func taskRows(_ work: Work) -> [OCValue]? {
        guard let task = tasks[work], let link else { return nil }
        let id = "msg_demo_\(work.rawValue)"
        var rows: [OCValue] = [[
            "id": .string(id + "_0"), "type": "user", "sessionID": .string(work.sessionID), "text": .string(brief(work)),
            "time": ["created": number(task.started)],
            "metadata": ["sessionOrigin": ["sessionID": .string(Self.rootID)]]
        ]]
        guard let ended = task.ended else {
            rows.append(assistant(id + "_1", in: work.sessionID, at: task.started + 1, content: [
                text(underway(work)), tool("read", id: "call_\(work.rawValue)_read", status: "running", input: ["path": "src/Checkout.tsx"])
            ]))
            return rows
        }
        // Earlier runs give way to the newest one, whose ID is its own.
        let reply = id + "_\(task.run + 1)"
        rows.append(assistant(reply, in: work.sessionID, at: task.started + 1, content: result(work, link: link),
                              finish: "stop", completed: ended))
        rows.append(["id": .string(reply + "_idle"), "type": "idle", "sessionID": .string(work.sessionID), "outcome": "succeeded",
                     "time": ["created": number(ended)]])
        return rows + (notes[work] ?? [])
    }

    private func brief(_ work: Work) -> String {
        switch work {
        case .fix: "Keep checkout from crashing when the cart is empty."
        case .tests: tested ? "Run the checkout tests." : "Review the checkout test cases without running anything."
        case .dark: "Sketch dark mode for the shop, with a preview that switches."
        }
    }

    private func underway(_ work: Work) -> String {
        switch work {
        case .fix: "Checking where checkout reads the first item."
        case .tests: "Checking the empty, single-item and multi-item cases."
        case .dark: "Comparing light and dark colors for the shop."
        }
    }

    private func result(_ work: Work, link: OCDemoContent.Link) -> [OCValue] {
        switch work {
        case .fix:
            [tool("edit", id: "call_fix_edit", input: ["path": "src/Checkout.tsx", "oldString": "  const currency = items[0].currency;",
                                                         "newString": .string(OCDemoContent.addedLines(link).joined(separator: "\n") + "\n  const currency = items[0].currency;")],
                  output: "Updated src/Checkout.tsx"),
             text(OCDemoContent.codeReply(link))]
        case .tests where tested:
            [tool("shell", id: "call_tests_\(testRuns)", input: ["command": .string(OCDemoContent.command)], output: OCDemoContent.testOutput),
             text("Sample run \(testRuns) · \(allowed)\n\n```\n\(OCDemoContent.testOutput)\n```\n\n\(OCDemoContent.cases(link))")]
        case .tests:
            [text("No command ran. These are the cases I’d test.\n\n\(OCDemoContent.cases(link))")]
        case .dark:
            [artifactReceipt("call_dark_artifact"), text(OCDemoContent.themeAdvice)]
        }
    }

    // MARK: What the person does

    mutating func send(id: String, text: String, metadata: OCValue, files: OCValue = .null) -> Outcome {
        if rows.contains(where: { $0["id"].string == id }) { return take() }
        var row: OCValue = ["id": .string(id), "type": "user", "sessionID": .string(Self.rootID), "text": .string(text),
                            "metadata": metadata, "time": ["created": tick()]]
        if files != .null { row["files"] = files }
        rows.append(row)
        changed()
        let change = metadata[OCDecisionChange.key]
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if change != .null, let answer = change["value"].string ?? change["value"].array.first?.string, stage > .question,
           let next = OCDemoContent.Link(answer: answer) {
            link = next
            linkedAt = tick().int
            if tasks[.dark]?.ended != nil { emit("artifact.updated", ["id": .string(OCDemoContent.artifactID)]) }
            for work in Work.allCases where tasks[work] != nil {
                emit("session.message.content.updated", ["sessionID": .string(work.sessionID)])
            }
            begin(.changed)
        } else if stage == .start, words == OCDemoContent.example {
            stage = .question
            begin(.opening)
        } else if metadata[OCSentComments.key] != .null {
            begin(.commented)
        } else if words == Self.viewCode, tasks[.fix]?.ended != nil {
            begin(.code)
        } else if stage == .done, permission == nil, !rerunning, Self.asksForTests(words) {
            begin(.rerun)
        } else {
            begin(.honest)
        }
        return take()
    }

    /// A task has nothing more prepared, and says so under the words.
    mutating func send(id: String, text words: String, to work: Work) -> Outcome? {
        guard tasks[work] != nil else { return nil }
        if notes[work]?.contains(where: { $0["id"].string == id }) == true { return take() }
        let sent = tick(), reply = id + "_reply", session = work.sessionID
        let now = tick().int ?? clock
        notes[work, default: []] += [
            ["id": .string(id), "type": "user", "sessionID": .string(session), "text": .string(words), "metadata": [:], "time": ["created": sent]],
            assistant(reply, in: session, at: now, content: [text(OCDemoContent.honest + "Go back to the chat to carry on with the example.")],
                      finish: "stop", completed: now),
            ["id": .string(reply + "_idle"), "type": "idle", "sessionID": .string(session), "outcome": "succeeded", "time": ["created": number(now)]]
        ]
        emit("session.message.updated", ["sessionID": .string(session)])
        emit("session.execution.succeeded", ["sessionID": .string(session), "parentID": .string(Self.rootID)])
        return take()
    }

    static let viewCode = "View code", startOver = "Start over", sendExample = "Send example"
    private static func asksForTests(_ words: String) -> Bool {
        words == "Run tests" || words == "Run tests again" || words == "I didn’t mean to say no to that step. Please try it again."
    }

    /// Nil when the card was already settled.
    mutating func answer(form id: String, _ values: OCValue) -> Outcome? {
        guard let form, form["id"].string == id else { return nil }
        guard let link = values["q0"].string.flatMap(OCDemoContent.Link.init(answer:)) else { return nil }
        settle(form, state: ["status": "completed", "metadata": ["answers": [[.string(link.label)]]]])
        emit("form.replied", ["id": .string(id), "sessionID": .string(Self.rootID)])
        self.link = link
        stage = .permission
        askPermission()
        return take()
    }

    /// Writing a message closes an open question, as in OpenCode. The reply then asks again.
    mutating func cancel(form id: String, message: String?) -> Outcome? {
        guard let form, form["id"].string == id else { return nil }
        settle(form, state: ["status": "error", "error": ["message": .string(message ?? OCSessionClient.skippedQuestion)]])
        emit("form.cancelled", ["id": .string(id), "sessionID": .string(Self.rootID)])
        if message == OCSessionClient.wroteInstead {
            if writing == nil, waiting.isEmpty { begin(.askAgain) }
        } else {
            link = .browse
            stage = .permission
            askPermission()
        }
        return take()
    }

    mutating func answer(permission id: String, decision: String) -> Outcome? {
        guard let permission, permission["id"].string == id else { return nil }
        self.permission = nil
        emit("permission.replied", ["requestID": .string(id), "sessionID": .string(Self.rootID), "reply": .string(decision)])
        let runs = decision != "reject"
        if decision == "always", saved.isEmpty {
            let now = tick()
            saved = [["id": "psv_demo_tests", "projectID": .string(OCDemoContent.projectID), "action": "shell",
                      "resource": .string(OCDemoContent.command), "time": ["created": now, "updated": now]]]
        }
        if stage == .permission {
            tested = runs
            allowed = decision == "always" ? "Always allowed" : "Allowed once"
            stage = .working
            say(runs ? "I’m fixing the crash, testing the checkout and sketching dark mode at the same time."
                : "I won’t run the tests. I’m fixing the crash, reviewing the test cases and sketching dark mode at the same time.",
                after: .startTasks)
        } else if runs {
            allowed = decision == "always" ? "Always allowed" : "Allowed once"
            retest()
        } else {
            begin(.notRun)
        }
        return take()
    }

    mutating func forget(saved id: String) -> Outcome? {
        guard saved.contains(where: { $0["id"].string == id }) else { return nil }
        saved.removeAll { $0["id"].string == id }
        return take()
    }

    /// Stop ends the words, not the tasks. A card that waits stays, because nothing is running behind it.
    mutating func stop() -> (interrupted: Bool, Outcome) {
        guard let writing else { return (false, take()) }
        // What comes after the words still has to happen, or the story would end without a way on.
        self.writing?.shown = writing.words.count
        finishWords()
        return (true, take())
    }

    mutating func viewed(_ id: String, idle: Int?) -> Outcome {
        if id == Self.rootID { viewedAt = max(viewedAt ?? 0, idle ?? idleAt ?? 0) }
        else if let work = Work.of(id), let task = tasks[work], let ended = task.ended {
            tasks[work]?.viewed = max(task.viewed ?? 0, idle ?? ended)
        }
        emit("session.updated", ["sessionID": .string(id)])
        return take()
    }

    mutating func rename(_ id: String, title: String?, metadata: OCValue) -> Outcome? {
        guard id == Self.rootID, title != nil || metadata != .null else { return nil }
        if let title { self.title = title }
        if case .object(let fields) = metadata, case .object(let kept) = self.metadata {
            self.metadata = .object(kept.merging(fields) { $1 }.filter { $0.value != .null })
        }
        emit("session.updated", ["sessionID": .string(id)])
        return take()
    }

    // MARK: What happens next

    mutating func advance(_ beat: Beat) -> Outcome {
        switch beat {
        case .words(let row): nextWords(in: row)
        case .finish(let work, let run): finish(work, run: run)
        }
        return take()
    }

    private mutating func begin(_ turn: Turn) {
        guard writing == nil else { waiting.append(turn); return }
        switch turn {
        case .opening: say(OCDemoContent.opening, after: .ask)
        case .honest: say(OCDemoContent.honest + nextStep, offers: stage == .done && permission == nil, after: stage == .question ? .ask : .nothing)
        case .askAgain: say(nextStep, after: .ask)
        case .commented:
            say("Your comment is on the shop preview. " + OCDemoContent.honest + "The page won’t change, but on your own server this is where the work would start.",
                offers: stage == .done && permission == nil)
        case .code:
            guard let link else { return }
            say(OCDemoContent.codeReply(link), offers: stage == .done && permission == nil)
        case .rerun:
            if saved.isEmpty { askPermission() } else { allowed = "Always allowed"; retest() }
        case .reran:
            say("All three checkout tests passed.", offers: true)
        case .notRun:
            say("I left the tests out. The three cases are still in the task.", offers: true)
        case .changed:
            guard let link else { return }
            let again = stage == .done && permission == nil
            say("The empty cart will show “\(link.label)” instead. " + (again ? "The code and the preview are updated." : nextStep), offers: again)
        case .report:
            guard let link else { return }
            stage = .done
            say(OCDemoContent.summary(link, tested: tested), before: [artifactReceipt("call_demo_artifact")], offers: true)
        }
    }

    private var nextStep: String {
        if permission != nil { return "Choose whether to run the tests." }
        return switch stage {
        case .start: "Tap “Send example” to try the checkout fix."
        case .question: "Choose where the empty cart should link."
        case .permission: "Choose whether to run the tests."
        case .working: "Open a task to follow the work."
        case .done: "Open the shop preview or start over."
        }
    }

    private mutating func say(_ words: String, before: [OCValue] = [], offers: Bool = false, after: AfterWords = .nothing) {
        let id = nextMessage()
        rows.append(assistant(id, in: Self.rootID, at: tick().int ?? clock, content: before + [text("")]))
        var choices: [String] = []
        if offers { choices = [Self.viewCode, tested ? "Run tests again" : "Run tests", Self.startOver] }
        // The words that explain the demo took the place of the example, so they bring it along.
        else if stage == .start { choices = [Self.sendExample] }
        let tail = choices.map { "\n<quick_action label=\"\($0)\">\($0)</quick_action>" }.joined()
        writing = Writing(row: id, words: Self.pieces(words), tail: tail.isEmpty ? "" : "\n" + tail, after: after)
        emit("session.execution.started", ["sessionID": .string(Self.rootID)])
        emit("session.text.started", ["sessionID": .string(Self.rootID), "assistantMessageID": .string(id), "ordinal": 0])
        outcome.later.append(.init(seconds: Self.wordDelay, beat: .words(id)))
    }

    /// Two words at a time, with their spaces, so the joined pieces are the text again.
    static func pieces(_ text: String) -> [String] {
        var result: [String] = [], piece = "", words = 0, wasSpace = false
        for character in text {
            if wasSpace, !character.isWhitespace {
                words += 1
                if words == 2 { result.append(piece); piece = ""; words = 0 }
            }
            piece.append(character)
            wasSpace = character.isWhitespace
        }
        return piece.isEmpty ? result : result + [piece]
    }

    private mutating func nextWords(in row: String) {
        // Stop can finish a message before its next words are due.
        guard var current = writing, current.row == row else { return }
        guard current.shown < current.words.count else { finishWords(); return }
        let words = current.words[current.shown]
        current.shown += 1
        writing = current
        setText(current.words.prefix(current.shown).joined(), in: current.row)
        emit("session.text.delta", ["sessionID": .string(Self.rootID), "assistantMessageID": .string(current.row), "ordinal": 0,
                                    "delta": .string(words)])
        outcome.later.append(.init(seconds: Self.wordDelay, beat: .words(row)))
    }

    private mutating func finishWords() {
        guard let current = writing else { return }
        writing = nil
        let whole = current.words.joined() + current.tail
        setText(whole, in: current.row)
        emit("session.text.ended", ["sessionID": .string(Self.rootID), "assistantMessageID": .string(current.row), "ordinal": 0,
                                    "text": .string(whole)])
        // A question that came back while the reply was written waits behind it.
        switch current.after {
        case .ask where form == nil && stage == .question: ask(in: current.row)
        case .startTasks:
            startTasks(in: current.row)
            close(current.row)
        case .retest:
            launch(.tests, in: current.row)
            close(current.row)
        default: close(current.row)
        }
        if !waiting.isEmpty, writing == nil { begin(waiting.removeFirst()) }
        rest()
    }

    private mutating func ask(in row: String) {
        questions += 1
        let tool = "call_demo_question_\(questions)", id = "frm_demo_\(questions)"
        let options = OCDemoContent.Link.all.map { link -> OCValue in
            ["value": .string(link.label), "label": .string(link.label), "description": .string(link.path)]
        }
        append(self.tool("question", id: tool, status: "running", input: ["questions": [[
            "header": "Empty cart", "question": .string(OCDemoContent.question), "options": .array(options)
        ]]]), to: row)
        let form: OCValue = [
            "id": .string(id), "sessionID": .string(Self.rootID), "title": "Questions",
            "metadata": ["kind": "question", "tool": ["id": .string(tool), "messageID": .string(row)]],
            "state": ["status": "pending"],
            "fields": [["key": "q0", "type": "string", "title": "Empty cart", "description": .string(OCDemoContent.question),
                        "required": true, "custom": false, "options": .array(options)]]
        ]
        self.form = form
        changed()
        emit("form.created", ["form": form])
    }

    private mutating func settle(_ form: OCValue, state: OCValue) {
        self.form = nil
        guard let row = form["metadata"]["tool"]["messageID"].string, let tool = form["metadata"]["tool"]["id"].string,
              let index = rows.firstIndex(where: { $0["id"].string == row }) else { return }
        rows[index]["content"] = .array(rows[index]["content"].array.map { part in
            guard part["id"].string == tool else { return part }
            var part = part, next = state
            next["input"] = part["state"]["input"]
            next["content"] = []
            part["state"] = next
            return part
        })
        close(row, finish: "tool-calls")
    }

    private mutating func askPermission() {
        permissions += 1
        let request: OCValue = [
            "id": .string("per_demo_\(permissions)"), "sessionID": .string(Self.rootID), "action": "shell",
            "resources": [.string(OCDemoContent.command)], "save": [.string(OCDemoContent.command)],
            "message": .string(stage == .done ? "Run the checkout tests again?" : "Run the checkout tests?"),
            "metadata": ["description": "The test script runs Vitest. This demo only shows sample results."]
        ]
        permission = request
        emit("permission.asked", request)
        emit("session.execution.started", ["sessionID": .string(Self.rootID)])
    }

    private mutating func startTasks(in row: String) {
        for work in Work.allCases { launch(work, in: row) }
    }

    private mutating func retest() {
        tested = true
        rerunning = true
        say("I’m running the checkout tests.", after: .retest)
    }

    private mutating func launch(_ work: Work, in row: String) {
        launches += 1
        let now = tick().int ?? clock
        let again = tasks[work] != nil
        let run = (tasks[work]?.run ?? 0) + 1
        tasks[work] = TaskState(started: tasks[work]?.started ?? now, run: run, viewed: tasks[work]?.viewed)
        if work == .tests, tested { testRuns += 1 }
        var input: OCValue = ["description": .string(name(of: work)), "prompt": .string(brief(work)), "agent": "demo"]
        if again { input["sessionID"] = .string(work.sessionID) }
        append(tool("subagent", id: "call_demo_task_\(launches)", input: input, output: "Started",
                    metadata: ["sessionID": .string(work.sessionID)]), to: row)
        let about: OCValue = ["sessionID": .string(work.sessionID), "parentID": .string(Self.rootID)]
        emit(again ? "session.updated" : "session.created", about)
        emit("session.execution.started", about)
        if again { emit("session.message.content.updated", about) }
        outcome.later.append(.init(seconds: again ? Self.rerunDelay : Self.taskDelays[work] ?? 1, beat: .finish(work, run: run)))
    }

    private mutating func finish(_ work: Work, run: Int) {
        guard var task = tasks[work], task.run == run, task.ended == nil else { return }
        task.ended = tick().int
        tasks[work] = task
        let about: OCValue = ["sessionID": .string(work.sessionID), "parentID": .string(Self.rootID)]
        if work == .dark { emit("artifact.updated", ["id": .string(OCDemoContent.artifactID)]) }
        emit("session.execution.succeeded", about)
        emit("session.idle", about)
        if rerunning, work == .tests {
            rerunning = false
            begin(.reran)
        } else if stage == .working, tasks.count == Work.allCases.count, tasks.values.allSatisfy({ $0.ended != nil }) {
            begin(.report)
        }
    }

    /// The conversation is quiet once nothing is written and no card waits.
    private mutating func rest() {
        guard writing == nil, form == nil, permission == nil, waiting.isEmpty else { return }
        let now = tick()
        idleAt = now.int
        rows.append(["id": .string(nextMessage() + "_idle"), "type": "idle", "sessionID": .string(Self.rootID), "outcome": "succeeded",
                     "time": ["created": now]])
        emit("session.execution.succeeded", ["sessionID": .string(Self.rootID)])
        emit("session.idle", ["sessionID": .string(Self.rootID)])
    }

    // MARK: Small parts

    private mutating func take() -> Outcome {
        defer { outcome = Outcome() }
        return outcome
    }

    private mutating func emit(_ type: String, _ data: OCValue) {
        outcome.events.append(["type": .string(type), "location": ["directory": .string(OCDemoContent.directory)], "data": data])
    }

    private mutating func changed() { emit("session.message.updated", ["sessionID": .string(Self.rootID)]) }

    private mutating func tick() -> OCValue {
        clock = max(clock + 1, Int(Date.now.timeIntervalSince1970 * 1_000))
        return number(clock)
    }

    private mutating func nextMessage() -> String {
        messages += 1
        return "msg_demo_" + String(format: "%04d", messages)
    }

    private mutating func close(_ row: String, finish: String = "stop") {
        guard let index = rows.firstIndex(where: { $0["id"].string == row }) else { return }
        rows[index]["finish"] = .string(finish)
        rows[index]["time"]["completed"] = tick()
        changed()
    }

    private mutating func append(_ part: OCValue, to row: String) {
        guard let index = rows.firstIndex(where: { $0["id"].string == row }) else { return }
        rows[index]["content"] = .array(rows[index]["content"].array + [part])
    }

    private mutating func setText(_ words: String, in row: String) {
        guard let index = rows.firstIndex(where: { $0["id"].string == row }) else { return }
        rows[index]["content"] = .array(rows[index]["content"].array.map { $0["type"] == "text" ? text(words) : $0 })
    }

    private func assistant(_ id: String, in session: String, at time: Int, content: [OCValue], finish: String? = nil,
                           completed: Int? = nil) -> OCValue {
        var row: OCValue = ["id": .string(id), "type": "assistant", "sessionID": .string(session), "agent": "demo", "model": Self.model,
                            "content": .array(content), "time": ["created": number(time)]]
        if let finish { row["finish"] = .string(finish) }
        if let completed { row["time"]["completed"] = number(completed) }
        return row
    }

    private func artifactReceipt(_ id: String) -> OCValue {
        tool("artifact_create", id: id, input: ["title": .string(OCDemoContent.artifactTitle)], output: "Created",
             metadata: ["unboundArtifact": ["id": .string(OCDemoContent.artifactID), "title": .string(OCDemoContent.artifactTitle)]])
    }

    private func text(_ words: String) -> OCValue { ["type": "text", "text": .string(words)] }

    private func tool(_ name: String, id: String, status: String = "completed", input: OCValue, output: String? = nil,
                      metadata: OCValue = .null) -> OCValue {
        var state: OCValue = ["status": .string(status), "input": input]
        if let output { state["content"] = [["type": "text", "text": .string(output)]] }
        if metadata != .null { state["metadata"] = metadata }
        return ["type": "tool", "id": .string(id), "name": .string(name), "state": state]
    }

    private func number(_ value: Int) -> OCValue { .number(Decimal(value)) }
}