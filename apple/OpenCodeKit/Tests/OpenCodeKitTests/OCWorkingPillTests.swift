import Foundation
import QuartzCore
import Testing
@testable import OpenCodeKit

@Suite struct OCWorkingPillTests {
    private func reply(_ parts: [OCValue], extra: [String: OCValue] = [:]) throws -> OCMessage {
        var raw: [String: OCValue] = ["id": "msg_reply", "type": "assistant", "content": .array(parts)]
        raw.merge(extra) { $1 }
        return try OCMessage(raw: .object(raw))
    }

    private func tool(_ name: String, _ status: String, calls: [OCValue] = []) -> OCValue {
        ["type": "tool", "id": .string("prt_" + name), "name": .string(name),
         "state": ["status": .string(status), "input": [:], "metadata": ["toolCalls": .array(calls)]]]
    }

    @Test func aRunningStepAlwaysShowsItsRealName() throws {
        let reading = OCWorkingStatus(last: try reply([tool("read", "running")]), step: "Step 1 of 2: Look…")
        #expect(reading.line == "Reading a file…")
        #expect(reading.motion == .hop)
        #expect(!reading.playful)
        let writing = OCWorkingStatus(last: try reply([tool("opencode_edit", "running")]), step: nil)
        #expect(writing.line == "Making changes…")
        #expect(writing.motion == .scribble)
        #expect(OCWorkingStatus(last: try reply([tool("mystery", "running")]), step: nil).line == "Working…")
    }

    @Test func aScriptMovesLikeTheActionItRuns() throws {
        let script = tool("execute", "running", calls: [["tool": "read", "status": "completed"], ["tool": "write", "status": "running"]])
        let status = OCWorkingStatus(last: try reply([script]), step: nil)
        #expect(status.line == "Saving a file…")
        #expect(status.motion == .scribble)
    }

    @Test func playfulWordsWaitForAGapBetweenSteps() throws {
        let thinking = OCWorkingStatus(last: try reply([tool("read", "completed")]), step: nil)
        #expect(thinking.line == "Thinking…")
        #expect(thinking.motion == .bubbles)
        #expect(thinking.playful)
        #expect(OCWorkingStatus(last: nil, step: "Step 2 of 3: Check…").line == "Step 2 of 3: Check…")
    }

    @Test func aFailureOrRetryIsNeverPlayful() throws {
        #expect(!OCWorkingStatus(last: try reply([tool("bash", "error")]), step: nil).playful)
        #expect(!OCWorkingStatus(last: try reply([], extra: ["error": ["type": "unknown"]]), step: nil).playful)
        let retry = OCWorkingStatus(last: try reply([], extra: ["retry": ["attempt": 2]]), step: nil)
        #expect(retry.line == "Trying again…")
        #expect(!retry.playful)
    }

    @Test func theChecklistNamesTheStepUnderWay() {
        let items = [OCSessionTodo(id: 0, content: "Dropped", status: "cancelled"),
                     OCSessionTodo(id: 1, content: "Read", status: "completed"),
                     OCSessionTodo(id: 2, content: "Check the hours", status: "in_progress")]
        #expect(OCWorkingStatus.step(items) == "Step 2 of 2: Check the hours…")
        #expect(OCWorkingStatus.step(Array(items.prefix(2))) == nil)
    }

    @Test func aChecklistFromAnEarlierRequestIsNotShown() throws {
        let list: OCValue = ["type": "tool", "id": "prt_list", "name": "todowrite",
                             "state": ["status": "completed", "input": ["todos": [["content": "Check", "status": "in_progress"]]]]]
        let ask = try OCMessage(raw: ["id": "msg_ask", "type": "user", "text": "And now?"])
        let answer = try reply([list])
        #expect(OCWorkingStatus.step(in: [ask, answer], boundary: nil) == "Step 1 of 1: Check…")
        #expect(OCWorkingStatus.step(in: [answer, ask], boundary: nil) == nil)
    }

    @Test func aStillRunningParallelToolStaysVisibleAfterALaterToolFinishes() throws {
        let status = OCWorkingStatus(last: try reply([tool("opencode_edit", "running"), tool("read", "completed")]), step: nil)
        #expect(status.line == "Making changes…")
        #expect(status.motion == .scribble)
        #expect(!status.playful)
    }

    @Test func completedToolsChangesWhenPendingToolCompletes() throws {
        let pending = try reply([tool("todowrite", "pending")])
        let completed = try reply([tool("todowrite", "completed")])
        #expect(OCWorkingStatus.completedTools(in: pending) == 0)
        #expect(OCWorkingStatus.completedTools(in: completed) == 1)
        let overlappingBefore = try reply([tool("todowrite", "running"), tool("read", "pending")])
        let overlappingAfter = try reply([tool("todowrite", "completed"), tool("read", "running")])
        #expect(OCWorkingStatus.completedTools(in: overlappingBefore) == 0)
        #expect(OCWorkingStatus.completedTools(in: overlappingAfter) == 1)
    }

