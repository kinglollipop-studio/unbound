import Foundation
import SwiftUI

struct OCSessionChanges: View {
    let api: OCAPI
    let sessionID: String

    @State private var state: LoadState = .loading
    @State private var isRefreshing = false
    @State private var reloadToken = 0
    @State private var loadRequest: UUID?
    @State private var loadedScope: ScopeKey?
    @State private var expanded: Set<String> = []
    @State private var lineCache = OCDiffLineCache()
    @State private var fullDiffs: Set<String> = []
    @State private var filterText = ""
    @State private var contentWidth: CGFloat = 0
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo: .body) private var typeScale: CGFloat = 100
    @AppStorage("duet.code.fontSize") private var codeFontSize: Double = 12.5
    @AppStorage("duet.code.fontFamily") private var codeFontFamily = "SF Mono"
    @AppStorage("duet.code.wrapLines") private var wrapLines = false
    @AppStorage("duet.code.showDiffSigns") private var showDiffSigns = true

    init(api: OCAPI, sessionID: String) {
        self.api = api
        self.sessionID = sessionID
    }

    private struct ScopeKey: Equatable {
        let scopeID: UUID
        let sessionID: String
    }

    private struct LoadKey: Equatable {
        let scope: ScopeKey
        let attempt: Int
    }

    private enum LoadState: Equatable {
        case loading
        case loaded([OCFileDiff])
        case failed(String)
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading changes")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Unable to load changes", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try again") { reloadToken += 1 }
                        .ocProminent()
                }
            case .loaded(let files) where files.isEmpty:
                ContentUnavailableView {
                    Label("No file changes", systemImage: "doc.text")
                } description: {
                    Text("This chat hasn’t changed any files.")
                } actions: {
                    if isRefreshing {
                        ProgressView("Refreshing changes…").controlSize(.small)
                    } else {
                        Button("Refresh", action: refresh).buttonStyle(.bordered).controlSize(.large)
                    }
                }
            case .loaded(let files):
                let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
                let visible = query.isEmpty ? files : files.filter { $0.file.localizedStandardContains(query) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        summaryBar(files, visible: visible, filtered: !query.isEmpty)
                        filterBar
                        if visible.isEmpty {
                            ContentUnavailableView { Label("No matching files", systemImage: "magnifyingglass") } description: {
                                Text("No changed files match \"\(query)\".")
                            } actions: { Button("Clear filter") { filterText = "" }.buttonStyle(.bordered).controlSize(.large) }
                                .frame(maxWidth: .infinity).padding(.vertical, 20)
                        } else { ForEach(visible) { fileCard($0) } }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                    .padding(12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .task(id: LoadKey(scope: ScopeKey(scopeID: api.scopeID, sessionID: sessionID), attempt: reloadToken)) {
            await load()
        }
    }

    private func summaryBar(_ files: [OCFileDiff], visible: [OCFileDiff], filtered: Bool) -> some View {
        let additions = files.reduce(0) { $0 + $1.additions }
        let deletions = files.reduce(0) { $0 + $1.deletions }
        let allExpanded = !visible.isEmpty && visible.allSatisfy { expanded.contains($0.id) }
        let total = files.count == 1 ? "1 file" : "\(files.count) files"
        let counts = HStack(spacing: 8) {
            Text(filtered ? "\(visible.count) of \(total)" : total)
                .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
            diffCounts(additions: additions, deletions: deletions)
        }
        let actions = HStack(spacing: 8) {
            if visible.count > 1 {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        if allExpanded { expanded.subtract(visible.map(\.id)) } else { expanded.formUnion(visible.map(\.id)) }
                    }
                } label: {
                    Text(allExpanded ? "Collapse all" : "Expand all").font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accentInk)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button(action: refresh) {
                Group {
                    if isRefreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing)
            .accessibilityLabel("Refresh changes")
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { counts.fixedSize(horizontal: true, vertical: false); Spacer(minLength: 8); actions.fixedSize(horizontal: true, vertical: false) }
            VStack(alignment: .leading, spacing: 8) { counts; actions }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField("Filter files", text: $filterText)
                .textFieldStyle(.plain).font(.subheadline).foregroundStyle(palette.ink).autocorrectionDisabled().accessibilityLabel("Filter changed files")
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !filterText.isEmpty {
                Button { filterText = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(palette.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                    .padding(.trailing, -10).padding(.vertical, -7)
                    .buttonStyle(.plain).accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 44).background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border, lineWidth: 1))
    }

    private func fileCard(_ file: OCFileDiff) -> some View {
        let isExpanded = expanded.contains(file.id)
        let statusColor = file.status == .added ? palette.ok : (file.status == .deleted ? palette.channelTint("red") : palette.warn)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    if isExpanded { expanded.remove(file.id) } else { expanded.insert(file.id) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.muted)
                        .frame(width: 12)
                    Text(file.status.badge)
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if let directory = file.directory {
                            Text(directory)
                                .font(.caption)
                                .foregroundStyle(palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    diffCounts(additions: file.additions, deletions: file.deletions)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(file.file), \(file.status.label), \(file.additions) additions, \(file.deletions) deletions")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Toggles file diff")

            if isExpanded {
                Divider()
                if let lines = lineCache.lines(for: file) {
                    diffLinesView(lines)
                    if let title = Self.fullDiffTitle(lineCount: lines.count, showingFullDiff: fullDiffs.contains(file.id)) {
                        Divider()
                        Button(title) {
                            fullDiffs.insert(file.id)
                            lineCache.forget(file)
                        }
                        .buttonStyle(.plain).font(.subheadline.weight(.medium)).foregroundStyle(palette.accentInk)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                        .accessibilityIdentifier("changes.whole-file")
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .task(id: file) { await computeLines(for: file) }
                }
            }
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    static func fullDiffTitle(lineCount: Int, showingFullDiff: Bool) -> String? {
        guard lineCount > OCDiffEngine.maxLines, !showingFullDiff else { return nil }
        return String(localized: "Show full diff")
    }

    @ViewBuilder
    private func diffLinesView(_ lines: [OCDiffLine]) -> some View {
        if lines.isEmpty {
            Text("No line changes to display.")
                .font(.caption)
                .foregroundStyle(palette.muted)
                .padding(12)
        } else {
            let typeface = CodeTypeface.resolve(codeFontFamily)
            let codeSize = CGFloat(min(max(codeFontSize, 9), 28)) * max(typeScale / 100, 0.7)
            let gutterSize = max(9, codeSize * 0.84)
            let gutterCol = ceil(CGFloat(max(2, String(max(lines.reduce(0) { max($0, $1.oldLine ?? 0, $1.newLine ?? 0) }, 1)).count)) * gutterSize * 0.64 + 4)
            let minRowWidth: CGFloat? = wrapLines || contentWidth <= 0 ? nil : contentWidth
            let content = LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    if line.kind == .hunk {
                        Text(line.text)
                            .font(typeface.font(size: max(10, codeSize * 0.92))).foregroundStyle(palette.accentInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: !wrapLines, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading).background(palette.accentSoft.opacity(0.65))
                            .accessibilityLabel(line.accessibilityText)
                    } else {
                        let bar: Color? = line.kind == .added ? palette.ok : (line.kind == .removed ? palette.channelTint("red") : nil)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            OCDiffLineNumbers(old: line.oldLine, new: line.newLine, column: gutterCol)
                            .font(typeface.font(size: gutterSize)).monospacedDigit().lineLimit(1).foregroundStyle(palette.faint)
                            .accessibilityHidden(true)
                            if showDiffSigns || differentiateWithoutColor {
                                Text(line.symbol).font(typeface.font(size: codeSize, weight: line.kind == .context ? .regular : .bold))
                                    .foregroundStyle(bar ?? palette.faint).accessibilityHidden(true)
                            }
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(typeface.font(size: codeSize)).foregroundStyle(palette.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: !wrapLines, vertical: true)
                        }
                        .padding(.vertical, 2)
                        .padding(.horizontal, 8)
                        .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading)
                        .background(bar?.opacity(0.13) ?? .clear)
                        .overlay(alignment: .leading) {
                            if let bar { Rectangle().fill(bar).frame(width: 3) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(line.accessibilityText)
                    }
                }
            }
            .textSelection(.enabled)
            .padding(.vertical, 4)
            if wrapLines { content } else { ScrollView(.horizontal) { content } }
        }
    }

    @ViewBuilder
    private func diffCounts(additions: Int, deletions: Int) -> some View {
        if additions > 0 || deletions > 0 {
            HStack(spacing: 6) {
                if additions > 0 { Text("+\(additions)").foregroundStyle(palette.ok) }
                if deletions > 0 { Text("-\(deletions)").foregroundStyle(palette.channelTint("red")) }
            }
            .font(.caption.weight(.semibold).monospacedDigit())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(additions) additions, \(deletions) deletions")
        }
    }

    private func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        loadRequest = nil
        reloadToken += 1
    }

    private func load() async {
        let scope = ScopeKey(scopeID: api.scopeID, sessionID: sessionID)
        guard !sessionID.isEmpty else {
            state = .failed("Open a chat to see its changes.")
            return
        }
        let request = UUID()
        loadRequest = request
        if loadedScope == scope, case .loaded = state {
            isRefreshing = true
        } else {
            state = .loading
            expanded = []
            fullDiffs = []
            filterText = ""
            lineCache = OCDiffLineCache()
        }
        defer { if loadRequest == request { isRefreshing = false } }
        do {
            let value = try await api.get("/api/session/\(OCAPI.segment(sessionID))/diff")
            let files = try OCDiffEngine.parse(value)
            guard !Task.isCancelled, loadRequest == request else { return }
            loadedScope = scope
            state = .loaded(files)
            lineCache.retain(files)
            expanded.formIntersection(Set(files.map(\.id)))
            if expanded.isEmpty, files.count == 1, let only = files.first { expanded.insert(only.id) }
        } catch {
            guard loadRequest == request, !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            state = .failed(error.localizedDescription)
        }
    }

    private func computeLines(for file: OCFileDiff) async {
        let limit = fullDiffs.contains(file.id) ? Int.max : OCDiffEngine.maxLines
        let job = Task.detached(priority: .userInitiated) { OCDiffEngine.lines(for: file, limit: limit) }
        let computed = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, case .loaded(let current) = state else { return }
        lineCache.store(computed, for: file, current: current)
    }
}

struct OCDiffLineCache {
    private struct Entry {
        let source: OCFileDiff
        let lines: [OCDiffLine]
    }

    private var entries: [String: Entry] = [:]

    func lines(for file: OCFileDiff) -> [OCDiffLine]? {
        guard let entry = entries[file.id], entry.source == file else { return nil }
        return entry.lines
    }

    mutating func store(_ lines: [OCDiffLine], for file: OCFileDiff, current: [OCFileDiff]) {
        guard current.contains(file) else { return }
        entries[file.id] = Entry(source: file, lines: lines)
    }

    mutating func forget(_ file: OCFileDiff) { entries[file.id] = nil }

    mutating func retain(_ files: [OCFileDiff]) {
        let sources = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        entries = entries.filter { sources[$0.key] == $0.value.source }
    }
}

struct OCFileDiff: Identifiable, Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
        case added, deleted, modified
        var badge: String { switch self { case .added: "A"; case .deleted: "D"; case .modified: "M" } }
        var label: String { switch self { case .added: "Added"; case .deleted: "Deleted"; case .modified: "Modified" } }
        var color: Color { switch self { case .added: .green; case .deleted: .red; case .modified: .orange } }
    }

    let id: String
    let file: String
    let status: Status
    let additions: Int
    let deletions: Int
    let patch: String

    var name: String { file.split(separator: "/").last.map(String.init) ?? file }
    var directory: String? {
        guard let slash = file.lastIndex(of: "/"), slash > file.startIndex else { return nil }
        return String(file[..<slash])
    }
}

