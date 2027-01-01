import SwiftUI

/// What the pill under a running conversation says, and how the mark moves.
/// The words come from OpenCode's own record of the work.
struct OCWorkingStatus: Equatable, Sendable {
    var line: String
    var motion = UnboundMotion.bubbles
    /// Playful words fill the wait between steps. They never stand in for a
    /// running step, a failure or a retry.
    var playful = false

    init(last: OCMessage?, step: String?) {
        let reply = last?.type == "assistant" ? last : nil
        let tools = reply?.parts.compactMap(\.tool) ?? []
        let tool = tools.last(where: \.inProgress) ?? tools.last
        if let tool, tool.inProgress {
            let title = tool.activityTitle
            line = title.hasSuffix("…") ? title : title + "…"
            motion = tool.writes ? .scribble : .hop
        } else if reply?.retryAttempt != nil {
            line = String(localized: "Trying again…")
        } else {
            line = step ?? String(localized: "Thinking…")
            playful = tool?.activityFailed != true && (reply?.raw["error"] ?? .null) == .null
        }
    }

    /// "Step 3 of 5: Check the new hours…", or nil when no step is under way.
    static func step(_ items: [OCSessionTodo]) -> String? {
        guard let position = OCStepPosition(items),
              let item = items.first(where: { $0.status == "in_progress" }) else { return nil }
        return "\(position.label): \(item.content)…"
    }

    /// A list from before the owner's last message may belong to other work.
    static func step(in rows: [OCMessage], boundary: String?) -> String? {
        let end = boundary.flatMap { key in rows.firstIndex { $0.id == key } } ?? rows.endIndex
        let active = rows[..<end]
        guard !active.isEmpty else { return nil }
        let start = active.lastIndex { $0.type == "user" } ?? active.startIndex
        return OCSessionTodo.latest(Array(active[start...]), boundary: nil).flatMap { step($0) }
    }

    static func completedTools(in message: OCMessage?) -> Int {
        message?.parts.count { $0.tool?.status == "completed" } ?? 0
    }
}

extension OCToolCard {
    /// Writing has its own motion, on its own or inside a script.
    var writes: Bool {
        let calls = innerCalls
        let tool = (calls.last(where: \.running) ?? calls.last)?.tool ?? name
        return ["write", "edit", "multiedit", "patch", "apply_patch", "todowrite", "artifact_create", "artifact_update"]
            .contains(OCActionWords.action(tool))
    }
}

enum OCPlayfulWords {
    static let all = [
        "Percolating", "Untangling", "Unspooling", "Connecting the dots", "Chewing on it", "Turning it over",
        "Stirring the pot", "Lining up ducks", "Squinting at it", "Sharpening pencils", "Looping the loop",
        "Humming along", "Letting it steep", "Kneading", "Doodling", "Shaking the snow globe",
        "Jiggling the handle", "Juggling", "Bubbling up", "Unknotting", "Nibbling at it", "Loosening up",
        "Off the leash", "Thinking in cursive",
    ]

    /// Steps through the list out of order, and shows every word before one comes back.
    static func word(_ turn: Int, from start: Int) -> String { all[(start + turn * 7) % all.count] + "…" }
}

/// A view of its own, so that a new word never lays out the conversation again.
struct OCWorkingPill: View {
    let thread: OCThread
    let active: Bool
    @State private var step: String?
    @State private var word: String?
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// Look for the checklist only when a step ends, not with every streamed word.
    private struct Progress: Equatable {
        let last, boundary: String?
        let finished: Int
    }

    private struct Turn: Equatable {
        let status: OCWorkingStatus
        let running: Bool
    }

    var body: some View {
        let last = thread.rows.last
        let status = OCWorkingStatus(last: last, step: step)
        let line = status.playful ? word ?? status.line : status.line
        HStack(spacing: 8) {
            UnboundWorkingMark(size: 28, motion: status.motion, active: active)
            Text(verbatim: line).font(.subheadline).lineLimit(1).contentTransition(.opacity)
        }
        .foregroundStyle(palette.muted)
        .padding(.leading, 7).padding(.trailing, 15).padding(.vertical, 5)
        .background(palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: line)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Working")
        .accessibilityIdentifier("conversation.running")
        .onChange(of: Progress(last: last?.id, boundary: thread.session.raw["revert"]["messageID"].string,
                               finished: OCWorkingStatus.completedTools(in: last)),
                  initial: true) { _, now in
            step = OCWorkingStatus.step(in: thread.rows, boundary: now.boundary)
        }
        .task(id: Turn(status: status, running: active && scenePhase == .active)) {
            word = nil
            guard status.playful, active, scenePhase == .active else { return }
            let start = Int.random(in: OCPlayfulWords.all.indices)
            var turn = 0
            // The real status comes first and returns after every word.
            while (try? await Task.sleep(for: .seconds(4))) != nil {
                word = OCPlayfulWords.word(turn, from: start)
                turn += 1
                guard (try? await Task.sleep(for: .seconds(4))) != nil else { return }
                word = nil
            }
        }
    }
}