    @Test func aRewoundChecklistBeforeTheLastUserMessageIsIgnored() throws {
        func checklist(_ id: String, _ title: String) throws -> OCMessage {
            let list: OCValue = ["type": "tool", "id": .string("prt_" + id), "name": "todowrite",
                                 "state": ["status": "completed", "input": ["todos": [["content": .string(title), "status": "in_progress"]]]]]
            return try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": [list]])
        }
        let firstAsk = try OCMessage(raw: ["id": "msg_1", "type": "user", "text": "First"])
        let firstReply = try checklist("msg_2", "Keep")
        let revertedAsk = try OCMessage(raw: ["id": "msg_3", "type": "user", "text": "Reverted"])
        let revertedReply = try checklist("msg_4", "Drop")
        let laterAsk = try OCMessage(raw: ["id": "msg_5", "type": "user", "text": "Later"])
        let laterReply = try checklist("msg_6", "Also drop")
        #expect(OCWorkingStatus.step(in: [firstAsk, firstReply, revertedAsk, revertedReply, laterAsk, laterReply],
                                     boundary: "msg_3") == "Step 1 of 1: Keep…")
        #expect(OCWorkingStatus.step(in: [revertedAsk, revertedReply, laterAsk, laterReply], boundary: "msg_3") == nil)
    }

    @Test func everyWordShowsBeforeOneComesBack() {
        let count = OCPlayfulWords.all.count
        #expect(Set(OCPlayfulWords.all).count == count)
        #expect(Set((0..<count).map { OCPlayfulWords.word($0, from: 5) }).count == count)
    }

    @Test(arguments: [UnboundMotion.bubbles, .scribble, .hop, .sway])
    func theMotionStaysInsideItsRoom(_ motion: UnboundMotion) {
        for frame in 0..<600 {
            let pose = UnboundPose(motion, time: Double(frame) / 30)
            #expect(pose.beams.count == 3 && pose.bubbles.count == 3)
            #expect(pose.beams.allSatisfy { (0...1).contains($0.opacity) })
            #expect(pose.beams.allSatisfy { (0...1.7).contains($0.length) && (0...4.01).contains($0.push) })
            #expect(pose.line.lowerBound >= 0 && pose.line.upperBound <= 1)
            #expect((0...12.01).contains(pose.rise))
            #expect(pose.bubbles.allSatisfy { $0.y > 10 && $0.radius < 9 && (0...1).contains($0.opacity) })
        }
    }

    /// Core Animation repeats one period, so it has to end where it begins.
    @Test(arguments: [UnboundMotion.bubbles, .scribble, .hop, .sway])
    func theMotionRepeatsWithoutAJump(_ motion: UnboundMotion) {
        for step in [0.1, 0.5, 1.3, 2.2] {
            let one = UnboundPose(motion, time: motion.period + step), two = UnboundPose(motion, time: motion.period * 2 + step)
            #expect(abs(one.bend - two.bend) < 1e-6 && abs(one.lift - two.lift) < 1e-6)
            #expect(abs(one.tilt - two.tilt) < 1e-6 && abs(one.rise - two.rise) < 1e-6)
            #expect(abs(one.line.upperBound - two.line.upperBound) < 1e-6)
            #expect(zip(one.beams, two.beams).allSatisfy { abs($0.length - $1.length) < 1e-6 && abs($0.opacity - $1.opacity) < 1e-6 })
            #expect(zip(one.bubbles, two.bubbles).allSatisfy { abs($0.y - $1.y) < 1e-6 && abs($0.opacity - $1.opacity) < 1e-6 })
        }
    }

    @Test(arguments: [UnboundMotion.bubbles, .scribble, .hop, .sway]) @MainActor
    func coreAnimationKeepsTheMarkMoving(_ motion: UnboundMotion) throws {
        let view = UnboundMovingMarkView()
        view.show(motion, size: 28)
        let shapes = try #require(view.canvas.sublayers).filter { !$0.isHidden }
        #expect(shapes.count == (motion == .bubbles ? 7 : motion == .scribble ? 5 : 4))
        for shape in shapes {
            let path = try #require(shape.animation(forKey: "path") as? CAKeyframeAnimation)
            #expect(path.repeatCount == .infinity && !path.isRemovedOnCompletion)
            #expect(path.values?.count == Int((motion.period * 30).rounded()))
            #expect(path.keyTimes?.count == (path.values?.count ?? 0) + 1)
            #expect((shape.animation(forKey: "path.intro") != nil) == (motion == .bubbles))
        }
    }
}
