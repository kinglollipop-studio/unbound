import CoreGraphics
import Foundation

/// The charts and flow diagrams a reply can hold, written the way models already write them: a `mermaid` code block.
/// Anything this cannot draw in full is nil, and the reply shows its code.
enum OCMermaid: Equatable {
    case chart(OCChartData)
    case flow(OCFlowchart)

    init?(_ source: String) {
        var lines = source.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
        var title: String?
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") {
            title = lines[1..<end].first { $0.hasPrefix("title:") }.map { Self.text($0.dropFirst(6)) }
            lines.removeSubrange(...end)
        }
        guard let first = lines.first else { return nil }
        let words = first.split(whereSeparator: \.isWhitespace)
        let body = Array(lines.dropFirst())
        switch words[0].lowercased() {
        case "xychart-beta", "xychart":
            guard let chart = OCChartData(axes: body, title: title, sideways: words.dropFirst().first == "horizontal")
            else { return nil }
            self = .chart(chart)
        case "pie":
            // The title may share the first line.
            var rest = first.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("showData") { rest = rest.dropFirst(8).trimmingCharacters(in: .whitespaces) }
            guard let chart = OCChartData(shares: (rest.isEmpty ? [] : [rest]) + body, title: title) else { return nil }
            self = .chart(chart)
        case "graph", "flowchart", "graph;", "flowchart;":
            guard let flow = OCFlowchart(header: first, lines: body, title: title) else { return nil }
            self = .flow(flow)
        default:
            return nil
        }
    }

    /// Words as they should read, without quotes and markup.
    static func text(_ raw: some StringProtocol) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        for mark in ["\"", "`"] where text.count > 1 && text.hasPrefix(mark) && text.hasSuffix(mark) {
            text = String(text.dropFirst().dropLast())
        }
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>|\\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"</?[a-zA-Z][^<>]*>"#, with: "", options: .regularExpression)
        for (code, letter) in ["#quot;": "\"", "&quot;": "\"", "#lt;": "<", "&lt;": "<", "#gt;": ">", "&gt;": ">",
                               "#35;": "#", "#amp;": "&", "&amp;": "&"] {
            text = text.replacingOccurrences(of: code, with: letter)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits at a mark that is not inside quotes.
    static func split(_ text: some StringProtocol, at mark: Character) -> [String] {
        var parts = [""]
        var quoted = false
        for letter in text {
            if letter == "\"" { quoted.toggle() }
            if letter == mark, !quoted { parts.append("") } else { parts[parts.count - 1].append(letter) }
        }
        return parts
    }
}

struct OCChartData: Equatable {
    struct Series: Equatable {
        var name: String
        let values: [Double]
        let line: Bool
    }

    private(set) var title: String?
    /// What the numbers count, when the chart says so.
    private(set) var unit: String?
    private(set) var labels: [String] = []
    private(set) var series: [Series] = []
    /// The values are parts of a whole.
    private(set) var isShare = false
    private(set) var sideways = false

    /// Three colors stay easy to tell apart. A chart with more keeps its code.
    static let seriesLimit = 3
    static let pointLimit = 60

