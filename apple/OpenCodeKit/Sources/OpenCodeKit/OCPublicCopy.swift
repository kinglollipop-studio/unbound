import CryptoKit
import Foundation

/// The files behind a public link. They hold what the artifact shows and nothing of the chat or its comments.
struct OCPublicCopy: Equatable, Sendable {
    static let guardedDirectory = "__unbound_release/"

    /// Ties the copy to its artifact, so every device finds it again. Visitors can read it, so it says nothing private.
    struct Mark: Codable, Equatable, Sendable {
        /// OpenCode lists the first files of an artifact in full, in the order of their names. This one has to be among them.
        static let file = "0-unbound-copy.json"
        let of: String
        let look: String
        let version: Int?
        let intent: String?

        init(of: String, look: String, version: Int?, intent: String? = nil) {
            (self.of, self.look, self.version, self.intent) = (of, look, version, intent)
        }

        init?(_ files: [String: String]) {
            guard let text = files[Self.file],
                  let mark = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
            self = mark
        }

        func indicatesGuardedLink(entry: String?) -> Bool {
            intent != nil || entry?.utf8.starts(with: OCPublicCopy.guardedDirectory.utf8) == true
        }

        func logicalEntry(_ entry: String?) -> String? {
            guard let entry else { return nil }
            if !indicatesGuardedLink(entry: entry) { return entry }
            guard let intent, UUID(uuidString: intent)?.uuidString.lowercased() == intent else { return nil }
            let prefix = OCPublicCopy.guardedDirectory + intent + "/"
            guard entry.utf8.starts(with: prefix.utf8) else { return nil }
            let path = String(decoding: entry.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
            return OCArtifactPath.components(path) == nil ? nil : path
        }
    }

    let entry: String
    let files: [String: String]

    /// Tells two versions apart.
    var look: String {
        var hash = SHA256()
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            hash.update(data: Data("\(path.utf8.count):\(path)\(text.utf8.count):\(text)".utf8))
        }
        return hash.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    func marked(of id: String, version: Int?) -> [String: String] {
        var files = files
        files[Mark.file] = OCPageMarks.json(Mark(of: id, look: look, version: version))
        return files
    }

    /// The guard matches bytes from native storage, not a rendered-page fingerprint.
    static func bundleDigest(entry: String, files: [String: Data]) -> String {
        func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        func digest(_ bytes: Data) -> String { hex(SHA256.hash(data: bytes)) }
        let names = files.map { path, bytes in "\(hex(path.utf8)):\(digest(bytes))\n" }.sorted().joined()
        return digest(Data((digest(Data(entry.utf8)) + "\n" + names).utf8))
    }

    func guarded(of id: String, intent: String) -> (entry: String, files: [String: String]) {
        let prefix = Self.guardedDirectory + intent + "/"
        var guarded = Dictionary(uniqueKeysWithValues: files.map { (prefix + $0.key, $0.value) })
        guarded[Mark.file] = OCPageMarks.json(Mark(of: id, look: look, version: nil, intent: intent))
        return (prefix + entry, guarded)
    }

