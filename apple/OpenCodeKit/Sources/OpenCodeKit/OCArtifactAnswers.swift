import CoreFoundation
import CryptoKit
import Foundation
import Observation
import SwiftUI

struct OCArtifactAnswer: Codable, Equatable, Sendable {
    let id: String
    let question: String
    let answer: String
}

extension OCPublishedSnapshot {
    /// A live download of an omitted file could belong to a newer revision than this snapshot.
    func answerRevision(for path: String) -> String? {
        guard entry == path, files[path] != nil, omitted.isEmpty else { return nil }
        let value: OCValue = [
            "entry": .string(path), "files": .object(files.mapValues(OCValue.string)),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The bridge only reads and replaces plain answers. Sending is a separate native action.
@MainActor @Observable final class OCArtifactAnswers {
    struct Submission: Codable, Equatable {
        let sessionID: String
        let messageID: String
        let text: String
        let rows: [OCArtifactAnswer]
        let questions: [String]
    }

    private struct Kept: Codable {
        var rows: [OCArtifactAnswer] = []
        var pending: Submission?
        var sent: [OCArtifactAnswer]?
        var expected: Int?
    }

    private final class Reference {
        weak var value: OCArtifactAnswers?
        init(_ value: OCArtifactAnswers) { self.value = value }
    }

    static let bridgeName = "unboundAnswers"
    private static let limit = 16_384
    private static var opened: [URL: Reference] = [:]

    static func open(_ item: OCArtifactItem, profile: String, revision: String) -> OCArtifactAnswers {
        let name = OCDraftFile.path(profile: profile, id: "artifact-answers:" + item.pinID + ":" + revision)
        let file = name.deletingLastPathComponent().appending(path: "ArtifactAnswers").appending(path: name.lastPathComponent)
        if let draft = opened[file]?.value { return draft }
        opened = opened.filter { $0.value.value != nil }
        let draft = OCArtifactAnswers(file: file)
        opened[file] = Reference(draft)
        return draft
    }

    private var kept: Kept
    private let file: URL
    private(set) var sending = false
    private(set) var problem: String?

    var rows: [OCArtifactAnswer] { kept.rows }
    var pending: Submission? { kept.pending }
    var sent: [OCArtifactAnswer]? { kept.sent }
    var expected: Int? { kept.expected }
    var toSend: [OCArtifactAnswer] { pending?.rows ?? rows }
    var answerCount: Int { toSend.count }
    var allAnswered: Bool { expected.map { answerCount >= $0 } ?? false }
    var isSent: Bool { pending == nil && sent == rows && !rows.isEmpty }
    var isVisible: Bool { !rows.isEmpty || pending != nil }

    init(file: URL) {
        self.file = file
        kept = (try? JSONDecoder().decode(Kept.self, from: Data(contentsOf: file))) ?? Kept()
    }

    func handle(_ body: Any) throws -> Any {
        guard let message = body as? String, message.utf8.count <= Self.limit,
              let json = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any] else {
            throw OCError("Invalid artifact answers.")
        }
        switch json["action"] as? String {
        case "load" where json.count == 1:
            return String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        case "save" where (2...3).contains(json.count):
            guard Set(json.keys).isSubset(of: ["action", "answers", "expected"]),
                  let entries = json["answers"] as? [[String: String]], entries.count <= 32 else {
                throw OCError("Invalid artifact answers.")
            }
            var expected: Int?
            if let value = json["expected"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.rounded() == number.doubleValue,
                      (1...32).contains(number.intValue) else {
                    throw OCError("Invalid artifact answers.")
                }
                expected = number.intValue
            }
            let rows = try entries.map { row in
                guard row.count == 3, let id = row["id"], let question = row["question"], let answer = row["answer"] else {
                    throw OCError("Invalid artifact answer.")
                }
                return OCArtifactAnswer(id: id, question: question, answer: answer)
            }
            try save(rows, expected: expected)
            return true
        default: throw OCError("Unsupported artifact answer action.")
        }
    }

    func save(_ rows: [OCArtifactAnswer], expected: Int? = nil) throws {
        let rows = rows.map { row in
            OCArtifactAnswer(id: row.id,
                             question: row.question.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                             answer: row.answer.replacingOccurrences(of: "\r\n", with: "\n")
                                 .replacingOccurrences(of: "\r", with: "\n")
                                 .replacingOccurrences(of: "\t", with: " "))
        }
        guard expected.map({ (1...32).contains($0) }) ?? true,
              rows.count <= 32, Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ row in
                  Self.valid(row.id, upTo: 80) && row.id.utf8.allSatisfy {
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
                  }
                  && Self.valid(row.question, upTo: 512) && Self.valid(row.answer, upTo: 2_048, multiline: true)
              }), try JSONEncoder().encode(rows).count <= Self.limit else {
            throw OCError("Invalid artifact answers.")
        }
        if rows != self.rows || expected != self.expected {
            var next = kept
            next.rows = rows
            next.expected = expected
            try store(next)
        }
    }