    init?(axes lines: [String], title: String?, sideways: Bool) {
        self.title = title
        self.sideways = sideways
        var range: (low: Double, high: Double)?
        for line in lines {
            let word = line.prefix { !$0.isWhitespace && $0 != "[" }
            let rest = line.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
            switch word {
            case "title": self.title = OCMermaid.text(rest)
            case "x-axis":
                if let list = Self.list(rest) { labels = list.items.map { OCMermaid.text($0) } }
                else { range = Self.range(rest) }
            case "y-axis":
                let name = rest.replacing(/\s*-?[0-9.]+\s*-->\s*-?[0-9.]+\s*$/, with: "")
                unit = name.isEmpty ? nil : OCMermaid.text(name)
            case "bar", "line":
                guard let list = Self.list(rest) else { return nil }
                let values = list.items.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter(\.isFinite)
                guard values.count == list.items.count, !values.isEmpty else { return nil }
                series.append(.init(name: OCMermaid.text(list.name), values: values, line: word == "line"))
            case "accTitle", "accTitle:", "accDescr", "accDescr:": continue
            default: return nil
            }
        }
        guard let count = series.first?.values.count, series.allSatisfy({ $0.values.count == count }),
              series.count <= Self.seriesLimit, count <= Self.pointLimit else { return nil }
        if labels.isEmpty {
            let step = range.map { count > 1 ? ($0.high - $0.low) / Double(count - 1) : 0 }
            labels = (0..<count).map { place in
                range.map { Self.number($0.low + step! * Double(place)) } ?? String(place + 1)
            }
        }
        guard labels.count == count else { return nil }
        if series.count > 1 {
            for place in series.indices where series[place].name.isEmpty { series[place].name = "Series \(place + 1)" }
        }
    }

    init?(shares lines: [String], title: String?) {
        self.title = title
        isShare = true
        var values: [Double] = []
        for line in lines {
            if line.hasPrefix("title ") { self.title = OCMermaid.text(line.dropFirst(6)); continue }
            if line.hasPrefix("accTitle") || line.hasPrefix("accDescr") { continue }
            guard let part = line.wholeMatch(of: /"([^"]*)"\s*:\s*([0-9.]+)/), let value = Double(part.2), value > 0, value.isFinite
            else { return nil }
            labels.append(OCMermaid.text(part.1))
            values.append(value)
        }
        guard !values.isEmpty, values.count <= Self.pointLimit, values.reduce(0, +).isFinite else { return nil }
        series = [.init(name: "", values: values, line: false)]
    }

    private static func list(_ text: String) -> (name: String, items: [String])? {
        guard text.hasSuffix("]"), let start = text.firstIndex(of: "[") else { return nil }
        let items = text[text.index(after: start)...].dropLast()
        return (String(text[..<start]), OCMermaid.split(items, at: ","))
    }

    private static func range(_ text: String) -> (low: Double, high: Double)? {
        guard let match = text.firstMatch(of: /(-?[0-9.]+)\s*-->\s*(-?[0-9.]+)\s*$/),
              let low = Double(match.1), let high = Double(match.2) else { return nil }
        return (low, high)
    }

    static func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2))) }

    /// Rows read better than columns for shares and for long names.
    var isRows: Bool {
        guard series.count == 1, let only = series.first, !only.line, only.values.allSatisfy({ $0 >= 0 }) else { return false }
        return isShare || sideways || (labels.count <= 12 && labels.contains { $0.count > 10 })
    }

    var highest: Int { series[0].values.indices.max { series[0].values[$0] < series[0].values[$1] } ?? 0 }

    /// One column in words, such as "Sat: 124 orders".
    func sentence(_ place: Int) -> String {
        let values = series.map { row in
            [row.name, Self.number(row.values[place]), series.count == 1 ? unit?.lowercased() ?? "" : ""]
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        return labels[place] + ": " + values.joined(separator: ", ")
    }
}

struct OCFlowchart: Equatable {
    struct Node: Equatable, Identifiable {
        let id: String
        var text: String
        var decision = false
    }

    struct Edge: Equatable {
        let from: Int
        let to: Int
        var label = ""
        var dashed = false
        /// An arrowhead where the edge ends, and where it starts.
        var arrow = true
        var backArrow = false
    }

    let title: String?
    private(set) var nodes: [Node] = []
    private(set) var edges: [Edge] = []
    let sideways: Bool

    static let nodeLimit = 24
    static let edgeLimit = 40

