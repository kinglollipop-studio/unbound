import Foundation
import Observation

/// Saves the project choice, then updates that main conversation through OpenCode.
@MainActor @Observable
final class OCProjectRouting {
    private struct Choice {
        let expected: OCSession
        let client: OCModelClient
        let model: OCModelReference
        let agent: String?
        let save: @MainActor () async throws -> OCFile?
        let accept: @MainActor (OCSession) -> Void
    }

    private var failed: (choice: Choice, saved: OCFile?)?
    private(set) var status: String?
    private(set) var problem: String?
    private(set) var needsFileReview = false
    private(set) var inFlight: Task<Bool, Never>?

    @discardableResult
    func start(expected: OCSession, client: OCModelClient, model: OCModelReference, agent: String?,
               save: @escaping @MainActor () async throws -> OCFile?,
               accept: @escaping @MainActor (OCSession) -> Void) -> Task<Bool, Never>? {
        guard inFlight == nil, expected.isSidebarChannel, expected.archivedAt == nil else { return nil }
        return run(Choice(expected: expected, client: client, model: model, agent: agent, save: save, accept: accept))
    }

    @discardableResult
    func retry() -> Task<Bool, Never>? {
        guard inFlight == nil, !needsFileReview, let failed else { return nil }
        return run(failed.choice, saved: failed.saved)
    }

    func didReviewFile() {
        guard needsFileReview else { return }
        needsFileReview = false
        failed = nil
        problem = nil
    }

    private func run(_ choice: Choice, saved: OCFile? = nil) -> Task<Bool, Never> {
        failed = nil
        problem = nil
        needsFileReview = false
        status = saved == nil ? String(localized: "Saving project routing…")
            : String(localized: "Saved to the project. Updating this conversation…")
        let task = Task {
            defer { inFlight = nil; status = nil }
            var verified = saved
            do {
                if let saved {
                    // Retry the native change only, and only if it is still the saved choice.
                    _ = try await saved.verifyUnchanged(api: choice.client.api)
                } else {
                    verified = try await choice.save()
                    guard verified != nil else { return true }
                }
                try Task.checkCancellation()
                status = String(localized: "Saved to the project. Updating this conversation…")
                let session = try await choice.client.applyProjectRouting(model: choice.model, agent: choice.agent,
                                                                          to: choice.expected)
                try Task.checkCancellation()
                choice.accept(session)
                return true
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return false }
                failed = (choice, verified)
                needsFileReview = verified == nil && (error as? OCError)?.status == 409
                let reason = OCServerSelection.explain(error)
                problem = verified == nil
                    ? String(localized: "Couldn’t confirm the project setting. \(reason)")
                    : String(localized: "Saved to the project, but couldn’t confirm the change in this conversation. \(reason)")
                return false
            }
        }
        inFlight = task
        return task
    }
}