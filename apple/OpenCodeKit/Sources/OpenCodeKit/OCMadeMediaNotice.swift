import Foundation

/// The two kinds of file OpenCode makes with a model in the background.
enum OCMadeKind: String, CaseIterable, Identifiable, Sendable {
    case picture = "image", video

    var id: Self { self }
    /// OpenCode names the tool, its permission and its setting after the kind.
    var tool: String { "generate_" + rawValue }
    var setting: String { rawValue + "_generate" }

    init?(tool: String?) {
        guard let kind = Self.allCases.first(where: { $0.tool == tool }) else { return nil }
        self = kind
    }
}

/// Identify a model-generated media receipt without decoding its files.
struct OCMadeMediaNotice {
    enum State: String, Sendable { case finished = "completed", failed = "error", stopped = "cancelled" }

    let kind: OCMadeKind
    let state: State

    init?(_ message: OCMessage) {
        let notice = message.raw["metadata"]
        guard message.type == "synthetic", let kind = OCMadeKind(tool: notice["source"].string),
              let state = notice["state"].string.flatMap(State.init(rawValue:)) else { return nil }
        self.kind = kind
        self.state = state
    }
}
