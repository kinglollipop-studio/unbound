import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct OCFiles: View {
    let api: OCAPI
    let directory: String
    var sessionID: String? = nil
    var projectTitle: String? = nil

    var body: some View {
        OCScopedFiles(api: api, directory: directory, sessionID: sessionID, projectTitle: projectTitle)
            .id(OCFileScope(server: api.scopeID, directory: directory, sessionID: sessionID))
    }
}

struct OCFileScope: Hashable {
    let server: UUID
    let directory: String
    let sessionID: String?
}

private struct OCScopedFiles: View {
    let api: OCAPI
    let directory: String
    let sessionID: String?
    let projectTitle: String?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [OCFileRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            folder("")
                .ocOnEscape { dismiss() }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.accessibilityIdentifier("files.done")
                    }
                }
                .navigationDestination(for: OCFileRoute.self) { route in
                    switch route {
                    case .folder(let name): folder(name).id(name).ocEscapeGoesBack()
                    case .file(let file): OCFilePreview(api: api, directory: directory, filePath: file).ocEscapeGoesBack()
                    case .assets:
                        if let sessionID { OCSessionAssets(api: api, sessionID: sessionID).ocEscapeGoesBack() }
                    }
                }
        }
    }

    private func folder(_ name: String) -> some View {
        OCFolderView(api: api, directory: directory, folderPath: name, projectTitle: projectTitle,
                     showsShared: name.isEmpty && sessionID != nil) { parent in
            path = parent
                .split(separator: "/")
                .reduce(into: [OCFileRoute]()) { routes, component in
                    if case .folder(let prior) = routes.last {
                        routes.append(.folder(prior + "/" + component))
                    } else {
                        routes.append(.folder(String(component)))
                    }
                }
        }
    }
}

private enum OCFileRoute: Hashable {
    case folder(String)
    case file(String)
    case assets
}

struct OCFileEntry: Identifiable, Hashable, Sendable {
    let path: String
    let isDirectory: Bool
    var id: String { path }
    var name: String { OCPath.name(of: path) }
    /// Unbound ends the files it makes with a code that keeps their names apart. Make leaves it out too.
    var title: String {
        name.replacingOccurrences(of: #" - [0-9a-f]{10}(?=\.[^.]+$)"#, with: "", options: .regularExpression)
    }

    var symbol: String {
        if isDirectory { return "folder.fill" }
        guard let type = UTType(filenameExtension: OCPath.fileExtension(of: name)) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .sourceCode) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .text) || type.conforms(to: .json) || type.conforms(to: .propertyList) { return "doc.text" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        return "doc"
    }

    func relativeParent(from folderPath: String) -> String? {
        let prefix = folderPath.isEmpty ? "" : folderPath + "/"
        let rel = !prefix.isEmpty && path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        guard let slash = rel.lastIndex(of: "/") else { return nil }
        return String(rel[..<slash])
    }

    static func parse(_ response: OCValue, inside folderPath: String) -> [OCFileEntry] {
        let raw = response["data"].array
        let prefix = folderPath.isEmpty ? "" : folderPath + "/"
        var seen = Set<String>()
        return raw.compactMap { item in
            guard let rawPath = item["path"].string, let clean = OCPath.relative(rawPath),
                  prefix.isEmpty || clean.hasPrefix(prefix),
                  let kind = item["type"].string, kind == "file" || kind == "directory",
                  seen.insert(clean).inserted else { return nil }
            return OCFileEntry(path: clean, isDirectory: kind == "directory")
        }
    }

    static let searchLimit = 200

    static func parseSearch(_ response: OCValue, inside folderPath: String) throws -> (entries: [Self], mayBeIncomplete: Bool) {
        guard case .array(let raw) = response["data"] else { throw OCError("OpenCode did not return search results.") }
        // The server applies the limit before the folder filter.
        return (parse(response, inside: folderPath), raw.count >= searchLimit)
    }

    static func matching(_ term: String, native: [Self] = [], current: [Self], folderPath: String) -> [Self] {
        var seen = Set(native.map(\.path))
        let local = current.filter { entry in
            (entry.name.localizedStandardContains(term)
                || entry.relativeParent(from: folderPath).map { ($0 + "/" + entry.name).localizedStandardContains(term) } == true)
                && seen.insert(entry.path).inserted
        }
        return native + local
    }
}