    /// Pictures and other files that aren't text go inside the page, because OpenCode only takes text.
    init(title: String, entry: String, files: [String: String], others: [String: Data] = [:],
         tone: OCArtifactTone? = nil) throws {
        if OCArtifactSandbox.isPage(entry), files[entry] != nil {
            let paths = PublicAssetPaths(Array(files.keys) + Array(others.keys))
            let reachable = try paths.reachable(from: entry, files: files, others: others)
            var files = files.filter { reachable.contains($0.key) }
            var left = Set(others.keys).intersection(reachable)
            let folder = (entry as NSString).deletingLastPathComponent
            for (path, data) in others where reachable.contains(path) {
                let inside = folder.isEmpty ? path : path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count + 1)) : path
                let link = "data:\(OCArtifactSandbox.contentType(path));base64," + data.base64EncodedString()
                for (name, text) in files where ["html", "htm", "css", "js", "svg"].contains((name as NSString).pathExtension.lowercased()) {
                    let exact = paths.replacing(path, with: link, in: text, from: name, entry: entry)
                    let next = paths.hasDuplicateName(path) ? exact : Self.replacing(inside, with: link, in: exact)
                    if next != text {
                        files[name] = next
                        left.remove(path)
                    }
                }
            }
            guard left.isEmpty else { throw OCError("This page has files that can’t go on a public link yet: \(left.sorted().joined(separator: ", ")).") }
            // A page can lead to the others, so each of them carries the app's rules.
            for (name, text) in files where ["html", "htm"].contains((name as NSString).pathExtension.lowercased()) {
                files[name] = OCArtifactSandbox.published(text)
            }
            self.entry = entry
            self.files = files
            return
        }
        let body: String
        var look: OCArtifactTone?
        if OCMarkdownPage.covers(entry), let text = files[entry] { (body, look) = (OCReadingHTML.note(text, title: title), tone) }
        else if OCTable.covers(entry), let table = files[entry].flatMap({ OCTable($0) }) { body = OCReadingHTML.table(table, title: title) }
        else if OCArtifactKind(filename: entry) == .image, let data = others[entry] {
            body = "<h1>\(OCReadingHTML.escaped(title))</h1><img alt=\"\(OCReadingHTML.escaped(title))\" "
                + "src=\"data:\(OCArtifactSandbox.contentType(entry));base64,\(data.base64EncodedString())\">"
        } else if let text = files[entry] {
            body = "<h1>\(OCReadingHTML.escaped(title))</h1><pre>\(OCReadingHTML.escaped(text))</pre>"
        } else { throw OCError("This kind of file can’t have a public link yet. You can send a copy instead.") }
        self.entry = "index.html"
        self.files = ["index.html": OCArtifactSandbox.published(OCReadingHTML.page(body, title: title, tone: look))]
    }

    /// Cloudflare caps each output file. Inlining audio counts toward the file that holds it.
    func checkAudioSize(for provider: String?) throws {
        guard provider == "cloudflare" else { return }
        let limit = 25 * 1_024 * 1_024
        if files.values.contains(where: { $0.utf8.count > limit && $0.contains("data:audio/") }) {
            throw OCError("Audio makes this public copy too large. Shorten or compress the clips, or send the audio as a file.")
        }
    }

    /// Only a whole path in quotes or in `url()` is a link to the file.
    private static func replacing(_ path: String, with link: String, in text: String) -> String {
        let name = NSRegularExpression.escapedPattern(for: path)
        guard let mention = try? NSRegularExpression(pattern: #"(["'(])(?:\./|(?:\.\./)+|/)?"# + name + #"(?=["')])"#) else { return text }
        return mention.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: link))
    }
}

/// Keeps the provider's loose mentions for unique names, including scripted assets.
/// Only a collision calls for stronger evidence of which path the author meant.
private struct PublicAssetPaths {
    private let names: [String: [String]]
    private let stems: [String: [String]]

    init(_ paths: [String]) {
        let publicPaths = paths.filter { $0 != OCPublicCopy.Mark.file }
        names = Dictionary(grouping: publicPaths, by: Self.name)
        stems = Dictionary(grouping: publicPaths, by: Self.stem)
    }

    private static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
    private static func stem(_ path: String) -> String {
        let name = name(path)
        guard let dot = name.lastIndex(of: ".") else { return name }
        return String(name[..<dot])
    }

    func hasDuplicateName(_ path: String) -> Bool { (names[Self.name(path)]?.count ?? 0) > 1 }

