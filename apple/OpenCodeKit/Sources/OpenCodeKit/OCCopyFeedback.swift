import Foundation
import Observation

@MainActor @Observable
final class OCCopyFeedback {
    private var receipts: [String: UUID] = [:]

    func isCopied(_ key: String) -> Bool { receipts[key] != nil }

    @discardableResult
    func copy(_ text: String, key: String, write: (String) -> Bool,
              wait: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(2)) }) -> Task<Void, Never>? {
        guard write(text) else {
            receipts[key] = nil
            return nil
        }
        let receipt = UUID()
        receipts[key] = receipt
        return Task { [weak self] in
            await wait()
            guard let self, receipts[key] == receipt else { return }
            receipts[key] = nil
        }
    }
}
