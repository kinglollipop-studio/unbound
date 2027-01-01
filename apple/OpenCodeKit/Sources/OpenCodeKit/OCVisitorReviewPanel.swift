import SwiftUI

struct OCVisitorReviewRow: Identifiable {
    let id: String
    let number: Int
    let namespace: OCVisitorScope.Namespace
    let comment: OCVisitorComment
    let verifiedEmail: String?
    let done: Bool
    let earlier: Bool
    let canSetState: Bool
    var unavailable = false

    var author: String {
        // The authenticated account is an email address, not a verified name.
        guard let verifiedEmail, comment.author == verifiedEmail,
              let handle = verifiedEmail.split(separator: "@").first else { return comment.author }
        return String(handle)
    }

    var pinName: String {
        String((author.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? author).prefix(24))
    }
}

struct OCVisitorReviewPanel: View {
    @Bindable var review: OCVisitorReview
    let workspace: OCWorkspace
    let directory: String?
    let dictationKey: OCVisitorReview.DictationKey
    let rows: [OCVisitorReviewRow]
    let loading: Bool
    let available: Bool
    let canLoadMore: Bool
    let failed: Bool
    let problem: String?
    let sending: Bool
    let moving: String?
    let close: () -> Void
    let retry: () -> Void
    let loadMore: () -> Void
    let toggleAll: () -> Void
    let open: (OCVisitorReviewRow) -> Void
    let setDone: (OCVisitorReviewRow) -> Void
    let send: ([OCVisitorReviewRow], Bool) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var headingFocused: Bool
    @State private var space = ComposeSpace.regular

    private enum ComposeSpace: Equatable {
        case regular, short, shortAndWide

        init(_ size: CGSize) {
            self = size.height >= 400 ? .regular : size.width >= 390 ? .shortAndWide : .short
        }
    }

    private var tab: [OCVisitorReviewRow] { rows.filter { $0.done == review.showsDone } }
    private var selection: [OCVisitorReviewRow] { rows.filter { review.selected.contains($0.id) } }
    private var detail: OCVisitorReviewRow? { rows.first { $0.id == review.detail } }
    private var busy: Bool { sending || moving != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if detail != nil {
                    Button { review.showList() } label: { Label("Comments", systemImage: "chevron.left") }
                        .buttonStyle(.plain).foregroundStyle(palette.accentInk).ocTarget()
                        .accessibilityFocused($headingFocused)
                } else {
                    Text("Visitor comments").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($headingFocused)
                }
                Spacer()
                Button("Done", action: close).buttonStyle(.plain).foregroundStyle(palette.accentInk).ocTarget()
                    .accessibilityIdentifier("artifacts.visitor-comments.close")
            }
            .padding(.horizontal, 18).padding(.top, 8)