    init?(header: String, lines: [String], title: String?) {
        self.title = title
        let parts = OCMermaid.split(header, at: ";")
        let direction = parts[0].split(whereSeparator: \.isWhitespace).dropFirst().first ?? "TB"
        // Up and right-to-left are rare, and turning them around would change what the picture says.
        guard ["TB", "TD", "LR"].contains(direction) else { return nil }
        sideways = direction == "LR"
        for line in parts.dropFirst() + lines.flatMap({ OCMermaid.split($0, at: ";") }) {
            var rest = line.trimmingCharacters(in: .whitespaces)[...]
            guard !rest.isEmpty else { continue }
            if ["classDef", "class", "style", "linkStyle", "click"].contains(rest.prefix { !$0.isWhitespace }) { continue }
            guard read(&rest) else { return nil }
        }
        guard nodes.count > 1, !edges.isEmpty, nodes.count <= Self.nodeLimit, edges.count <= Self.edgeLimit else { return nil }
    }

    /// Reads one line, such as `a[Order] --> b{In stock?} -->|No| c & d`.
    private mutating func read(_ rest: inout Substring) -> Bool {
        guard var from = group(&rest) else { return false }
        while !rest.isEmpty {
            guard let link = Self.link(&rest), let to = group(&rest) else { return false }
            for start in from {
                for end in to {
                    guard start != end else { return false }
                    edges.append(.init(from: start, to: end, label: link.label, dashed: link.dashed, arrow: link.arrow,
                                       backArrow: link.backArrow))
                }
            }
            from = to
        }
        return true
    }

    private mutating func group(_ rest: inout Substring) -> [Int]? {
        var found: [Int] = []
        repeat {
            if !found.isEmpty { rest.removeFirst() }
            Self.skipSpaces(&rest)
            guard let node = node(&rest) else { return nil }
            found.append(node)
            Self.skipSpaces(&rest)
        } while rest.first == "&"
        return found
    }

    private static let shapes = [("(((", ")))"), ("((", "))"), ("([", "])"), ("[[", "]]"), ("[(", ")]"), ("{{", "}}"),
                                 ("[/", "/]"), ("[/", "\\]"), ("[\\", "\\]"), ("[\\", "/]"), ("[", "]"), ("(", ")"),
                                 ("{", "}"), (">", "]")]

    private mutating func node(_ rest: inout Substring) -> Int? {
        guard let name = rest.prefixMatch(of: /[\p{L}\p{N}_]+(?:[-.](?![-.>=])[\p{L}\p{N}_]+)*/),
              name.output != "subgraph", name.output != "end" else { return nil }
        let id = String(name.output)
        rest = rest[name.range.upperBound...]
        var match: (text: String, decision: Bool, end: Substring.Index, next: Substring)?
        for (open, close) in Self.shapes where rest.hasPrefix(open) {
            let inside = rest.dropFirst(open.count)
            let end: Range<Substring.Index>
            if inside.first == "\"" {
                guard let quote = inside.dropFirst().firstIndex(of: "\"") else { continue }
                let start = inside.index(after: quote)
                guard inside[start...].hasPrefix(close) else { continue }
                end = start..<inside.index(start, offsetBy: close.count)
            } else {
                guard let found = inside.range(of: close) else { continue }
                end = found
            }
            // Prefer the earliest closing delimiter so a later node cannot swallow this one.
            if match == nil || end.lowerBound < match!.end {
                match = (OCMermaid.text(inside[..<end.lowerBound]), open == "{", end.lowerBound, inside[end.upperBound...])
            }
        }
        let text = match?.text
        let decision = match?.decision ?? false
        if let match { rest = match.next }
        if text == nil, let next = rest.first, "[({>".contains(next) { return nil }
        if let style = rest.prefixMatch(of: /:::[\p{L}\p{N}_-]+/) { rest = rest[style.range.upperBound...] }
        guard rest.first != "@" else { return nil }
        if let place = nodes.firstIndex(where: { $0.id == id }) {
            if let text { nodes[place].text = text; nodes[place].decision = decision }
            return place
        }
        nodes.append(.init(id: id, text: text ?? id, decision: decision))
        return nodes.count - 1
    }