    private static func valid(_ text: String, upTo limit: Int, multiline: Bool = false) -> Bool {
        guard text.utf8.count <= limit, text.contains(where: { !$0.isWhitespace }) else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 10: multiline
            case 0...31, 127...159, 0x2028...0x202E, 0x2066...0x2069: false
            default: true
            }
        }
    }

    func preview(title: String, publication: String) -> String {
        if let pending { return pending.text }
        return Self.prompt(title: title, publication: publication, rows: rows)
    }

    static func prompt(title: String, publication: String, rows: [OCArtifactAnswer]) -> String {
        let title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let lines = rows.enumerated().map { i, row in
            "\(i + 1). \(row.question)\n   " + row.answer.replacingOccurrences(of: "\n", with: "\n   ")
        }
        return "My answers to the artifact “\(title)” (\(publication)):\n\n" + lines.joined(separator: "\n")
    }

    func send(title: String, publication: String, rows: [OCArtifactAnswer],
              chat: @MainActor () async throws -> String,
              questions: @MainActor (String) async throws -> [String] = { _ in [] },
              _ deliver: @MainActor (Submission) async throws -> Void) async {
        guard !sending, !isSent, !rows.isEmpty, rows == toSend else { return }
        (sending, problem) = (true, nil)
        let isRetry = pending != nil
        defer { sending = false }
        do {
            let submission: Submission
            if let pending {
                do {
                    let target = try await chat()
                    guard pending.sessionID == target else {
                        problem = String(localized: "Retry from the conversation where you first sent these answers.")
                        return
                    }
                } catch {
                    // The original conversation may be archived or gone. Deliver to its saved ID so the
                    // server can either admit the same message or confirm that the chat is missing.
                }
                submission = pending
            } else {
                let target = try await chat()
                let openQuestions = try await questions(target)
                submission = .init(sessionID: target, messageID: OCSessionClient.newMessageID(),
                                   text: Self.prompt(title: title, publication: publication, rows: rows), rows: rows,
                                   questions: openQuestions)
                var next = kept
                next.pending = submission
                try store(next)
            }
            try Task.checkCancellation()
            do { try await deliver(submission) }
            catch {
                // A confirmed deletion, or a refusal of the first attempt itself, means the saved
                // message wasn't admitted, so the answers can be edited. A refusal during a retry
                // only settles that retry; the earlier attempt may already have been admitted.
                let deleted = (error as? OCError)?.missingSessionID == submission.sessionID
                if deleted || (!isRetry && Self.confirmedNonDelivery(error)) {
                    var next = kept
                    next.pending = nil
                    try store(next)
                }
                throw error
            }
            var next = kept
            next.pending = nil
            next.sent = submission.rows
            try store(next)
        } catch {
            // A lost receipt may mean the chat has it. Keep the same ID, text and destination on retry.
            problem = OCServerSelection.explain(error)
        }
    }

    /// True only when this first attempt was refused by the prompt endpoint itself, or
    /// never left the device. Other calls and post-admission errors prove nothing.
    private static func confirmedNonDelivery(_ error: Error) -> Bool {
        if error.provesRequestWasNotSent { return true }
        guard let error = error as? OCError, error.status != 404 else { return false }
        return error.promptRefusal
    }

    /// Gives the answers back to the editor when a frozen retry should no longer be offered.
    func discardPending() {
        guard pending != nil, !sending else { return }
        do {
            var next = kept
            next.pending = nil
            try store(next)
            problem = nil
        } catch {
            problem = OCServerSelection.explain(error)
        }
    }

    private func store(_ next: Kept) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try OCArtifactComments.writeDraft(next, to: file)
        kept = next
    }
}