    private static let urlCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    private static let mentionToken = try! NSRegularExpression(pattern: #"(?i:style)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')|\"([^\"\r\n]*)\"|'([^'\r\n]*)'|`([^`\r\n]*)`|([^\s\"'`<>()\[\]{}]+)"#)
    private static let openingTag = try! NSRegularExpression(pattern: #"<!--[\s\S]*?(?:-->|$)|<([A-Za-z][A-Za-z0-9:_-]*)(?=[\t\n\f\r />])(?:[^\"'<>]|\"[^\"]*\"|'[^']*')*>"#)
    private static let attribute = try! NSRegularExpression(pattern: #"[\t\n\f\r ]+([^\t\n\f\r \"'<>/=]+)(?:[\t\n\f\r ]*=[\t\n\f\r ]*(?:\"[^\"]*\"|'[^']*'|[^\t\n\f\r >]+))?"#)
    private static let rawTextEnd = Dictionary(uniqueKeysWithValues:
        ["script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes", "noscript"].map { tag in
            (tag, try! NSRegularExpression(pattern: "</" + tag + #"(?=[\t\n\f\r />])[^>]*>"#, options: .caseInsensitive))
        })
    // Scan comments and strings as whole units so the only captured paths are CSS url() arguments.
    private static let styleURL = try! NSRegularExpression(pattern: #"(?i:/\*[\s\S]*?(?:\*/|$)|(?<![-\w])url\(\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'()]+))\s*\)|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*')"#)
    private static let embeddable = try! NSRegularExpression(pattern: #"\"([^\"\r\n]+)\"|'([^'\r\n]+)'|\(([^\s()\"']+)\)"#)

    private static func mentions(_ token: String, in text: String) -> Bool {
        text.range(of: token, options: .literal) != nil
    }

    func reachable(from entry: String, files: [String: String], others: [String: Data]) throws -> Set<String> {
        var selected: Set<String> = [entry]
        var remaining = [entry]
        var unresolved: [(source: String, choices: [String])] = []
        while let from = remaining.popLast() {
            let text = files[from] ?? others[from].map { String(decoding: $0, as: UTF8.self) } ?? ""
            func use(_ path: String) {
                if selected.insert(path).inserted { remaining.append(path) }
            }
            for (name, paths) in names where paths.count == 1 {
                if Self.mentions(name, in: text) || Self.mentions(name.addingPercentEncoding(withAllowedCharacters: Self.urlCharacters) ?? name, in: text) {
                    use(paths[0])
                }
            }
            for (stem, paths) in stems where paths.count == 1 {
                if ["\"", "'", "`"].contains(where: { Self.mentions($0 + stem + $0, in: text) }) { use(paths[0]) }
            }
            for (raw, quoted) in Self.tokens(in: text, from: from) {
                guard let reference = Self.reference(raw, quoted: quoted), let last = reference.parts.last else { continue }
                let exact = names[last] ?? []
                // An exact name still resolves after a namesake has been pruned.
                if exact.count == 1, let path = Self.matches(reference, from: from, entry: entry, candidates: exact).first {
                    use(path)
                    continue
                }
                let byStem = exact.count < 2
                let candidates = byStem ? (quoted ? stems[last] ?? [] : []) : exact
                if !candidates.isEmpty {
                    let matches = Self.matches(reference, from: from, entry: entry, candidates: candidates, stem: byStem)
                    if matches.count == 1 { use(matches[0]) }
                    else if candidates.count > 1 { unresolved.append((from, matches.isEmpty ? candidates : matches)) }
                }
            }
        }
        // A loose mention adds nothing if every possible file was already selected independently.
        if let pending = unresolved.first(where: { !selected.isSuperset(of: $0.choices) }) {
            let choices = pending.choices.sorted().map { "“\($0)”" }.joined(separator: " and ")
            throw OCError("Spell out the full bundle-root path in “\(pending.source)” to choose between \(choices).")
        }
        return selected
    }

    private static func tokens(in text: String, from: String) -> [(String, Bool)] {
        let matches = mentionToken.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let styles = inlineStyleOffsets(in: text, from: from)
        return matches.flatMap { match -> [(String, Bool)] in
            guard let index = (1...6).first(where: { match.range(at: $0).location != NSNotFound }) else { return [] }
            if styles.contains(match.range.location) {
                return inlineURLs(in: text, attribute: match.range(at: index)).compactMap { url in
                    guard let range = Range(url.range, in: text) else { return nil }
                    return (String(text[range]), url.quoted)
                }
            }
            guard let range = Range(match.range(at: index), in: text) else { return [] }
            return [(String(text[range]), index != 6)]
        }
    }

    /// CSS URL scanning belongs to an actual markup attribute, not script strings or comments.
    private static func inlineStyleOffsets(in text: String, from: String) -> Set<Int> {
        let suffix = (from as NSString).pathExtension.lowercased()
        let xml = ["xhtm", "xhtml", "svg"].contains(suffix)
        guard xml || ["htm", "html"].contains(suffix) else { return [] }
        let bytes = text as NSString
        let length = bytes.length
        var offsets: Set<Int> = []
        var next = 0
        while let opening = openingTag.firstMatch(in: text, range: NSRange(location: next, length: length - next)) {
            next = NSMaxRange(opening.range)
            let name = opening.range(at: 1)
            guard name.location != NSNotFound else { continue } // HTML comment.
            let tag = bytes.substring(with: name).lowercased()
            let start = NSMaxRange(name)
            let range = NSRange(location: start, length: next - start - 1)
            for field in attribute.matches(in: text, range: range) {
                let key = field.range(at: 1)
                if bytes.substring(with: key).lowercased() == "style" {
                    offsets.insert(key.location)
                    break // Only the first attribute with the same name applies.
                }
            }
            if tag == "plaintext" { break }
            if let closing = rawTextEnd[tag], !(xml && bytes.substring(with: opening.range).hasSuffix("/>")) {
                guard let end = closing.firstMatch(in: text, range: NSRange(location: next, length: length - next)) else { break }
                next = NSMaxRange(end.range)
            }
        }
        return offsets
    }

    private static func urlArgument(_ match: NSTextCheckingResult) -> (range: NSRange, quoted: Bool)? {
        guard let index = (1...3).first(where: { match.range(at: $0).location != NSNotFound }) else { return nil }
        return (match.range(at: index), index != 3)
    }

    private static func inlineURLs(in text: String, attribute: NSRange) -> [(range: NSRange, quoted: Bool)] {
        guard let range = Range(attribute, in: text) else { return [] }
        let css = String(text[range])
        return styleURL.matches(in: css, range: NSRange(css.startIndex..., in: css)).compactMap { match in
            guard let url = urlArgument(match) else { return nil }
            return (NSRange(location: attribute.location + url.range.location, length: url.range.length), url.quoted)
        }
    }

    private struct Reference {
        let parts: [String]
        let rooted: Bool
        let valid: Bool
    }

    private static func reference(_ token: String, quoted: Bool = true) -> Reference? {
        let raw = quoted ? token : token.replacingOccurrences(of: #"^[\w:-]+=|[,;]+$"#, with: "", options: .regularExpression)
        guard let url = raw.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: { $0 == "?" || $0 == "#" }).first,
              !url.isEmpty, url.range(of: #"^(?:[a-z][a-z\d+.-]*:|//)"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let rooted = url.hasPrefix("/")
        let encoded = url.dropFirst(rooted ? 1 : 0).split(separator: "/", omittingEmptySubsequences: false)
        let decoded = encoded.compactMap { String($0).removingPercentEncoding }
        guard decoded.count == encoded.count, let name = decoded.last, !name.isEmpty else { return nil }
        let valid = zip(encoded, decoded).allSatisfy { original, part in
            !part.isEmpty && !part.contains("/") && !part.contains("\\")
                && !part.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
                && (!(part == "." || part == "..") || part == original)
        }
        return Reference(parts: decoded, rooted: rooted, valid: valid)
    }

    private static func matches(_ reference: Reference, from: String, entry: String,
                                candidates: [String], stem: Bool = false) -> [String] {
        guard reference.valid else { return [] }
        var bases = reference.rooted ? [[]] : [from, entry].map { Array($0.split(separator: "/").dropLast().map(String.init)) }
        if !reference.rooted, reference.parts.count > 1, ![".", ".."].contains(reference.parts[0]) { bases.append([]) }
        let spelled = bases.compactMap { base -> String? in
            var path = base
            for part in reference.parts {
                if part == ".." {
                    guard !path.isEmpty else { return nil }
                    path.removeLast()
                } else if part != "." { path.append(part) }
            }
            return path.joined(separator: "/")
        }
        return candidates.filter { path in
            let spelling = stem ? String(path.dropLast(Self.name(path).count)) + Self.stem(path) : path
            return spelled.contains { $0.utf8.elementsEqual(spelling.utf8) }
        }
    }

    func replacing(_ path: String, with link: String, in text: String, from: String, entry: String) -> String {
        let full = NSRange(text.startIndex..., in: text)
        let direct = Self.embeddable.matches(in: text, range: full).compactMap { Self.urlArgument($0)?.range }
        let mentions = Self.mentionToken.matches(in: text, range: full)
        let styles = Self.inlineStyleOffsets(in: text, from: from)
        let nested = mentions.flatMap { match -> [NSRange] in
            guard styles.contains(match.range.location),
                  let attribute = (1...2).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { return [] }
            return Self.inlineURLs(in: text, attribute: attribute).map { $0.range }
        }
        var result = text
        for match in Set(direct + nested).sorted(by: { $0.location > $1.location }) {
            guard let range = Range(match, in: text), let destination = Range(match, in: result),
                  let reference = Self.reference(String(text[range])), let last = reference.parts.last,
                  let files = names[last], Self.matches(reference, from: from, entry: entry, candidates: files) == [path]
            else { continue }
            result.replaceSubrange(destination, with: link)
        }
        return result
    }
}

/// Documents and tables as a page for a browser. In the app they are drawn without one.
enum OCReadingHTML {
    static func escaped(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")]
            .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    /// The colors of a finished document, as the app shows it.
    private static func look(_ tone: OCArtifactTone) -> String {
        func side(_ night: Bool) -> String {
            let colors = tone.colors(night: night)
            return String(format: "--paper:#%06x;--accent:#%06x;", colors.paper, colors.accent)
                + (night ? "--ink:#f4f3f1;--muted:#c0beb9;--line:#3a3936;" : "--ink:#1f1e1c;--muted:#5a5852;--line:#dfddd5;")
        }
        return """
        :root{\(side(false))}@media (prefers-color-scheme:dark){:root{\(side(true))}}
        body{font:17px/1.55 -apple-system,system-ui,sans-serif}h1,h2,h3,h4,blockquote{font-family:ui-serif,Georgia,serif}
        html{overflow-x:clip}h1+p{font-size:1.12em}.item>:first-child{color:var(--accent)}th{color:var(--muted)}
        blockquote{border:0;padding:0;color:var(--ink);font-style:normal;font-weight:500;font-size:1.3em;line-height:1.35}
        """
    }

    static func page(_ body: String, title: String, tone: OCArtifactTone? = nil) -> String {
        """
        <title>\(escaped(title))</title>
        <style>
        :root{color-scheme:light dark;--paper:#fbf8f2;--ink:#2b2723;--muted:#6d655c;--line:#ddd4c6;--soft:#f1ebdf;--accent:#a34a26}
        @media (prefers-color-scheme:dark){:root{--paper:#1d1a17;--ink:#efe8dd;--muted:#b0a698;--line:#3d3730;--soft:#282420;--accent:#e58a68}}
        html{background:var(--paper)}
        body{max-width:44rem;margin:0 auto;padding:clamp(28px,7vw,72px) 22px;color:var(--ink);font:18px/1.62 ui-serif,Georgia,serif}
        h1,h2,h3,h4{line-height:1.2;font-weight:600;margin:1.7em 0 .5em;text-wrap:balance}h1{font-size:2.3rem;margin-top:0}h2{font-size:1.5rem}h3{font-size:1.2rem}
        p{margin:0 0 1em}a{color:var(--accent)}.item{display:flex;gap:.6em;margin:.35em 0}.item>:first-child{color:var(--muted)}
        blockquote{margin:1.2em 0;padding-left:1em;border-left:3px solid var(--line);color:var(--muted);font-style:italic}
        hr{border:0;border-top:1px solid var(--line);margin:2em 0}code,pre{font:.85em/1.55 ui-monospace,Menlo,monospace}
        pre{background:var(--soft);padding:14px 16px;border-radius:12px;overflow-x:auto}img{max-width:100%;height:auto;border-radius:12px}
        .wide{overflow-x:auto;margin:1.2em 0}table{border-collapse:collapse;min-width:100%;font:15px/1.45 -apple-system,system-ui,sans-serif;font-variant-numeric:tabular-nums}
        th,td{text-align:left;padding:9px 14px 9px 0;border-bottom:1px solid var(--line);vertical-align:top}th,tfoot td{font-weight:600}.end{text-align:right}.mid{text-align:center}
        \(tone.map(look) ?? "")
        @media print{html{background:none}}
        </style>
        \(body)
        """
    }

    static func note(_ text: String, title: String) -> String {
        let blocks = OCTranscriptBlock.parse(text)
        let titled = blocks.contains { if case .heading(1, _) = $0 { true } else { false } }
        return (titled ? "" : "<h1>\(escaped(title))</h1>") + blocks.map(html).joined(separator: "\n")
    }

    static func table(_ table: OCTable, title: String) -> String {
        let numbers = table.header.indices.map { table.isNumeric($0) ? "end" : "" }
        return "<h1>\(escaped(title))</h1>" + rows(table.header, table.rows, total: table.total, sides: numbers) { escaped($0) }
    }

    private static func html(_ block: OCTranscriptBlock) -> String {
        switch block {
        case .heading(let level, let text): "<h\(min(level, 4))>\(words(text))</h\(min(level, 4))>"
        case .item(let marker, let depth, let text): item(marker, depth, text)
        case .quote(let text): "<blockquote>\(words(text))</blockquote>"
        case .code(_, let text): "<pre>\(escaped(text))</pre>"
        case .rule: "<hr>"
        case .table(let table):
            rows(table.header, table.rows, total: nil,
                 sides: table.sides.map { $0 == .trailing ? "end" : $0 == .center ? "mid" : "" }, words)
        case .drawing(let drawing):
            // As a picture, so nothing in it can run.
            drawing.runs ? "" : "<img alt=\"\(escaped(drawing.title ?? ""))\" src=\"data:image/svg+xml;base64,\(Data(drawing.source.utf8).base64EncodedString())\">"
        case .pictures(let pictures): "<p>" + pictures.map { escaped($0.name) }.joined(separator: "<br>") + "</p>"
        case .prose(let text):
            OCReadingLine.parse(text).map { line in
                line.marker.map { item($0, line.depth, line.text) } ?? "<p>\(words(line.text))</p>"
            }.joined(separator: "\n")
        }
    }

    private static func item(_ marker: String, _ depth: Int, _ text: String) -> String {
        "<div class=\"item\" style=\"margin-left:\(Double(depth) * 1.2)em\"><span>\(escaped(marker))</span><span>\(words(text))</span></div>"
    }

    private static func rows(_ header: [String], _ rows: [[String]], total: [String]?, sides: [String],
                             _ cell: (String) -> String) -> String {
        func line(_ row: [String], _ tag: String) -> String {
            "<tr>" + row.enumerated().map { index, text in
                let side = index < sides.count ? sides[index] : ""
                return "<\(tag)\(side.isEmpty ? "" : " class=\"\(side)\"")>\(cell(text))</\(tag)>"
            }.joined() + "</tr>"
        }
        return "<div class=\"wide\"><table><thead>\(line(header, "th"))</thead><tbody>\(rows.map { line($0, "td") }.joined())</tbody>"
            + (total.map { "<tfoot>\(line($0, "td"))</tfoot>" } ?? "") + "</table></div>"
    }

    /// Bold, italic, code and links of one line.
    private static func words(_ text: String) -> String {
        let styled = OCTranscriptBlock.styled(text)
        return styled.runs.map { run in
            var part = escaped(String(styled[run.range].characters)).replacingOccurrences(of: "\n", with: "<br>")
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) { part = "<code>\(part)</code>" }
            if intent.contains(.emphasized) { part = "<em>\(part)</em>" }
            if intent.contains(.stronglyEmphasized) { part = "<strong>\(part)</strong>" }
            if intent.contains(.strikethrough) { part = "<s>\(part)</s>" }
            if let link = run.link, ["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                part = "<a href=\"\(escaped(link.absoluteString))\" rel=\"noopener noreferrer\">\(part)</a>"
            }
            return part
        }.joined()
    }
}