            if let problem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(palette.warn).padding(.horizontal, 18).padding(.bottom, 8)
            }
            if let detail {
                ScrollView { detailBody(detail).padding(.horizontal, 20).padding(.vertical, 10) }
                    .defaultScrollAnchor(.top)
                compose(target: .comment(detail.id), comments: [detail], group: false)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { statusPicker; selectAll.fixedSize() }
                    VStack(alignment: .trailing, spacing: 4) { statusPicker; selectAll }
                }
                .padding(.horizontal, 18).padding(.bottom, 8)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(tab) { row in listRow(row) }
                        if loading { ProgressView("Loading visitor comments…").padding(20) }
                        else if failed {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Couldn’t load visitor comments.").foregroundStyle(palette.warn)
                                Button("Try again", action: retry).ocTarget()
                            }.padding(20)
                        } else if tab.isEmpty {
                            let title: LocalizedStringKey = review.showsDone ? "No comments marked as done."
                                : !available ? "Visitor comments aren’t available."
                                : rows.isEmpty ? "No visitor comments yet." : "All comments are done."
                            Text(title).foregroundStyle(palette.muted)
                                .frame(maxWidth: .infinity).padding(.vertical, 38)
                        }
                        if canLoadMore && !loading { Button("Load more", action: loadMore).ocTarget().padding(.horizontal, 18) }
                    }
                }
                if !selection.isEmpty { compose(target: .selection(review.selected), comments: selection, group: true) }
            }
        }
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .onGeometryChange(for: ComposeSpace.self) { ComposeSpace($0.size) } action: { space = $0 }
        .onChange(of: review.detail) { _, _ in headingFocused = true }
        .ocOnEscape {
            if detail != nil { review.showList() } else { close() }
        }
    }

    private var statusPicker: some View {
        Picker("Comment status", selection: Binding { review.showsDone } set: { review.filter(done: $0) }) {
            Text("Open \(rows.lazy.filter { !$0.done }.count)").tag(false)
            Text("Done \(rows.lazy.filter(\.done).count)").tag(true)
        }
        .labelsHidden().pickerStyle(.segmented)
        .accessibilityIdentifier("artifacts.visitor-comments.status")
    }

    @ViewBuilder private var selectAll: some View {
        if !tab.isEmpty {
            let all = review.selected.isSuperset(of: tab.map(\.id))
            Button(all && !canLoadMore ? "Deselect all" : "Select all", action: toggleAll)
                .buttonStyle(.plain).foregroundStyle(palette.accentInk).ocTarget().disabled(busy || failed || loading)
        }
    }

    private func listRow(_ row: OCVisitorReviewRow) -> some View {
        let checked = review.selected.contains(row.id)
        return VStack(spacing: 0) {
            Divider()
            HStack(alignment: .top, spacing: 0) {
                Button { review.toggle(row.id) } label: {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 23)).foregroundStyle(checked ? palette.accentInk : palette.muted)
                        .frame(width: 44, height: 44).contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(busy)
                .accessibilityLabel("Select comment \(row.number) from \(row.author)")
                .accessibilityValue(checked ? "Selected" : "Not selected")
                .accessibilityAddTraits(checked ? .isSelected : [])
                Button { open(row) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 5) {
                            byline(row)
                            if row.verifiedEmail == nil { identity(row) }
                            Text(verbatim: row.comment.text).font(.subheadline).lineLimit(3)
                            if row.unavailable { Text("Couldn’t refresh this comment").font(.caption).foregroundStyle(palette.warn) }
                            place(row)
                            if !(review.notes[row.id] ?? "").isEmpty {
                                Text("Your note added").font(.caption).foregroundStyle(palette.muted)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted).accessibilityHidden(true)
                    }.padding(.vertical, 12).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("artifacts.visitor-comments.comment.\(row.number)")
            }
        }.padding(.horizontal, 14)
    }

    private func detailBody(_ row: OCVisitorReviewRow) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            byline(row)
            identity(row)
            if row.unavailable {
                Text("Couldn’t refresh this comment").font(.footnote).foregroundStyle(palette.warn)
                Button("Try again", action: retry).ocTarget().disabled(busy || loading)
            }
            Text(verbatim: row.comment.text).textSelection(.enabled).padding(.vertical, 6)
            place(row)
            ViewThatFits(in: .horizontal) {
                HStack { statusAction(row); Spacer(); includeButton(row) }
                VStack(alignment: .leading) { statusAction(row); includeButton(row) }
            }.padding(.top, 2)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func statusAction(_ row: OCVisitorReviewRow) -> some View {
        if row.canSetState {
            Button { setDone(row) } label: {
                Label(row.done ? "Reopen" : "Mark as done", systemImage: row.done ? "arrow.uturn.backward" : "checkmark.circle")
            }
            .buttonStyle(.plain).foregroundStyle(palette.accentInk).ocTarget()
            .disabled(busy || !available)
        }
    }

    private func includeButton(_ row: OCVisitorReviewRow) -> some View {
        Button(review.selected.contains(row.id) ? "View selection" : "Select more") { review.includeDetail() }
            .buttonStyle(.plain).foregroundStyle(palette.accentInk).ocTarget().disabled(busy)
            .accessibilityIdentifier("artifacts.visitor-comments.select-more")
    }

    private func byline(_ row: OCVisitorReviewRow) -> some View {
        HStack(spacing: 5) {
            if !row.done && !review.seen.contains(row.id) {
                Circle().fill(Color.ocMark(scheme)).frame(width: 7, height: 7).accessibilityLabel("New")
            }
            Text(verbatim: row.author).font(.subheadline.weight(.semibold))
            if row.verifiedEmail != nil {
                Image(systemName: "checkmark.circle").font(.caption).foregroundStyle(palette.ok).accessibilityLabel("Email verified")
            }
            Spacer(minLength: 3)
            if let date = row.comment.date { Text(date, style: .time).font(.caption).foregroundStyle(palette.muted) }
        }
    }

    private func identity(_ row: OCVisitorReviewRow) -> some View {
        Group {
            if let email = row.verifiedEmail { Text("\(email) · Email verified") }
            else { Text("Public link · Name unverified") }
        }.font(.caption).foregroundStyle(palette.muted)
    }

    private func place(_ row: OCVisitorReviewRow) -> some View {
        HStack(spacing: 5) {
            Text(row.number, format: .number).font(.caption2.weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 3)
                .foregroundStyle(Color.ocMarkInk(scheme)).background(Color.ocMark(scheme), in: .capsule)
            Text(verbatim: row.comment.placeLabel).foregroundStyle(palette.muted)
            if row.earlier {
                if let version = row.comment.version { Text("· Earlier version (v\(version, format: .number))") }
                else { Text("· Earlier version") }
            }
        }.font(.caption).foregroundStyle(palette.accentInk)
    }

    private func compose(target: OCVisitorReview.NoteTarget, comments: [OCVisitorReviewRow], group: Bool) -> some View {
        let draft = review.dictation(for: target)
        let note = Binding { review.note(target) } set: { review.editNote($0, in: target) }
        let incomplete = group ? comments.first(where: { review.blocksGroupSend($0.id) }) : nil
        let compact = space != .regular && !typeSize.isAccessibilitySize
        // Keep the same text field alive when the software keyboard changes the
        // available space. The selection list and both actions stay reachable.
        let controls = compact && space == .shortAndWide
            ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return VStack(spacing: compact ? 4 : 8) {
            controls {
                TextField(group ? "Add a note for this selection…" : "Add a note for chat…", text: note, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...(compact ? 2 : 3)).padding(compact ? 8 : 12)
                    .frame(minHeight: 44)
                    .background(palette.subtle, in: .rect(cornerRadius: 14))
                    .disabled(busy)
                    .accessibilityLabel("Owner note")
                    .accessibilityIdentifier("artifacts.visitor-comments.note")
                HStack(spacing: 4) {
                    if let directory {
                        OCArtifactMicrophone(workspace: workspace, directory: directory, draft: draft,
                                             destination: review.dictationDestination(target, dictation: draft),
                                             enabled: !busy && available, cancellingCommitOnLeave: true,
                                             isCurrent: { review.noteTarget == target },
                                             retain: { [weak review, dictationKey] in review?.retainDictation(dictationKey) },
                                             settled: { [weak review, dictationKey] in review?.releaseDictation(dictationKey) })
                    }
                    Button {
                        guard incomplete == nil, !draft.blocksAction, review.noteTarget == target else { return }
                        if draft.recording.busy {
                            draft.commit.afterDictation(.send, using: draft.recording) {
                                if review.noteTarget == target { send(comments, group) }
                            }
                        } else { send(comments, group) }
                    } label: {
                        Group {
                            if sending { ProgressView().tint(palette.primaryButtonForeground) }
                            else { Text(comments.count > 1 ? "Send \(comments.count) comments to chat" : "Send to chat") }
                        }
                        .font(.body.weight(.semibold)).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity).ocTarget()
                        .background(palette.primaryButtonBackground, in: .capsule)
                        .foregroundStyle(palette.primaryButtonForeground)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || !available || draft.blocksAction || incomplete != nil || comments.contains(where: \.unavailable))
                    .accessibilityIdentifier("artifacts.visitor-comments.send")
                }
            }
            if draft.recording.control.canRetry {
                OCDictationKeptBar(dictation: draft.recording, enabled: !busy && available,
                                   idPrefix: "artifacts.visitor-comments.dictation",
                                   retry: { [weak review] in
                    guard let review else { return }
                    let key = dictationKey
                    draft.retry(workspace: workspace,
                                settled: { [weak review] in review?.releaseDictation(key) })
                })
            }
            if let incomplete {
                Button("Finish the note for comment \(incomplete.number)") { open(incomplete) }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(palette.accentInk)
            } else {
                Text("Chat will suggest changes, not edit the page.")
                    .font(.caption).foregroundStyle(palette.muted).multilineTextAlignment(.center)
            }
        }
        .padding(compact ? 9 : 14).frame(maxWidth: .infinity)
        .overlay(alignment: .top) { Divider() }
        .id(target)
    }
}
