import Foundation

/// A drawing, or a small piece that works, written straight into a reply. An `svg` block is a drawing. An `html visual`
/// block runs. Ordinary `html` code stays code, and other OpenCode apps show both as code.
struct OCDrawing: Hashable, Sendable {
    let source: String
    let runs: Bool

    init(source: String, runs: Bool) { (self.source, self.runs) = (source, runs) }

    /// Nil when the block is only code.
    init?(info: Substring, source: String) {
        let words = info.lowercased().split(whereSeparator: \.isWhitespace)
        switch words.first {
        case "svg" where source.range(of: "<svg", options: .caseInsensitive) != nil:
            self.init(source: source, runs: false)
        case "html" where words.dropFirst().first == "visual":
            self.init(source: source, runs: true)
        default: return nil
        }
    }

    var language: String { runs ? "html" : "svg" }

    /// The name the model gave it, in `<title>`.
    var title: String? { words(in: "title") }
    var detail: String? { words(in: "desc") }

    private func words(in tag: String) -> String? {
        guard let open = source.range(of: "<\(tag)(\\s[^>]*)?>", options: [.regularExpression, .caseInsensitive]),
              let close = source.range(of: "</\(tag)", options: .caseInsensitive, range: open.upperBound..<source.endIndex)
        else { return nil }
        var text = source[open.upperBound..<close.lowerBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for (mark, letter) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: mark, with: letter)
        }
        return text.isEmpty ? nil : String(text.prefix(120))
    }

    /// Width divided by height, known before anything is drawn, so the conversation doesn't move.
    var shape: CGFloat { min(max(proportions, 0.4), 8) }

    private var proportions: CGFloat {
        let box = (value("viewBox") ?? "").split { $0 == "," || $0.isWhitespace }.compactMap { Double($0) }
        guard let sides = box.count == 4 ? (box[2], box[3]) : size,
              sides.0.isFinite, sides.1.isFinite, sides.0 > 0, sides.1 > 0 else { return 1.6 }
        return CGFloat(sides.0 / sides.1)
    }

    /// A bounded canvas for the whole drawing, including proportions the preview clips.
    var exportSize: CGSize {
        let ratio = proportions
        let longest: CGFloat = 2_048
        return ratio < 1 ? CGSize(width: max(1, (longest * ratio).rounded(.up)), height: longest)
                         : CGSize(width: longest, height: max(1, (longest / ratio).rounded(.up)))
    }

    /// What the page shows. A drawing with a size but no `viewBox` would be cut off instead of made smaller.
    var markup: String {
        guard !runs, value("viewBox") == nil, let size, let tag else { return source }
        var text = source
        text.insert(contentsOf: " viewBox=\"0 0 \(size.0) \(size.1)\"", at: text.index(tag.lowerBound, offsetBy: 4))
        return text
    }

    private var tag: Range<String.Index>? {
        source.range(of: "<svg[^>]*>", options: [.regularExpression, .caseInsensitive])
    }

    private var size: (Double, Double)? {
        func side(_ name: String) -> Double? {
            guard let text = value(name)?.trimmingCharacters(in: .whitespaces).lowercased(),
                  let side = Double(text.hasSuffix("px") ? String(text.dropLast(2)) : text),
                  side.isFinite, side > 0 else { return nil }
            return side
        }
        guard let width = side("width"), let height = side("height") else { return nil }
        return (width, height)
    }

    private func value(_ name: String) -> String? {
        let pattern = "\\s\(name)\\s*=\\s*(\"[^\"]*\"|'[^']*')"
        guard let tag, let found = source.range(of: pattern, options: [.regularExpression, .caseInsensitive], range: tag),
              let mark = source[found].firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        return String(source[source.index(after: mark)..<source.index(before: found.upperBound)])
    }
}

/// A picture or video in the project that a reply shows with `![name](path)`.
struct OCReplyPicture: Hashable, Sendable {
    let name: String
    /// As the model wrote it: inside the project, or the whole path on the server.
    let path: String

    private static let kinds: Set = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tif", "tiff", "bmp"]
    private static let videos: Set = ["mp4", "m4v", "mov"]

    var isVideo: Bool { Self.videos.contains(Self.ending(path) ?? "") }

    private static func ending(_ path: String) -> String? {
        path.lastIndex(of: ".").map { path[path.index(after: $0)...].lowercased() }
    }