@MainActor @Observable
final class OCFolderListing {
    let api: OCAPI
    let directory: String
    let folderPath: String

    private(set) var entries: [OCFileEntry] = []
    private(set) var loading = false
    private(set) var hasLoaded = false
    private(set) var issue: String?
    @ObservationIgnored private var loadedRevision: Int?
    var canRefreshEmptyFolder: Bool { hasLoaded && entries.isEmpty && !loading && issue == nil }

    init(api: OCAPI, directory: String, folderPath: String = "") {
        self.api = api
        self.directory = directory
        self.folderPath = folderPath
    }

    func load(force: Bool, revision: Int = 0) async {
        guard !loading, (loadedRevision != revision || force), !Task.isCancelled else { return }
        loading = true
        issue = nil
        defer { loading = false }
        do {
            var params = OCAPI.location(directory)
            if !folderPath.isEmpty {
                guard let clean = OCPath.relative(folderPath) else { throw OCError("Invalid folder path.") }
                params["path"] = clean
            }
            let response = try await api.get("/api/fs/list", query: params)
            try Task.checkCancellation()
            guard case .array = response["data"] else {
                throw OCError("OpenCode did not return this folder’s files.")
            }
            entries = OCFileEntry.parse(response, inside: folderPath).sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            hasLoaded = true
            loadedRevision = revision
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

@MainActor @Observable
final class OCFolderExport {
    private(set) var saving = false
    var exporting = false
    private(set) var original: OCFileOriginal?
    var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeID: UUID?

    func start(api: OCAPI, directory: String, path: String) {
        start { try await OCFileOriginal.download(api: api, directory: directory, path: path) }
    }

    func start(load: @escaping @Sendable () async throws -> OCFileOriginal) {
        guard !saving, !exporting else { return }
        let id = UUID()
        activeID = id
        saving = true
        error = nil
        task = Task { [weak self] in
            defer {
                if let self, self.activeID == id {
                    self.saving = false
                    self.task = nil
                    self.activeID = nil
                }
            }
            do {
                let downloaded = try await load()
                guard let self, !Task.isCancelled, self.activeID == id else { return }
                self.original = downloaded
                self.exporting = true
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                guard let self, !Task.isCancelled, self.activeID == id else { return }
                self.error = OCServerSelection.explain(error)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        activeID = nil
        saving = false
    }

    func finish(_ result: Result<URL, any Error>) {
        if case .failure(let error) = result { self.error = error.localizedDescription }
        exporting = false
        original = nil
    }

    func cancelExport() {
        exporting = false
        original = nil
    }
}

private struct OCFolderView: View {
    @State private var listing: OCFolderListing
    @State private var searchResults: (entries: [OCFileEntry], mayBeIncomplete: Bool) = ([], false)
    @State private var query = ""
    @State private var deliveredSearch: SearchKey?
    @State private var searchError: String?
    @State private var reloadToken = 0
    @State private var searchToken = 0
    @State private var searchRequest: UUID?
    @State private var export = OCFolderExport()
    @FocusState private var searchFocused: Bool
    @Environment(\.duetPalette) private var palette

    private let projectTitle: String?
    private let showsShared: Bool
    private let openAncestor: (String) -> Void

    init(api: OCAPI, directory: String, folderPath: String, projectTitle: String? = nil, showsShared: Bool = false,
         openAncestor: @escaping (String) -> Void) {
        self.projectTitle = projectTitle
        self.showsShared = showsShared
        self.openAncestor = openAncestor
        _listing = State(initialValue: OCFolderListing(api: api, directory: directory, folderPath: folderPath))
    }

    private struct SearchKey: Hashable {
        let query: String
        let token: Int
    }

    private var api: OCAPI { listing.api }
    private var directory: String { listing.directory }
    private var folderPath: String { listing.folderPath }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeSearch: Bool { !trimmedQuery.isEmpty }
    private var visibleEntries: [OCFileEntry] {
        guard activeSearch else { return listing.entries }
        let native = deliveredSearch?.query == trimmedQuery ? searchResults.entries : []
        return OCFileEntry.matching(trimmedQuery, native: native, current: listing.entries, folderPath: folderPath)
    }
    private var activeLoading: Bool { activeSearch ? deliveredSearch != searchKey : listing.loading || !listing.hasLoaded && listing.issue == nil }
    private var activeError: String? {
        activeSearch ? (deliveredSearch == searchKey ? searchError : nil) : listing.issue
    }
    private var searchMayBeIncomplete: Bool {
        deliveredSearch == searchKey && searchError == nil && searchResults.mayBeIncomplete
    }
    private var searchKey: SearchKey { SearchKey(query: trimmedQuery, token: searchToken) }

    private var title: String {
        if !folderPath.isEmpty { return OCPath.name(of: folderPath) }
        guard let name = projectTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, UUID(uuidString:name) == nil else { return "Files" }
        return "Files · " + name
    }

    var body: some View {
        Group {
            if activeLoading && visibleEntries.isEmpty {
                ProgressView(activeSearch ? "Searching" : "Loading files")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = activeError, visibleEntries.isEmpty {
                ContentUnavailableView {
                    Label(activeSearch ? "Couldn’t search files" : "Couldn’t load folder",
                          systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try again", action: retry)
                        .ocProminent()
                }
            } else if activeSearch && visibleEntries.isEmpty && searchMayBeIncomplete {
                ContentUnavailableView("Search may be incomplete", systemImage: "magnifyingglass",
                                       description: Text("Try a more specific search."))
            } else if activeSearch && visibleEntries.isEmpty {
                ContentUnavailableView.search(text: trimmedQuery)
                    .accessibilityIdentifier("files.search.empty")
            } else if !activeSearch && !showsShared && listing.canRefreshEmptyFolder {
                ContentUnavailableView {
                    Label("Empty folder", systemImage: "folder")
                } description: {
                    Text("This folder has no files yet.")
                } actions: {
                    Button("Refresh", action: retry).ocProminent()
                }
            } else {
                List {
                    if let message = activeError {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(palette.muted)
                            Button("Try again", action: retry).buttonStyle(.bordered)
                        }
                    }
                    if activeSearch && activeLoading {
                        ProgressView("Searching this workspace").font(.footnote)
                    }
                    if searchMayBeIncomplete {
                        Label("Search may be incomplete", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(palette.muted)
                    }
                    Section {
                        if showsShared && !activeSearch {
                            NavigationLink(value: OCFileRoute.assets) { sharedRow }
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
                                .accessibilityIdentifier("files.assets")
                        }
                        ForEach(visibleEntries) { entry in
                            NavigationLink(value: entry.isDirectory ? OCFileRoute.folder(entry.path) : OCFileRoute.file(entry.path)) {
                                entryRow(entry)
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
                            .accessibilityIdentifier("files.entry." + entry.path)
                            .contextMenu {
                                if !entry.isDirectory { fileActions(entry) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    if activeSearch { searchToken += 1 } else { await listing.load(force: true, revision: reloadToken) }
                }
            }
        }
        .frame(maxWidth: 940)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        // A Mac list adds this inset twice, which leaves an empty band above the first file.
        .modifier(OCFixedHeader { searchHeader })
        #else
        .safeAreaInset(edge: .top, spacing: 0) {
            searchHeader
        }
        #endif
        .background(palette.background)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: reloadToken) { await listing.load(force: true, revision: reloadToken) }
        .task(id: searchKey) { await runSearch() }
        .fileExporter(isPresented: Binding(get: { export.exporting }, set: { export.exporting = $0 }),
                      document: export.original.map { OCFileDocument($0.file) },
                      contentTypes: [export.original?.exportKind ?? .data],
                      defaultFilename: export.original?.filename) { result in
            export.finish(result)
        } onCancellation: {
            export.cancelExport()
        }
        .alert("Couldn’t save the original", isPresented: Binding(
            get: { export.error != nil },
            set: { if !$0 { export.error = nil } }
        )) {
            Button("OK") { export.error = nil }
        } message: { Text(export.error ?? "") }
        .onDisappear { export.cancel() }
    }

    @ViewBuilder private func fileActions(_ entry: OCFileEntry) -> some View {
        Button("Save original…", systemImage: "square.and.arrow.down") { save(entry) }
            .disabled(export.saving || export.exporting)
            .accessibilityIdentifier("files.entry.save")
        ShareLink(item: OCFileShare(api: api, directory: directory, path: entry.path),
                  preview: SharePreview(entry.name, image: Image(systemName: "doc"))) {
            Label("Share original", systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("files.entry.share")
    }

    private func save(_ entry: OCFileEntry) {
        export.start(api: api, directory: directory, path: entry.path)
    }

    private var searchHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !folderPath.isEmpty { breadcrumbs }
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
                TextField("Search files and folders", text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .accessibilityIdentifier("files.search")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain)
                        .padding(.trailing, -12)
                        .accessibilityLabel("Clear search")
                        .accessibilityIdentifier("files.search.clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(maxWidth: 940, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(palette.background)
    }

    private var breadcrumbs: some View {
        let names = folderPath.split(separator: "/")
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ancestor("Files", path: "")
                ForEach(names.indices, id: \.self) { index in
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.faint)
                        .accessibilityHidden(true)
                    if index == names.count - 1 {
                        Text(verbatim: String(names[index])).font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.ink)
                            .accessibilityAddTraits(.isSelected)
                    } else {
                        ancestor(String(names[index]), path: names.prefix(index + 1).joined(separator: "/"))
                    }
                }
            }
            .frame(minHeight: 36)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("files.path")
    }

    private func ancestor(_ name: String, path: String) -> some View {
        Button { openAncestor(path) } label: {
            Text(verbatim: name)
                .font(.subheadline.weight(.medium)).foregroundStyle(palette.accentInk)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(path.isEmpty ? "files.path.root" : "files.path." + path)
    }

    private var sharedRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle").font(.subheadline)
                .foregroundStyle(palette.accentInk)
                .frame(width: 34, height: 34)
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Shared in this chat").font(.body).foregroundStyle(palette.ink)
                Text("Pictures and files that you or Unbound attached").font(.caption).foregroundStyle(palette.muted)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func entryRow(_ entry: OCFileEntry) -> some View {
        let parent = activeSearch ? entry.relativeParent(from: folderPath) : nil
        return HStack(spacing: 10) {
            Image(systemName: entry.symbol)
                .font(.subheadline)
                .foregroundStyle(entry.isDirectory ? palette.accentInk : palette.muted)
                .frame(width: 34, height: 34)
                .background(entry.isDirectory ? palette.accentSoft : palette.subtle, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.title)
                    .font(.body)
                    .foregroundStyle(palette.ink)
                if let parent {
                    Text(verbatim: parent)
                        .font(.caption)
                        .foregroundStyle(palette.muted)
                }
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(for: entry, parent: parent))
    }

    private func accessibilityLabel(for entry: OCFileEntry, parent: String?) -> String {
        let kind = entry.isDirectory ? "folder" : "file"
        return parent.map { "\(entry.title), \(kind) in \($0)" } ?? "\(entry.title), \(kind)"
    }

    private func retry() {
        if activeSearch { searchToken += 1 } else { reloadToken += 1 }
    }

    private func runSearch() async {
        let key = searchKey
        let term = key.query
        let request = UUID()
        searchRequest = request
        guard !term.isEmpty else {
            searchResults = ([], false)
            searchError = nil
            deliveredSearch = nil
            return
        }
        searchError = nil
        do {
            try await Task.sleep(for: .milliseconds(220))
            var params = OCAPI.location(directory)
            params["query"] = term
            params["limit"] = String(OCFileEntry.searchLimit)
            let response = try await api.get("/api/fs/find", query: params)
            try Task.checkCancellation()
            guard searchRequest == request else { return }
            searchResults = try OCFileEntry.parseSearch(response, inside: folderPath)
            deliveredSearch = key
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, searchRequest == request else { return }
            if deliveredSearch?.query != term { searchResults = ([], false) }
            searchError = ((error as? OCError)?.status ?? 0) >= 500
                ? String(localized: "The search didn’t finish, so some files may be missing.")
                : OCServerSelection.explain(error)
            deliveredSearch = key
        }
    }
}

enum OCUTF8Preview {
    static func decode(_ data: Data, limit: Int) -> (text: String, truncated: Bool)? {
        if data.count <= limit {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return (text, false)
        }
        let head = data.prefix(limit)
        for cuts in 0...3 where head.count >= cuts {
            if let text = String(data: head.dropLast(cuts), encoding: .utf8) { return (text, true) }
        }
        return nil
    }

    static func read(_ url: URL, limit: Int) throws -> (text: String, truncated: Bool)? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        return decode(bytes, limit: limit)
    }
}

#if os(macOS)
private struct OCFixedHeader<Header: View>: ViewModifier {
    @ViewBuilder let header: Header
    func body(content: Content) -> some View { VStack(spacing: 0) { header; content } }
}
#endif