struct OCDiffLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case hunk, context, added, removed }

    let id: Int
    let kind: Kind
    let oldLine: Int?
    let newLine: Int?
    let text: String

    var symbol: String { switch kind { case .added: "+"; case .removed: "-"; case .context: " "; case .hunk: "" } }
    var symbolColor: Color { switch kind { case .added: .green; case .removed: .red; default: .secondary } }
    var background: Color {
        switch kind {
        case .added: Color.green.opacity(0.13)
        case .removed: Color.red.opacity(0.13)
        default: .clear
        }
    }
    var barColor: Color? { switch kind { case .added: .green; case .removed: .red; default: nil } }
    var gutter: String {
        switch kind {
        case .added: newLine.map(String.init) ?? ""
        case .removed: oldLine.map(String.init) ?? ""
        case .context: (newLine ?? oldLine).map(String.init) ?? ""
        case .hunk: ""
        }
    }
    var accessibilityText: String {
        let prefix = switch kind {
        case .hunk: "Section"
        case .added: newLine.map { "Added line \($0)" } ?? "Added"
        case .removed: oldLine.map { "Removed line \($0)" } ?? "Removed"
        case .context: (newLine ?? oldLine).map { "Line \($0)" } ?? "Context"
        }
        return text.isEmpty ? "\(prefix), blank" : "\(prefix), \(text)"
    }
}