/// A slim bar over the page: a summary that opens the readable answers, and the one native send action.
struct OCArtifactAnswerDock: View {
    let answers: OCArtifactAnswers
    let send: () -> Void
    var onHeightChange: (CGFloat) -> Void = { _ in }
    @Environment(\.duetPalette) private var palette
    @State private var showingList = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem = answers.problem, !answers.isSent {
                Text("Couldn’t confirm sending. \(problem)")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("artifacts.answers.problem")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    summary(wraps: false)
                    Spacer(minLength: 8)
                    action
                }
                VStack(alignment: .leading, spacing: 8) {
                    summary(wraps: true)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        action
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(palette.surface, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .frame(maxWidth: 420)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.height } action: { height in onHeightChange(height) }
        .sheet(isPresented: $showingList) {
            OCArtifactAnswerList(answers: answers, send: send)
        }
        .onChange(of: answers.isSent) {
            if answers.isSent { AccessibilityNotification.Announcement(String(localized: "Answers sent")).post() }
        }
    }

    private var summaryText: String {
        let count = answers.answerCount
        if let expected = answers.expected {
            return answers.allAnswered ? "All \(expected) answered" : "\(count) of \(expected) answered"
        }
        return count == 1 ? "1 answer" : "\(count) answers"
    }

    private var quiet: Bool {
        answers.expected != nil && !answers.allAnswered && !answers.isSent
    }

    private func summary(wraps: Bool) -> some View {
        Button { showingList = true } label: {
            HStack(spacing: 6) {
                if answers.isSent {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.ok)
                        .accessibilityHidden(true)
                    Text("Answers sent")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(palette.ink)
                } else {
                    Text(verbatim: summaryText)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(quiet ? palette.muted : palette.ink)
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.muted)
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: !wraps, vertical: wraps)
            .frame(minHeight: 44)
            .contentShape(.rect)
            .padding(.trailing, 2)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(answers.isSent ? "artifacts.answers.sent" : "artifacts.answers.summary")
        .accessibilityHint("Shows your answers")
    }

    @ViewBuilder private var action: some View {
        if answers.isSent {
            EmptyView()
        } else if answers.sending {
            OCArtifactDockButton("Sending…", main: true) {}
                .disabled(true)
                .accessibilityIdentifier("artifacts.answers.send")
        } else if answers.pending != nil {
            HStack(spacing: 8) {
                OCArtifactDockButton("Edit answers", action: answers.discardPending)
                    .accessibilityIdentifier("artifacts.answers.discard")
                OCArtifactDockButton("Retry sending", main: true, action: send)
                    .accessibilityIdentifier("artifacts.answers.send")
            }
        } else if answers.expected != nil && !answers.allAnswered {
            EmptyView()
        } else {
            OCArtifactDockButton(answers.expected == nil ? "Send" : "Send answers", main: true, action: send)
                .accessibilityIdentifier("artifacts.answers.send")
        }
    }
}

/// The readable questions and answers behind the bar, without the message heading or artifact ID.
private struct OCArtifactAnswerList: View {
    let answers: OCArtifactAnswers
    let send: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Your answers")
                    .font(.headline).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Done") { dismiss() }
                    .font(.body.weight(.medium))
                    .foregroundStyle(palette.accentInk)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("artifacts.answers.list.done")
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 4)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(answers.toSend.enumerated()), id: \.element.id) { _, row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: row.question)
                                .font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
                            Text(verbatim: row.answer)
                                .font(.body).foregroundStyle(palette.ink)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: "\(row.question): \(row.answer)"))
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = answers.problem, !answers.isSent {
                Text("Couldn’t confirm sending. \(problem)")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 10)
            }
            if !answers.isSent {
                Divider()
                HStack {
                    if answers.pending != nil, !answers.sending {
                        OCArtifactDockButton("Edit answers") {
                            answers.discardPending()
                            dismiss()
                        }
                        .accessibilityIdentifier("artifacts.answers.list.edit")
                        Spacer(minLength: 8)
                    } else {
                        Spacer(minLength: 0)
                    }
                    OCArtifactDockButton(answers.sending ? "Sending…" : answers.pending == nil ? "Send answers" : "Retry sending",
                                         main: true) {
                        send()
                        dismiss()
                    }
                    .disabled(answers.sending)
                    .accessibilityIdentifier("artifacts.answers.list.send")
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
        }
        .foregroundStyle(palette.ink)
        .background(palette.background)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 380, idealWidth: 460, maxWidth: 520, minHeight: 360, idealHeight: 520, maxHeight: 640)
        #endif
    }
}
