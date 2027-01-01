import Foundation

/// Read a single ordered stream off the main actor. Awaiting delivery gives it
/// back-pressure and makes connection, heartbeat and request events boundaries.
enum OCWorkspaceEventFrame: Sendable {
    case heartbeat
    case event(OCValue)

    @concurrent
    static func read(_ bytes: URLSession.AsyncBytes,
                     deliver: @MainActor @Sendable (Self) -> Bool) async throws {
        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let frame: Self
            if line == ": heartbeat" {
                frame = .heartbeat
            } else if line.hasPrefix("data:"),
                      let event = try? decoder.decode(Payload.self, from: Data(line.dropFirst(5).utf8)) {
                frame = .event(event.value)
            } else {
                continue
            }
            guard await deliver(frame) else { throw CancellationError() }
        }
    }

    /// History, not this stream, owns the tool output. Only Watch consumes
    /// screenshots/page summaries and only the board consumes checklist metadata.
    /// Leave unknown events intact, including extension and recovery events.
    struct Payload: Decodable {
        let value: OCValue

        init(from decoder: Decoder) throws {
            let envelope = try decoder.container(keyedBy: Key.self)
            let type = try envelope.decode(String.self, forKey: Key("type"))
            let fields: [String]
            switch type {
            case "session.tool.input.started", "session.tool.called", "session.tool.progress",
                 "session.tool.success", "session.tool.failed":
                fields = ["sessionID", "assistantMessageID", "parentID", "id", "name", "input", "metadata", "content", "error"]
            case "session.reasoning.delta", "session.step.first-token":
                fields = ["sessionID", "parentID"]
            default:
                value = try OCValue(from: decoder)
                return
            }
            guard let data = try? envelope.nestedContainer(keyedBy: Key.self, forKey: Key("data")),
                  (try? data.decode(String.self, forKey: Key("sessionID"))) != nil else {
                value = try OCValue(from: decoder)
                return
            }
            var projected: OCValue = ["type": .string(type)]
            for key in ["location", "durable"] {
                projected[key] = try envelope.decodeIfPresent(OCValue.self, forKey: Key(key)) ?? .null
            }
            var payload: [String: OCValue] = [:]
            for field in fields {
                guard let item = try data.decodeIfPresent(OCValue.self, forKey: Key(field)) else { continue }
                if field == "content" {
                    payload[field] = .array(item.array.filter {
                        $0["type"] == "file" || $0["text"].string.map {
                            OCWatchLog.pause($0) != nil || OCWatchPage(reported: $0) != nil
                        } == true
                    })
                } else {
                    payload[field] = item
                }
            }
            projected["data"] = .object(payload)
            value = projected
        }

        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(_ name: String) { stringValue = name }
            init?(stringValue: String) { self.init(stringValue) }
            init?(intValue: Int) { return nil }
        }
    }
}