    private static func link(_ rest: inout Substring) -> (label: String, dashed: Bool, arrow: Bool, backArrow: Bool)? {
        let line: Substring
        var label = ""
        if let plain = rest.prefixMatch(of: /<?(?:-{2,}>|-{2,}[xo](?=\s)|-{3,}|={2,}>|={3,}|-\.+->|-\.+-)/) {
            line = plain.output
            rest = rest[plain.range.upperBound...]
            skipSpaces(&rest)
            if rest.first == "|" {
                guard let end = rest.dropFirst().firstIndex(of: "|") else { return nil }
                label = OCMermaid.text(rest[rest.index(after: rest.startIndex)..<end])
                rest = rest[rest.index(after: end)...]
            }
        } else if let named = rest.prefixMatch(of: /<?(?:--|==|-\.)\s*(.+?)\s*(-{2,}>|-{3,}|={2,}>|={3,}|\.+->|\.+-)/) {
            line = named.output.0
            label = OCMermaid.text(named.output.1)
            rest = rest[named.range.upperBound...]
        } else {
            return nil
        }
        return (label, line.contains(/^<?-\./), !(line.hasSuffix("-") || line.hasSuffix("=")), line.hasPrefix("<"))
    }

    private static func skipSpaces(_ rest: inout Substring) { rest = rest.drop(while: \.isWhitespace) }

    /// The diagram in words, for VoiceOver.
    var spoken: String {
        edges.map { edge in
            [nodes[edge.from].text, edge.label.isEmpty ? "leads to" : "leads, if \(edge.label), to", nodes[edge.to].text]
                .joined(separator: " ")
        }.joined(separator: ". ")
    }
}

/// Where each step and line of a flow diagram goes: in rows, each step below the ones that lead to it.
struct OCFlowLayout: Equatable {
    struct Line: Equatable {
        /// Corner points, from the step it leaves to the step it reaches.
        let points: [CGPoint]
        /// The middle of its label, which sits on the line.
        let label: CGPoint
    }

    private(set) var frames: [CGRect] = []
    private(set) var lines: [Line] = []
    private(set) var size = CGSize.zero

    private struct Spot {
        var row: Int
        var size: CGSize
        /// The width it takes up in its row, with room for the labels of the lines that reach it.
        var room: CGFloat
        var center: CGFloat = 0
    }

