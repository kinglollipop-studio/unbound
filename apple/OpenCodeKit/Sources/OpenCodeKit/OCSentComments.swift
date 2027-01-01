import Foundation

/// The part of an artifact a comment is about.
struct OCArtifactPart: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case heading, paragraph, item, term, detail, cell, quote, code, caption, picture, video, drawing, button, control
        case words, spot, pageSpot, part, wholePage

        /// How the message to the agent names it.
        var name: String {
            switch self {
            case .item: "list item"
            case .drawing: "drawing or chart"
            case .control: "control"
            case .words: "words"
            case .spot: "spot in the picture"
            case .pageSpot: "spot"
            case .wholePage: "whole page"
            default: rawValue
            }
        }

        var title: String {
            switch self {
            case .picture, .spot: String(localized: "The picture")
            case .pageSpot: String(localized: "This spot")
            case .wholePage: String(localized: "Whole page")
            case .video: String(localized: "The video")
            case .drawing: String(localized: "The drawing")
            case .control, .button: String(localized: "This control")
            default: String(localized: "This part")
            }
        }
    }

    let kind: Kind
    /// Its own words, shortened.
    let quote: String
    /// Helps the agent find it, such as `under “Costs”`.
    let place: String
    /// The file it is in.
    let path: String
    /// Finds it again on the screen. The agent never sees this.
    let anchor: String
    /// Optional so drafts and sent metadata from older versions still decode unchanged.
    let location: Location?
    let view: PageView?
    let preview: String?
    /// Older prerelease records used "spot"; their sent text must still match their metadata.
    private let pageSpotUsesPartName: Bool?

    struct Location: Codable, Hashable, Sendable {
        let x, y, pageX, pageY: Double
        let identity: String
        let layout: String?
        let background: String?
    }

    struct PageView: Codable, Hashable, Sendable {
        let key: String
        let label: String
        let witness: String?
    }

    var title: String { quote.isEmpty ? kind.title : kind == .words ? "“\(quote)”" : quote }

    var sentence: String {
        let name = kind == .pageSpot && pageSpotUsesPartName == true ? Kind.part.name : kind.name
        return ["The " + name, quote.isEmpty || kind == .pageSpot ? nil : "“\(quote)”", place.isEmpty ? nil : place]
            .compactMap { $0 }.joined(separator: " ")
    }

    init(kind: Kind, quote: String, place: String = "", path: String, anchor: String,
         location: Location? = nil, view: PageView? = nil, preview: String? = nil, pageSpotUsesPartName: Bool? = true) {
        self.kind = kind
        self.quote = Self.shortened(quote)
        self.place = place
        self.path = path
        self.anchor = anchor
        self.location = location
        self.view = view
        self.preview = preview
        self.pageSpotUsesPartName = kind == .pageSpot ? pageSpotUsesPartName : nil
    }

    private static let pageSpotDraftAnchor = "unbound-page-spot:"
    private static let wholePageAnchor = "unbound-whole-page"

    static func wholePage(_ path: String) -> Self {
        .init(kind: .wholePage, quote: "", path: path, anchor: wholePageAnchor)
    }

    /// Tonight's client knows generic parts, not page spots. Keep the location in plain words
    /// for that client's prompt, and keep the precise position in the opaque anchor it rewrites.
    /// Identical spots need identical anchors because that client compares them as strings.
    func forDraft() throws -> Self {
        if kind == .wholePage {
            return .init(kind: .part, quote: "", place: "on the whole page", path: path, anchor: Self.wholePageAnchor)
        }
        guard kind == .pageSpot else { return self }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self)
        return .init(kind: .part, quote: "", place: place, path: path,
                     anchor: Self.pageSpotDraftAnchor + data.base64EncodedString())
    }

    var restoredFromDraft: Self {
        if kind == .part, anchor == Self.wholePageAnchor { return Self.wholePage(path) }
        guard kind == .part, anchor.hasPrefix(Self.pageSpotDraftAnchor),
              let data = Data(base64Encoded: String(anchor.dropFirst(Self.pageSpotDraftAnchor.count))),
              let spot = try? JSONDecoder().decode(Self.self, from: data),
              spot.kind == .pageSpot, spot.path == path, spot.place == place else { return self }
        return spot
    }

    /// A part as a page describes it.
    init?(page row: OCValue, path: String) {
        guard let anchor = row["anchor"].string, !anchor.isEmpty else { return nil }
        let kind = Kind(rawValue: row["kind"].string ?? "") ?? .part
        let point = row["location"], context = row["view"]
        var location: Location?
        var view: PageView?
        if kind == .pageSpot {
            func coordinate(_ name: String) -> Double? {
                guard let value = point[name].decimal else { return nil }
                let coordinate = NSDecimalNumber(decimal: value).doubleValue
                return coordinate.isFinite ? coordinate : nil
            }
            guard let x = coordinate("x"), let y = coordinate("y"), let pageX = coordinate("pageX"), let pageY = coordinate("pageY"),
                  (0...1).contains(pageX), (0...1).contains(pageY), let identity = point["identity"].string, !identity.isEmpty else { return nil }
            location = .init(x: x, y: y, pageX: pageX, pageY: pageY, identity: identity,
                             layout: point["layout"].string, background: point["background"].string)
        }
        if let key = context["key"].string, let label = context["label"].string, !key.isEmpty {
            view = .init(key: key, label: Self.shortened(label), witness: context["witness"].string)
        }
        let line = row["row"].string ?? "", column = row["column"].string ?? "", under = row["under"].string ?? ""
        var place: [String] = []
        if let position = row["position"].string, kind == .pageSpot, !position.isEmpty { place.append(position) }
        if !line.isEmpty || !column.isEmpty { place.append(Self.cell(row: line, column: column)) }
        else if !under.isEmpty { place.append("under “\(under)”") }
        if let slide = row["slide"].int, slide >= 0, slide < Int.max { place.append("on slide \(slide + 1)") }
        else if let view, !view.label.isEmpty, view.key != "page" { place.append("in the view “\(view.label)”") }
        self.init(kind: kind, quote: row["quote"].string ?? "", place: place.joined(separator: " "), path: path,
                  anchor: anchor, location: location, view: view, preview: row["preview"].string)
    }

    /// The same part of the artifact as it is now. Its place alone isn't enough, because something else can move there.
    func sits(on now: Self) -> Bool {
        path == now.path && anchor == now.anchor && kind == now.kind && view == now.view && preview == now.preview
            && Self.alike(quote, now.quote)
    }

    /// Selected words whose ends were moved are still about the same thing.
    func adjusts(_ other: Self) -> Bool {
        guard kind == .words, other.kind == .words, path == other.path, view == other.view, preview == other.preview else { return false }
        let (mine, its) = (anchor.split(separator: "|"), other.anchor.split(separator: "|"))
        guard mine.count == 3, its.count == 3, mine[0] == its[0],
              let from = Int(mine[1]), let to = Int(mine[2]), let start = Int(its[1]), let end = Int(its[2]) else { return false }
        return from < end && start < to
    }

    /// The same words, or most of them. A page looks for its parts by the same rule.
    static func alike(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        func words(_ text: String) -> Set<Substring> {
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber })
        }
        let (a, b) = (words(one), words(other))
        return !a.isEmpty && a.intersection(b).count * 2 >= max(a.count, b.count)
    }

    func moved(to anchor: String) -> Self {
        .init(kind: kind, quote: quote, place: place, path: path, anchor: anchor, location: location, view: view, preview: preview,
              pageSpotUsesPartName: pageSpotUsesPartName)
    }

    static func cell(row: String, column: String) -> String {
        [row.isEmpty ? nil : "in the row “\(row)”", column.isEmpty ? nil : "in the column “\(column)”"]
            .compactMap { $0 }.joined(separator: " ")
    }

    private static func shortened(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 161 ? line.prefix(160) + "…" : line
    }
}

