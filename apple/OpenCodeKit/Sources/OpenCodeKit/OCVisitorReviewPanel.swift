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
    var pinMissing = false
    var pinLocated = false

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

    var folded = false
    var showPin: (OCVisitorReviewRow) -> Void = { _ in }
    var onNoteFocus: (Bool) -> Void = { _ in }
    var dismissInspector = 0
    var onInspector: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.ocVisitorComposeRoom) private var composeRoom
    @AccessibilityFocusState private var headingFocused: Bool
    @AccessibilityFocusState private var inspectorFocus: InspectorFocus?
    @State private var space = ComposeSpace.regular
    @State private var selecting = false
    @State private var detailHeight: CGFloat = 96
    @State private var inspector: Inspector?
    @FocusState private var noteFocused: Bool

    private enum Inspector: Equatable { case actions, identity }
    private enum InspectorFocus: Hashable { case actions, identity, contents }

    private enum ComposeSpace: Equatable {
        case regular, short, shortAndWide

        init(_ size: CGSize) {
            self = size.height >= 400 ? .regular : size.width >= 390 ? .shortAndWide : .short
        }
    }

    private var tab: [OCVisitorReviewRow] { rows.filter { $0.done == review.showsDone } }
    private var selection: [OCVisitorReviewRow] { tab.filter { review.selected.contains($0.id) } }
    private var detail: OCVisitorReviewRow? { rows.first { $0.id == review.detail } }
    private var busy: Bool { sending || moving != nil }

    private var paint: OCVisitorCardPaint { .init(scheme) }

    var body: some View {
        let corner: CGFloat = folded ? 26 : 24
        let pending = review.selected.subtracting(Set(rows.map(\.id)))
        let shape = UnevenRoundedRectangle(topLeadingRadius: corner, bottomLeadingRadius: folded ? 0 : corner,
                                           bottomTrailingRadius: folded ? 0 : corner, topTrailingRadius: corner)
        VStack(alignment: .leading, spacing: 0) {
            header
            if let problem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(paint.warn).padding(.horizontal, 18).padding(.bottom, 8)
            }
            if let detail {
                if detail.unavailable { refreshNotice }
                ScrollView {
                    detailBody(detail).padding(.horizontal, 17).padding(.top, 3).padding(.bottom, noteFocused ? 6 : 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = $0 }
                }
                    .frame(maxHeight: detailHeight)
                    .defaultScrollAnchor(.top)
                compose(target: .comment(detail.id), comments: [detail], group: false)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { statusPicker; if selecting { selectAll.fixedSize() } }
                    VStack(alignment: .trailing, spacing: 4) { statusPicker; if selecting { selectAll } }
                }
                .padding(.horizontal, 18).padding(.bottom, 8)
                if !pending.isEmpty {
                    Text("Some selected comments haven’t loaded yet and won’t be included until they appear.")
                        .font(.caption).foregroundStyle(paint.muted)
                        .padding(.horizontal, 18).padding(.bottom, 8)
                        .accessibilityIdentifier("artifacts.visitor-comments.selection-pending")
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(tab) { row in listRow(row) }
                        if loading { ProgressView("Loading visitor comments…").padding(20) }
                        else if failed {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Couldn’t load visitor comments.").foregroundStyle(paint.warn)
                                Button("Try again", action: retry).ocTarget()
                            }.padding(20)
                        } else if tab.isEmpty {
                            let title: LocalizedStringKey = review.showsDone ? "No comments marked as done."
                                : !available ? "Visitor comments aren’t available."
                                : rows.isEmpty ? "No visitor comments yet." : "All comments are done."
                            Text(title).foregroundStyle(paint.muted)
                                .frame(maxWidth: .infinity).padding(.vertical, 38)
                        }
                        if canLoadMore && !loading { Button("Load more", action: loadMore).ocTarget().padding(.horizontal, 18) }
                    }
                }
                if !selection.isEmpty { compose(target: .selection(review.selected), comments: selection, group: true) }
            }
        }
        .padding(.top, noteFocused ? 0 : 4)
        .padding(.bottom, folded && !noteFocused ? 15 : 0)
        .foregroundStyle(paint.ink)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background {
            let fill = shape.fill(paint.surface)
                .shadow(color: .black.opacity(0.13), radius: 12, y: 3)
                .overlay { shape.strokeBorder(Color.gray.opacity(0.15)).allowsHitTesting(false) }
            if folded { fill.ignoresSafeArea(.container, edges: .bottom) } else { fill }
        }
        .overlay(alignment: .topTrailing) {
            if let inspector, let detail {
                Color.clear.contentShape(Rectangle()).onTapGesture { self.inspector = nil }
                    .accessibilityHidden(true)
                inspectorBody(inspector, row: detail)
                    .padding(.top, folded ? 51 : 47)
                    .padding(.trailing, 12)
            }
        }
        .onGeometryChange(for: ComposeSpace.self) { ComposeSpace($0.size) } action: { space = $0 }
        .onChange(of: review.detail) { _, _ in
            noteFocused = false
            inspector = nil
            headingFocused = true
        }
        .onChange(of: noteFocused) { _, focused in onNoteFocus(focused) }
        .onChange(of: review.showsDone) { _, _ in selecting = false }
        .onAppear { selecting = !review.selected.isEmpty }
        .onChange(of: inspector) { previous, current in
            onInspector(current != nil)
            if current != nil { inspectorFocus = .contents }
            else if detail != nil, let previous { inspectorFocus = previous == .actions ? .actions : .identity }
        }
        .onChange(of: dismissInspector) { _, _ in inspector = nil }
        .onDisappear { onNoteFocus(false); onInspector(false) }
        .modifier(OCArtifactBackLayer(layer: .visitor, dismiss: close))
        .modifier(OCArtifactBackLayer(layer: .visitorDetail, active: detail != nil, dismiss: { review.showList() }))
        .modifier(OCArtifactBackLayer(layer: .visitorInspector, active: inspector != nil, dismiss: { inspector = nil }))
        .ocOnEscape {
            if inspector != nil { inspector = nil }
            else if detail != nil { review.showList() } else { close() }
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            if folded {
                Capsule().fill(paint.muted.opacity(0.55)).frame(width: 38, height: 4)
                    .padding(.vertical, 3).accessibilityHidden(true)
            }
            HStack(spacing: 2) {
                if detail != nil {
                    Button { review.showList() } label: { Label("Comments", systemImage: "chevron.left") }
                        .font(.subheadline).buttonStyle(.plain).foregroundStyle(paint.brand).ocTarget()
                        .accessibilityFocused($headingFocused)
                    Spacer(minLength: 0)
                    Button { noteFocused = false; inspector = .actions } label: { Image(systemName: "ellipsis").ocTarget() }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Comment actions")
                        .accessibilityIdentifier("artifacts.visitor-comments.actions")
                        .accessibilityFocused($inspectorFocus, equals: .actions)
                } else {
                    Text(selecting ? "\(selection.count) selected" : "Visitor comments")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($headingFocused)
                        .padding(.leading, 5)
                    Spacer(minLength: 0)
                    if !tab.isEmpty {
                        Button(selecting ? "Cancel" : "Select") {
                            if selecting { review.clearSelection() }
                            selecting.toggle()
                        }.buttonStyle(.plain).foregroundStyle(paint.brand).ocTarget().disabled(busy)
                    }
                }
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .background(paint.subtle, in: .circle).ocTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close visitor comments")
                .accessibilityIdentifier("artifacts.visitor-comments.close")
            }
            .padding(.leading, 12).padding(.trailing, 6)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
            if folded && value.translation.height > 50 && !sending { close() }
        })
    }

    private func inspectorBody(_ inspector: Inspector, row: OCVisitorReviewRow) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch inspector {
            case .actions:
                if row.pinLocated && !row.pinMissing {
                    inspectorAction("Show pin", icon: "mappin") { showPin(row) }
                }
                if row.canSetState && !row.unavailable {
                    inspectorAction(row.done ? "Reopen" : "Mark as done", icon: row.done ? "arrow.uturn.backward" : "checkmark") {
                        setDone(row)
                    }.disabled(busy || !available)
                }
                inspectorAction("Select more", icon: "checkmark.square") { selecting = true; review.includeDetail() }
                    .disabled(busy)
                    .accessibilityIdentifier("artifacts.visitor-comments.select-more")
            case .identity:
                Text(verbatim: row.author).font(.headline).padding(.horizontal, 12).padding(.top, 8)
                Text("Anyone with the public link can enter a name. This name hasn’t been verified.")
                    .font(.footnote).foregroundStyle(paint.muted).padding(.horizontal, 12).padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
                inspectorAction("Close", icon: "xmark") {}.accessibilityLabel("Close details")
            }
        }
        .padding(5).frame(idealWidth: 220, maxWidth: 270)
        .background(paint.surface, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(paint.hair).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.15), radius: 12, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityFocused($inspectorFocus, equals: .contents)
        .accessibilityAction(named: Text("Close menu")) { self.inspector = nil }
    }

    private func inspectorAction(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            inspector = nil
            action()
        } label: {
            Label(title, systemImage: icon)
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(OCDockButton())
    }

    private var refreshNotice: some View {
        HStack(spacing: 8) {
            Text("Couldn’t refresh this comment").foregroundStyle(paint.warn)
            Spacer(minLength: 0)
            Button(loading ? "Refreshing comment…" : "Try again", action: retry)
                .buttonStyle(.plain).foregroundStyle(paint.brand).ocTarget().disabled(busy || loading)
        }
        .font(.footnote).padding(.horizontal, 14)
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
                .buttonStyle(.plain).foregroundStyle(paint.brand).ocTarget().disabled(busy || failed || loading)
        }
    }

    private func listRow(_ row: OCVisitorReviewRow) -> some View {
        let checked = review.selected.contains(row.id)
        return Button {
            if selecting { review.toggle(row.id) } else { open(row) }
        } label: {
            HStack(spacing: 10) {
                if selecting {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 23)).foregroundStyle(checked ? paint.brand : paint.muted)
                        .accessibilityHidden(true)
                }
                numberBadge(row)
                VStack(alignment: .leading, spacing: 4) {
                    byline(row, showIdentity: false)
                    Text(verbatim: row.comment.text).font(.subheadline).lineLimit(2)
                    if row.earlier { earlierVersion(row) }
                    else if row.unavailable {
                        Text("Couldn’t refresh this comment").font(.caption).foregroundStyle(paint.warn)
                    } else if row.pinMissing {
                        Text("Pin location unavailable").font(.caption).foregroundStyle(paint.muted)
                    }
                    if !(review.notes[row.id] ?? "").isEmpty {
                        Text("Your note added").font(.caption).foregroundStyle(paint.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if !selecting {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(paint.muted).accessibilityHidden(true)
                }
            }
            .padding(.vertical, 11).padding(.leading, 16).padding(.trailing, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .overlay(alignment: .top) {
                Rectangle().fill(paint.hair).frame(height: 1).padding(.horizontal, 16).allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain).disabled(selecting && busy)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("artifacts.visitor-comments.comment.\(row.number)")
    }

    private func detailBody(_ row: OCVisitorReviewRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                numberBadge(row)
                byline(row, showIdentity: true)
            }
            if let email = row.verifiedEmail {
                Text("\(email) · Email verified").font(.caption).foregroundStyle(paint.muted)
            }
            if row.earlier { earlierVersion(row) }
            else if row.pinMissing {
                Text("Pinned on the shared page. Location unavailable.").font(.footnote).foregroundStyle(paint.muted)
            }
            Text(verbatim: row.comment.text).textSelection(.enabled).padding(.top, 1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func byline(_ row: OCVisitorReviewRow, showIdentity: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: row.author).font(.subheadline.weight(.semibold))
            if row.verifiedEmail != nil {
                Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(paint.ok)
                    .accessibilityLabel("Email verified")
            } else if showIdentity {
                Button { noteFocused = false; inspector = .identity } label: {
                    Image(systemName: "info.circle").foregroundStyle(paint.muted).frame(width: 28, height: 26)
                        .contentShape(Rectangle().inset(by: -8))
                }.buttonStyle(.plain)
                    .accessibilityLabel("Public link · Name unverified")
                    .accessibilityIdentifier("artifacts.visitor-comments.identity")
                    .accessibilityFocused($inspectorFocus, equals: .identity)
            }
            Spacer(minLength: 3)
            if let date = row.comment.date {
                Text(date, style: .time).font(.caption).foregroundStyle(paint.muted).fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func numberBadge(_ row: OCVisitorReviewRow) -> some View {
        Text(row.number, format: .number).font(.caption.weight(.semibold))
            .frame(minWidth: 23, minHeight: 23)
            .foregroundStyle(paint.primaryInk).background(Color.ocMark(scheme), in: .circle)
            .accessibilityLabel("Comment \(row.number)")
    }

    @ViewBuilder private func earlierVersion(_ row: OCVisitorReviewRow) -> some View {
        Group {
            if let version = row.comment.version { Text("Earlier version (v\(version, format: .number))") }
            else { Text("Earlier version") }
        }.font(.caption).foregroundStyle(paint.warn)
    }

    private func compose(target: OCVisitorReview.NoteTarget, comments: [OCVisitorReviewRow], group: Bool) -> some View {
        let draft = review.dictation(for: target)
        let note = Binding { review.note(target) } set: { review.editNote($0, in: target) }
        let incomplete = group ? comments.first(where: { review.blocksGroupSend($0.id) }) : nil
        let room = composeRoom.map(ComposeSpace.init) ?? space
        let compact = room != .regular && !typeSize.isAccessibilitySize
        // Keep the same text field alive when the software keyboard changes the
        // available space. The selection list and both actions stay reachable.
        let controls = compact && room == .shortAndWide
            ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        let hint: LocalizedStringKey = group ? "Add a note for this selection…" : "Add a note for chat…"
        return VStack(spacing: compact ? 4 : 8) {
            controls {
                HStack(spacing: 4) {
                    TextField(hint, text: note, prompt: Text(hint).foregroundStyle(paint.muted), axis: .vertical)
                        .focused($noteFocused)
                        .textFieldStyle(.plain).lineLimit(1...(compact ? 2 : 3)).padding(compact ? 8 : 12)
                        .frame(minHeight: 44)
                        .disabled(busy)
                        .accessibilityLabel("Owner note")
                        .accessibilityIdentifier("artifacts.visitor-comments.note")
                    if let directory {
                        OCArtifactMicrophone(workspace: workspace, directory: directory, draft: draft,
                                             destination: review.dictationDestination(target, dictation: draft),
                                             enabled: !busy && available, cancellingCommitOnLeave: true,
                                             isCurrent: { review.noteTarget == target },
                                             retain: { [weak review, dictationKey] in review?.retainDictation(dictationKey) },
                                             settled: { [weak review, dictationKey] in review?.releaseDictation(dictationKey) })
                    }
                }
                .background(paint.subtle, in: .rect(cornerRadius: 15))
                Button {
                    guard incomplete == nil, !draft.blocksAction, review.noteTarget == target else { return }
                    if draft.recording.busy {
                        draft.commit.afterDictation(.send, using: draft.recording) {
                            if review.noteTarget == target { send(comments, group) }
                        }
                    } else { send(comments, group) }
                } label: {
                    Group {
                        if sending { ProgressView().tint(paint.primaryInk) }
                        else { Text(comments.count > 1 ? "Send \(comments.count) comments to chat" : "Send to chat") }
                    }
                    .font(.body.weight(.semibold)).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity).ocTarget()
                    .background(paint.primary, in: .capsule)
                    .foregroundStyle(paint.primaryInk)
                }
                .buttonStyle(OCDockButton())
                .disabled(busy || !available || draft.blocksAction || incomplete != nil || comments.contains(where: \.unavailable))
                .accessibilityIdentifier("artifacts.visitor-comments.send")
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
                    .buttonStyle(.plain).font(.caption).foregroundStyle(paint.brand)
            } else if comments.contains(where: \.unavailable) {
                Text(group ? "Refresh the selected comments before sending." : "Refresh this comment before sending.")
                    .font(.caption2).foregroundStyle(paint.warn).multilineTextAlignment(.center)
            } else {
                Text("Chat will suggest changes, not edit the page.")
                    .font(.caption2).foregroundStyle(paint.muted).multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, compact ? 10 : 14).padding(.top, compact ? 6 : 11).padding(.bottom, compact ? 7 : 12)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) { Rectangle().fill(paint.hair).frame(height: 1).allowsHitTesting(false) }
        .layoutPriority(1)
        .id(target)
    }
}


/// The comment inspector uses the same warm accents as its pins, regardless of the page's own paper.
struct OCVisitorCardPaint {
    let dark: Bool

    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    private func tone(_ light: UInt32, _ darkValue: UInt32) -> Color { Color(duetHex: dark ? darkValue : light) }

    var surface: Color { tone(0xFFFFFF, 0x1E1E1E) }
    var subtle: Color { tone(0xECEAE3, 0x282828) }
    var hair: Color { tone(0xE2DFD7, 0x393939) }
    var ink: Color { tone(0x1A1A18, 0xF3F3F1) }
    var muted: Color { tone(0x605E58, 0xBDBBB6) }
    var brand: Color { tone(0x9E472A, 0xF2A78D) }
    var warn: Color { tone(0x80500D, 0xF8BC60) }
    var ok: Color { tone(0x24623B, 0x65D99B) }
    var primary: Color { tone(0x141413, 0xF3F3F1) }
    var primaryInk: Color { tone(0xFFFFFF, 0x111111) }
}