    /// The path inside the project, or nil when the picture is somewhere else.
    func path(in directory: String) -> String? {
        let root = directory.hasSuffix("/") ? directory : directory + "/"
        if path.hasPrefix("/") {
            return directory.isEmpty || !path.hasPrefix(root) ? nil : OCPath.relative(String(path.dropFirst(root.count)))
        }
        return OCPath.relative(path)
    }

    /// The pictures of a line that has nothing else on it. Pictures from the internet stay words, because loading one
    /// tells its server who is reading.
    static func line(_ line: Substring) -> [Self]? {
        guard line.contains("!["), !line.hasPrefix("    "), !line.hasPrefix("\t") else { return nil }
        var rest = line.drop(while: \.isWhitespace)
        var found: [Self] = []
        while !rest.isEmpty {
            guard let match = rest.prefixMatch(of: /!\[([^\[\]]*)\]\(\s*(<[^<>]+>|[^\s()<>]+(?:\([^\s()]*\)[^\s()]*)*)(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)/)
            else { return nil }
            var path = String(match.2)
            if path.hasPrefix("<") { path = String(path.dropFirst().dropLast()) }
            path = path.removingPercentEncoding ?? path
            if path.lowercased().hasPrefix("file:///") { path = String(path.dropFirst(7)) }
            while path.hasPrefix("./") { path = String(path.dropFirst(2)) }
            guard !path.contains(":"), !path.contains("\\"), !path.hasPrefix("//"),
                  let ending = ending(path), kinds.contains(ending) || videos.contains(ending)
            else { return nil }
            found.append(.init(name: match.1.trimmingCharacters(in: .whitespaces), path: path))
            rest = rest[match.range.upperBound...].drop(while: \.isWhitespace)
        }
        return found.isEmpty ? nil : found
    }
}

/// How large pictures are in the conversation.
enum OCPictureShape {
    /// Very tall and very wide pictures lose their ends here, and show whole when they open.
    static func clamped(_ shape: CGFloat) -> CGFloat { min(max(shape.isFinite && shape > 0 ? shape : 4 / 3, 0.5), 2.4) }

    /// The whole picture inside a square.
    static func size(_ shape: CGFloat, inside side: CGFloat) -> CGSize {
        let shape = clamped(shape)
        return shape < 1 ? CGSize(width: (side * shape).rounded(), height: side)
                         : CGSize(width: side, height: (side / shape).rounded())
    }

    /// The visible tiles never take more room than one reserved picture.
    static func tiles(count: Int, size: CGSize) -> [CGRect] {
        guard count > 0 else { return [] }
        if count == 1 { return [CGRect(origin: .zero, size: size)] }
        let gap = min(4, size.width / 4, size.height / 4)
        let width = (size.width - gap) / 2
        let height = (size.height - gap) / 2
        let right = width + gap, bottom = height + gap
        switch count {
        case 2:
            return [CGRect(x: 0, y: 0, width: width, height: size.height),
                    CGRect(x: right, y: 0, width: width, height: size.height)]
        case 3:
            return [CGRect(x: 0, y: 0, width: width, height: size.height),
                    CGRect(x: right, y: 0, width: width, height: height),
                    CGRect(x: right, y: bottom, width: width, height: height)]
        default:
            return [CGRect(x: 0, y: 0, width: width, height: height),
                    CGRect(x: right, y: 0, width: width, height: height),
                    CGRect(x: 0, y: bottom, width: width, height: height),
                    CGRect(x: right, y: bottom, width: width, height: height)]
        }
    }

    /// Two in a row at one height, and one alone as wide as there is room.
    static func rows(_ shapes: [CGFloat], width: CGFloat, gap: CGFloat = 10, tallest: CGFloat = 420) -> [CGRect] {
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for start in stride(from: 0, to: shapes.count, by: 2) {
            let row = shapes[start..<min(start + 2, shapes.count)].map(clamped)
            let height = min(tallest, (width - gap * CGFloat(row.count - 1)) / row.reduce(0, +)).rounded(.down)
            var x: CGFloat = 0
            for shape in row {
                frames.append(CGRect(x: x, y: y, width: height * shape, height: height))
                x += height * shape + gap
            }
            y += height + gap
        }
        return frames
    }
}
