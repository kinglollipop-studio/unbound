import Foundation

/// The voice model's own connection. watchOS allows it only while audio is active.
@MainActor
final class WatchVoiceSocket {
    let events: AsyncThrowingStream<OCValue, any Error>
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let reader: Task<Void, Never>

    init(url: URL, token: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1024 * 1024
        let (events, feed) = AsyncThrowingStream.makeStream(of: OCValue.self, throwing: (any Error).self)
        self.session = session
        self.task = task
        self.events = events
        task.resume()
        reader = Task.detached {
            do {
                while !Task.isCancelled {
                    let data: Data = switch try await task.receive() {
                    case .string(let text): Data(text.utf8)
                    case .data(let data): data
                    @unknown default: Data()
                    }
                    if let event = try? JSONDecoder().decode(OCValue.self, from: data) { feed.yield(event) }
                }
                feed.finish()
            } catch { feed.finish(throwing: error) }
        }
    }

    /// Sent in the order of the calls. A lost connection ends `events`.
    func send(_ event: OCValue) {
        guard let json = try? event.json() else { return }
        task.send(.string(json)) { _ in }
    }

    func close() {
        reader.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