enum OCDiffEngine {
    static let maxLines = 600

    static func parse(_ value: OCValue) throws -> [OCFileDiff] {
        guard case .array(let items) = value["data"] else {
            throw OCError("OpenCode returned an unexpected diff response.")
        }
        var seen: [String: Int] = [:]
        return try items.map { item in
            guard let file = item["file"].string, !file.isEmpty,
                  let patch = item["patch"].string,
                  let additions = item["additions"].int, additions >= 0,
                  let deletions = item["deletions"].int, deletions >= 0,
                  let raw = item["status"].string, let status = OCFileDiff.Status(rawValue: raw) else {
                throw OCError("OpenCode returned an invalid file diff.")
            }
            let count = seen[file, default: 0]
            seen[file] = count + 1
            return OCFileDiff(id: count == 0 ? file : "\(file)#\(count)", file: file, status: status,
                              additions: additions, deletions: deletions, patch: patch)
        }
    }

    static func lines(for diff: OCFileDiff, limit: Int = maxLines) -> [OCDiffLine] { parsePatch(diff.patch, limit: limit) }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var result = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if normalized.hasSuffix("\n") { result.removeLast() }
        return result
    }

    private static func parsePatch(_ patch: String, limit: Int) -> [OCDiffLine] {
        let lines = splitLines(patch)
        let firstHunk = lines.firstIndex { $0.hasPrefix("@@") }
        var out: [OCDiffLine] = []
        var oldNum: Int?
        var newNum: Int?
        for line in lines[(firstHunk ?? lines.startIndex)...] {
            if line == #"\ No newline at end of file"# { continue }
            if out.count >= limit {
                out.append(OCDiffLine(id: out.count, kind: .hunk, oldLine: nil, newLine: nil, text: "Showing the first \(limit) lines"))
                break
            }
            if line.hasPrefix("@@") {
                (oldNum, newNum) = parseHunkHeader(line)
                out.append(OCDiffLine(id: out.count, kind: .hunk, oldLine: nil, newLine: nil, text: line))
            } else if oldNum == nil, newNum == nil, ["diff ", "index ", "--- ", "+++ "].contains(where: line.hasPrefix) {
                continue
            } else if line.hasPrefix("+") {
                out.append(OCDiffLine(id: out.count, kind: .added, oldLine: nil, newLine: newNum, text: String(line.dropFirst())))
                newNum = newNum.map { $0 + 1 }
            } else if line.hasPrefix("-") {
                out.append(OCDiffLine(id: out.count, kind: .removed, oldLine: oldNum, newLine: nil, text: String(line.dropFirst())))
                oldNum = oldNum.map { $0 + 1 }
            } else {
                let text = line.hasPrefix(" ") ? String(line.dropFirst()) : line
                out.append(OCDiffLine(id: out.count, kind: .context, oldLine: oldNum, newLine: newNum, text: text))
                oldNum = oldNum.map { $0 + 1 }
                newNum = newNum.map { $0 + 1 }
            }
        }
        return out
    }

    private static func parseHunkHeader(_ header: String) -> (Int?, Int?) {
        var oldNum: Int?
        var newNum: Int?
        for token in header.split(separator: " ") {
            if token.hasPrefix("-"), oldNum == nil { oldNum = Int(token.dropFirst().prefix(while: \.isNumber)) }
            else if token.hasPrefix("+"), newNum == nil { newNum = Int(token.dropFirst().prefix(while: \.isNumber)) }
        }
        return (oldNum, newNum)
    }

}

/// A line's two numbers. An added or removed line has one: the other keeps a space, because empty words
/// have no baseline and would push the number down and make the row taller.
struct OCDiffLineNumbers: View {
    let old: Int?
    let new: Int?
    let column: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            number(old)
            number(new)
        }
        // Only the code can be selected and copied.
        .textSelection(.disabled)
    }

    private func number(_ line: Int?) -> some View {
        Text(line.map(String.init) ?? " ").frame(width: column, alignment: .trailing)
    }
}