struct OCArtifactNote: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var part: OCArtifactPart
    var text: String

    func mappingPart(_ transform: (OCArtifactPart) throws -> OCArtifactPart) rethrows -> Self {
        try .init(id: id, part: transform(part), text: text)
    }
}

/// The comments of one message. The agent reads them as plain words. The metadata only lets the app draw them.
struct OCSentComments: Codable, Equatable, Sendable {
    static let key = "unbound.comments"
    let title: String
    let notes: [OCArtifactNote]
    let publication: String?

    init(title: String, notes: [OCArtifactNote], publication: String? = nil) {
        (self.title, self.notes, self.publication) = (title, notes, publication)
    }

    var prompt: String {
        let lines = notes.enumerated().map { index, note in
            let name = (note.part.path as NSString).lastPathComponent
            // Most artifacts are one index.html. In a folder it is another page than that one.
            let file = note.part.path == "index.html" ? "" : " in \(name == "index.html" ? note.part.path : name)"
            return "\(index + 1). \(note.part.sentence)\(file): "
                + note.text.replacingOccurrences(of: "\n", with: "\n   ")
        }
        let identity = publication.map { " (\($0))" } ?? ""
        return "My comments on the artifact “\(title)”\(identity):\n\n" + lines.joined(separator: "\n")
    }

    var metadata: OCValue {
        (try? JSONDecoder().decode(OCValue.self, from: JSONEncoder().encode(self))) ?? .null
    }

    /// Nothing when the message says something else than its metadata, and then the words show as they are.
    static func read(_ row: OCValue, text: String) -> Self? {
        let value = OCMessage.metadata(row)[key]
        guard value != .null, let data = try? JSONEncoder().encode(value),
              let sent = try? JSONDecoder().decode(Self.self, from: data), sent.prompt == text else { return nil }
        return sent
    }
}