    /// Works in rows from top to bottom. A sideways diagram is laid out with its axes swapped, then swapped back.
    init(_ flow: OCFlowchart, nodes sizes: [CGSize], labels: [CGSize], sideways: Bool) {
        func turn(_ size: CGSize) -> CGSize { sideways ? CGSize(width: size.height, height: size.width) : size }
        let spacing: CGFloat = 18
        let returns = Self.returning(flow)
        let forward = flow.edges.indices.map { index -> (from: Int, to: Int) in
            let edge = flow.edges[index]
            return returns.contains(index) ? (edge.to, edge.from) : (edge.from, edge.to)
        }
        // A step's row is the longest way to it.
        var rows = [Int](repeating: 0, count: flow.nodes.count)
        for _ in flow.nodes { for edge in forward { rows[edge.to] = max(rows[edge.to], rows[edge.from] + 1) } }
        var spots = flow.nodes.indices.map { node in
            let named = forward.indices.filter { forward[$0].to == node && !flow.edges[$0].label.isEmpty }
                .map { turn(labels[$0]).width + 12 }.max() ?? 0
            return Spot(row: rows[node], size: turn(sizes[node]), room: max(turn(sizes[node]).width, named))
        }
        // A line that passes a row gets a place in it, so it never runs through a step.
        let paths = forward.enumerated().map { index, edge -> [Int] in
            var path = [edge.from]
            for row in (rows[edge.from] + 1)..<max(rows[edge.from] + 1, rows[edge.to]) {
                let labeled = path.count == 1 && returns.contains(index) && !flow.edges[index].label.isEmpty
                spots.append(Spot(row: row, size: CGSize(width: 10, height: 0),
                                  room: labeled ? turn(labels[index]).width + 12 : 10))
                path.append(spots.count - 1)
            }
            return path + [edge.to]
        }
        var above = [[Int]](repeating: [], count: spots.count)
        var below = above
        for path in paths {
            for (upper, lower) in zip(path, path.dropFirst()) { above[lower].append(upper); below[upper].append(lower) }
        }
        var grid = [[Int]](repeating: [], count: (rows.max() ?? 0) + 1)
        for index in spots.indices { grid[spots[index].row].append(index) }
        var order = [Double](repeating: 0, count: spots.count)
        func number(_ row: Int) { for (place, index) in grid[row].enumerated() { order[index] = Double(place) } }
        for row in grid.indices { number(row) }
        func arrange(_ row: Int, by neighbors: [[Int]]) {
            func weight(_ index: Int) -> Double {
                neighbors[index].isEmpty ? order[index]
                    : neighbors[index].reduce(0) { $0 + order[$1] } / Double(neighbors[index].count)
            }
            grid[row] = grid[row].enumerated().sorted {
                let (one, other) = (weight($0.element), weight($1.element))
                return one == other ? $0.offset < $1.offset : one < other
            }.map(\.element)
            number(row)
        }
        for _ in 0..<4 {
            for row in grid.indices.dropFirst() { arrange(row, by: above) }
            for row in grid.indices.dropLast().reversed() { arrange(row, by: below) }
        }
        // Each step sits under the ones that lead to it, as far as its neighbors leave room.
        for row in grid.indices {
            var edge = -CGFloat.infinity
            var moved: CGFloat = 0
            for index in grid[row] {
                let half = spots[index].room / 2
                let wish = above[index].isEmpty ? (edge.isFinite ? edge + spacing + half : 0)
                    : above[index].reduce(0) { $0 + spots[$1].center } / CGFloat(above[index].count)
                spots[index].center = max(wish, edge + spacing + half)
                moved += spots[index].center - wish
                edge = spots[index].center + half
            }
            let shift = moved / CGFloat(max(1, grid[row].count))
            for index in grid[row] { spots[index].center -= shift }
        }

        // Lines that share a side of a step leave it at different points, in the order of where they go.
        func port(_ edge: Int, at index: Int, among neighbors: (Int) -> Int?) -> CGFloat {
            let sharing = paths.indices.filter { neighbors($0) != nil }
                .sorted { (spots[neighbors($0)!].center, $0) < (spots[neighbors($1)!].center, $1) }
            let place = CGFloat((sharing.firstIndex(of: edge) ?? 0) + 1) / CGFloat(sharing.count + 1)
            return spots[index].center + spots[index].size.width * (place - 0.5)
        }
        // Where each line crosses the space after each row it passes.
        let tracks = paths.enumerated().map { index, path -> [CGFloat] in
            let (start, end) = (path[0], path[path.count - 1])
            return [port(index, at: start) { paths[$0][0] == start ? paths[$0][1] : nil }]
                + path.dropFirst().dropLast().map { spots[$0].center }
                + [port(index, at: end) { paths[$0].last == end ? paths[$0][paths[$0].count - 2] : nil }]
        }
        // Lines that turn in the same space each get a height of their own, unless they are far enough apart.
        var deepest: [Int] = []
        var lanes = tracks.map { [Int](repeating: 0, count: $0.count) }
        for row in grid.indices {
            var turns: [[ClosedRange<CGFloat>]] = []
            for index in paths.indices {
                let step = row - spots[paths[index][0]].row
                guard step >= 0, step < tracks[index].count - 1, abs(tracks[index][step] - tracks[index][step + 1]) > 0.5 else { continue }
                let span = min(tracks[index][step], tracks[index][step + 1]) - 4...max(tracks[index][step], tracks[index][step + 1]) + 4
                let lane = turns.indices.first { lane in !turns[lane].contains { $0.overlaps(span) } } ?? turns.count
                lanes[index][step] = lane
                if lane == turns.count { turns.append([span]) } else { turns[lane].append(span) }
            }
            deepest.append(max(1, turns.count))
        }

        // The space after a row holds its lines' turns and labels.
        func labelRow(_ index: Int) -> Int { returns.contains(index) ? rows[forward[index].from] : rows[forward[index].to] - 1 }
        var tops: [CGFloat] = []
        var heights: [CGFloat] = []
        var top: CGFloat = 0
        for row in grid.indices {
            let height = grid[row].map { spots[$0].size.height }.max() ?? 0
            let labeled = flow.edges.indices.filter { !flow.edges[$0].label.isEmpty && labelRow($0) == row }
                .map { turn(labels[$0]).height }.max()
            tops.append(top)
            heights.append(height)
            top += height + CGFloat(deepest[row]) * Self.lane + (labeled.map { $0 + 24 } ?? 22)
        }
        frames = flow.nodes.indices.map { node in
            let spot = spots[node]
            return CGRect(x: spot.center - spot.size.width / 2, y: tops[spot.row] + (heights[spot.row] - spot.size.height) / 2,
                          width: spot.size.width, height: spot.size.height)
        }
        for (index, path) in paths.enumerated() {
            let track = tracks[index]
            var points = [CGPoint(x: track[0], y: frames[path[0]].maxY)]
            for step in track.indices.dropLast() where abs(track[step] - track[step + 1]) > 0.5 {
                let row = spots[path[step]].row
                let y = tops[row] + heights[row] + CGFloat(lanes[index][step] + 1) * Self.lane
                points += [CGPoint(x: track[step], y: y), CGPoint(x: track[step + 1], y: y)]
            }
            points.append(CGPoint(x: track[track.count - 1], y: frames[path[path.count - 1]].minY))
            let back = returns.contains(index)
            let row = labelRow(index)
            let label = CGPoint(x: back ? track[1] : track[track.count - 1],
                                y: tops[row] + heights[row] + CGFloat(deepest[row]) * Self.lane + 6 + turn(labels[index]).height / 2)
            lines.append(Line(points: back ? points.reversed() : points, label: label))
        }
        // Everything starts at zero, whatever reached furthest to the left.
        let boxes = flow.edges.indices.filter { !flow.edges[$0].label.isEmpty }.map { index in
            let size = turn(labels[index])
            return CGRect(x: lines[index].label.x - size.width / 2, y: lines[index].label.y, width: size.width, height: 0)
        } + frames + lines.flatMap(\.points).map { CGRect(origin: $0, size: .zero) }
        let left = boxes.map(\.minX).min() ?? 0
        frames = frames.map { $0.offsetBy(dx: -left, dy: 0) }
        lines = lines.map { line in
            Line(points: line.points.map { CGPoint(x: $0.x - left, y: $0.y) }, label: CGPoint(x: line.label.x - left, y: line.label.y))
        }
        size = CGSize(width: (boxes.map(\.maxX).max() ?? 0) - left, height: (tops.last ?? 0) + (heights.last ?? 0))
        if sideways {
            func turn(_ point: CGPoint) -> CGPoint { CGPoint(x: point.y, y: point.x) }
            frames = frames.map { CGRect(x: $0.minY, y: $0.minX, width: $0.height, height: $0.width) }
            lines = lines.map { Line(points: $0.points.map(turn), label: turn($0.label)) }
            size = CGSize(width: size.height, height: size.width)
        }
    }

    private static let lane: CGFloat = 8

    /// The edges that lead back to an earlier step.
    private static func returning(_ flow: OCFlowchart) -> Set<Int> {
        enum Visit { case open, done }
        var visits: [Int: Visit] = [:]
        var found = Set<Int>()
        func visit(_ node: Int) {
            visits[node] = .open
            for (index, edge) in flow.edges.enumerated() where edge.from == node {
                switch visits[edge.to] {
                case .open: found.insert(index)
                case .done: break
                case nil: visit(edge.to)
                }
            }
            visits[node] = .done
        }
        for node in flow.nodes.indices where visits[node] == nil { visit(node) }
        return found
    }
}
