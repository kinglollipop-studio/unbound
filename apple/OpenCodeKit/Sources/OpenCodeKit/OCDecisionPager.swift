import SwiftUI

/// The delayed advance belongs to a tap on the current card.
struct OCDecisionPick {
    var pending: UUID?

    mutating func take(_ id: UUID) -> Bool {
        guard pending == id else { return false }
        pending = nil
        return true
    }
}

extension EnvironmentValues {
    /// The full reader for cards outside the transcript, such as the Needs You pop-up.
    @Entry var ocDecisionApp: OpenCodeApplication?
}

/// The questions of one request, one card at a time, with a look at all answers before they are sent.
struct OCDecisionPager: View {
    let form: OCFormData
    @Binding var answers: OCFormAnswers
    /// The question on screen. One past the last is the look at all answers.
    @Binding var page: Int
    let pictures: OCDecisionPictures?
    var asking: String?
    /// Something else about where the questions come from.
    var note: String?
    var problem: String?
    let busy: Bool
    /// What closes a single question without an answer.
    var close: LocalizedStringKey = "Skip"
    let editing: FocusState<String?>.Binding
    var questionDraft: OCQuestionAnswerDraft? = nil
    var microphone: ((OCFormField) -> OCQuestionMicrophone?)? = nil
    let send: () -> Void
    let skip: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.ocRowTitle) private var row
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.ocDecisionSelection) private var cardSelection
    @Environment(\.ocOpenedParts) private var parts
    @Environment(\.ocArtifactDelivery) private var delivery
    @Environment(\.ocDecisionApp) private var app
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var previewArea = OCDecisionPreviewArea()
    #endif
    @State private var forward = true
    /// The look at all answers sent the person back to one question.
    @State private var returns = false
    /// Questions that were active when Review sent the person back, so a newly revealed one is visited.
    @State private var reviewKnown: Set<String> = []
    @State private var showsError = false
    @State private var pendingPick = OCDecisionPick()
    @State private var localSelection = OCDecisionSelection()
    @State private var enlarged: Enlargement?
    @State private var browsing: OCDecisionPictures.Source?
    @State private var lastPicked: String?
    @AccessibilityFocusState private var heading: Bool

    private struct Enlargement: Identifiable {
        var label: String?
        let picture: OCDecisionPictures.Picture
        var artifact: OCArtifactItem?
        let id: OCDecisionPictures.Source
    }

    private var settling: Bool { pendingPick.pending != nil }
    private var selection: OCDecisionSelection { cardSelection ?? localSelection }
    private var blocksCommit: Bool { questionDraft?.blocksCommit == true }
    private var finishingCommit: OCQuestionAnswerDraft.Commit? { questionDraft?.finishingCommit }
    private var dictating: Bool { questionDraft?.dictation.busy == true }
    private var sendTitle: LocalizedStringKey { questionDraft?.hasIncompleteDictation == true ? "Send as is" : "Send" }

    var body: some View {
        let eval = form.evaluate(answers), questions = form.questions(in: eval)
        let several = questions.count > 1, place = min(page, several ? questions.count : 0)
        let reviews = several && place == questions.count
        let left = questions.count - place
        let pick = enabled ? pendingPick.pending : nil
        #if os(iOS)
        let pagesSwipe = several && !busy && !settling && !selection.isActive && finishingCommit == nil
        let canGoNext = pagesSwipe && !reviews
        let canGoBack = pagesSwipe && place > 0
        #endif
        VStack(alignment: .leading, spacing: 6) {
            formHeading
            Group {
                if reviews {
                    review(questions, eval: eval)
                } else if questions.indices.contains(place) {
                    question(questions[place], eval: eval)
                }
            }
            .id(reviews ? "review" : questions.indices.contains(place) ? questions[place].id : "none")
            .ocCoversQuestionEditors(enlarged != nil)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .offset(x: forward ? 70 : -70).combined(with: .opacity), removal: .identity))
            .disabled(busy || settling || finishingCommit != nil)
            if let problem { warning(problem) }
            if questions.indices.contains(place) || reviews {
                buttons(questions, place: place, eval: eval)
                    .padding(.top, reviews ? 6 : 0)
                    .disabled(busy || settling || finishingCommit != nil || selection.isActive)
            }
        }
        .foregroundStyle(palette.ink)
        .environment(\.ocDecisionSelection, selection)
        .modifier(OCDecisionPile(behind: several && !reviews ? min(2, left) : 0))
        #if os(iOS)
        .gesture(OCCardSwipe(canGoNext: canGoNext, canGoBack: canGoBack, excluding: previewArea, ended: { going in
            if going, canGoNext { move(to: place + 1) } else if !going, canGoBack { move(to: place - 1) }
        }))
        .ocYieldsChatSwipe { direction in
            selection.isActive || (direction == .tasks ? canGoNext : canGoBack)
        }
        #endif
        .task(id: pick) {
            if let pick { await finishPick(pick, place: place, count: questions.count) }
        }
        .onChange(of: enabled) { _, enabled in
            if !enabled { pendingPick.pending = nil }
        }
        .onDisappear { pendingPick.pending = nil }
        #if os(iOS)
        .fullScreenCover(item: $enlarged, content: large)
        #else
        .sheet(item: $enlarged) { large($0).frame(width: 560, height: 620) }
        #endif
    }

    // MARK: Moving

    private func move(to next: Int) {
        editing.wrappedValue = nil
        browsing = nil
        lastPicked = nil
        showsError = false
        returns = false
        reviewKnown = []
        forward = next > page
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { page = next }
        // VoiceOver starts at the new question instead of the button that was pressed.
        heading = true
    }

    private func returnToReview(known: Set<String>) {
        reviewKnown = known
        returns = true
    }

    private func goOn(from place: Int, of count: Int) {
        if returns {
            let latest = form.evaluate(answers)
            let active = form.questions(in: latest)
            let answered = Set(active.filter { latest.hasInput(for: $0, values: answers) }.map(\.key))
            if let next = Self.revealedPage(active: active, known: reviewKnown, answered: answered) {
                reviewKnown.insert(active[next].key)
                questionDraft?.keepPage(next)
                editing.wrappedValue = nil
                browsing = nil
                lastPicked = nil
                showsError = false
                forward = next > page
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { page = next }
                heading = true
                return
            }
        }
        let next = returns ? count : place + 1
        questionDraft?.keepPage(next)
        move(to: next)
    }

    /// The first unanswered question that became active after Review sent the person back to edit.
    static func revealedPage(active: [OCFormField], known: Set<String>, answered: Set<String> = []) -> Int? {
        active.firstIndex { !known.contains($0.key) && !answered.contains($0.key) }
    }

    private func next(from place: Int, field: OCFormField) {
        let waitingForWords = dictating
        let advance = {
            let latest = form.evaluate(answers), questions = form.questions(in: latest)
            guard questions.indices.contains(place), questions[place].id == field.id else { return }
            let hasInput = latest.hasInput(for: field, values: answers)
            // An empty answer can still come later. A wrong one stays on its page.
            guard !(waitingForWords && !hasInput && field.type != "external"),
                  !hasInput || latest.errors[field.key] == nil else {
                showsError = true
                return
            }
            goOn(from: place, of: questions.count)
        }
        if waitingForWords { questionDraft?.afterDictation(.next) { advance() } }
        else { advance() }
    }

    private func finishPick(_ id: UUID, place: Int, count: Int) async {
        guard (try? await Task.sleep(for: .milliseconds(420))) != nil,
              !Task.isCancelled, pendingPick.take(id), !selection.isActive else { return }
        let active = form.questions(in: form.evaluate(answers))
        if active.count > 1 { goOn(from: place, of: active.count) }
        else if active.count == 1 { send() }
    }

    private func pick(_ change: () -> Void) {
        guard !settling, !busy, !selection.isActive else { return }
        editing.wrappedValue = nil
        change()
        OCTap.light()
        pendingPick.pending = UUID()
    }

    // MARK: One question

    @ViewBuilder private var formHeading: some View {
        if let title = form.heading(above: row) {
            OCDecisionText(title).font(.headline).padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        }
    }

    private func question(_ field: OCFormField, eval: OCFormEval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                let title = form.headline(for: field)
                if title != row, title != form.heading(above: row) { headline(title) }
                ForEach(form.notes(for: field), id: \.self) { text in
                    OCDecisionText(text).font(.subheadline).foregroundStyle(palette.muted)
                }
                if let asking { Text("Asked by \(asking)").font(.subheadline).foregroundStyle(palette.muted) }
                if let note { OCDecisionText(note).font(.subheadline).foregroundStyle(palette.muted) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4).padding(.bottom, 4)
            let problem = answers.customMultiLimit(field) ?? (showsError ? eval.errors[field.key] ?? "There’s no answer yet." : nil)
            control(field, needsAttention: problem != nil)
            if let problem { warning(problem) }
        }
    }

    private func headline(_ text: String) -> some View {
        OCDecisionText(text).font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($heading)
            .accessibilityIdentifier("opencode.form.title")
    }

    @ViewBuilder private func control(_ field: OCFormField, needsAttention: Bool) -> some View {
        switch field.type {
        case "string" where !field.options.isEmpty: choices(field, several: false, needsAttention: needsAttention)
        case "multiselect": choices(field, several: true, needsAttention: needsAttention)
        case "string": freeInput(field, needsAttention: needsAttention)
        case "number", "integer": textInput(field, needsAttention: needsAttention)
        case "boolean":
            ForEach([true, false], id: \.self) { value in
                OCChoiceRow(title: value ? String(localized: "Yes") : String(localized: "No"), mark: .round,
                            selected: answers.bools[field.key] == value) { pick { answers.bools[field.key] = value } }
            }
        case "external": if let url = field.url { external(url) }
        default: Text("This question can’t be answered here yet.").font(.subheadline).foregroundStyle(palette.muted)
        }
    }

    @ViewBuilder private func choices(_ field: OCFormField, several: Bool, needsAttention: Bool) -> some View {
        let own = answers.usingCustom.contains(field.key)
        let chosen = several ? answers.multi[field.key] ?? [] : own ? [] : [answers.strings[field.key]].compactMap { $0 }
        if let pictures, !field.pictureChoices.isEmpty {
            OCDecisionPreviewContent(pictures: pictures, options: field.options) { previews, loaded in
                let loading = loaded == nil && !previews.sources.isEmpty
                let loaded = loaded ?? [:]
                let direct = previews.sources.filter { parts?.openArtifact != nil && $0.artifactReader != nil }
                let sources = Set(loaded.keys).union(direct)
                let entry = previews.shown(selected: chosen, picked: lastPicked, browsed: browsing, loaded: sources)
                let gallery = previews.browseable(loaded: sources)
                #if os(iOS)
                let wide = widthClass == .regular
                #else
                let wide = true
                #endif
                OCDecisionChoiceStack(showsPreview: loading || entry != nil, wide: wide) {
                    ZStack {
                        if let entry {
                            previewButton(entry, gallery: gallery, loaded: loaded)
                        } else if loading {
                            palette.subtle.overlay { ProgressView().controlSize(.small) }
                                .clipShape(.rect(cornerRadius: 14))
                                .accessibilityLabel("Loading preview")
                        }
                    }
                    choiceRows(field, several: several, needsAttention: needsAttention, own: own, chosen: chosen,
                               stays: previews.sources.count > 1)
                }
            }
        } else {
            choiceRows(field, several: several, needsAttention: needsAttention, own: own, chosen: chosen)
        }
    }

    private func choiceRows(_ field: OCFormField, several: Bool, needsAttention: Bool, own: Bool, chosen: [String],
                            stays: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(field.options) { option in
                OCChoiceRow(title: option.label, detail: option.description, recommended: option.isRecommended,
                            reason: option.reason, mark: several ? .square : .round, selected: chosen.contains(option.value),
                            canChoose: !blocksEdit(for: field) && (!several || answers.canToggleMulti(option.value, in: field))) {
                    choose(option, in: field, several: several, stays: stays)
                }
            }
            if several {
                // Answers that came with the form without being one of its choices.
                ForEach(chosen.filter { value in !field.options.contains { $0.value == value } }, id: \.self) { value in
                    OCChoiceRow(title: value, mark: .square, selected: true) {
                        if !blocksEdit(for: field) { answers.toggleMulti(value, in: field) }
                    }
                        .disabled(blocksEdit(for: field))
                }
                if let hint = field.itemsHint {
                    Text(hint).font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 4)
                }
            }
            if field.custom {
                if own {
                    if several {
                        customChoices(field, needsAttention: needsAttention)
                    } else if OCFormDate(field.format) != nil {
                        freeInput(field, needsAttention: needsAttention)
                    } else {
                        ownAnswer(text(of: field), field: field, needsAttention: needsAttention)
                    }
                } else {
                    Button { write(in: field, several: several) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "pencil").accessibilityHidden(true)
                            Text("Something else")
                            Spacer(minLength: 0)
                        }
                        .font(.callout).foregroundStyle(palette.muted)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(selection.isActive)
                    .accessibilityHint("Opens a field for your own answer")
                    .accessibilityIdentifier("opencode.form.own")
                }
            }
        }
    }

    private func previewButton(_ entry: OCDecisionPreviewSet.Entry, gallery: [OCDecisionPreviewSet.Entry],
                               loaded: [OCDecisionPictures.Source: OCDecisionPictures.Preview]) -> some View {
        let picture = loaded[entry.source]
        let current = gallery.firstIndex { $0.source == entry.source }
        return OCDecisionPreviewButton(picture: picture?.picture, label: entry.label, position: current.map { $0 + 1 },
                                       count: gallery.count, canOpenWithoutPicture: entry.source.artifactReader != nil && parts?.openArtifact != nil) {
            guard !selection.isActive else { return }
            if let link = entry.source.artifactReader, parts?.openArtifact?(link, entry.label, delivery) == true { return }
            guard let picture else { return }
            enlarged = Enlargement(label: entry.label, picture: picture.picture, artifact: picture.artifact, id: entry.source)
        } step: { delta in
            guard gallery.count > 1, !selection.isActive else { return }
            let index = current ?? (delta > 0 ? -1 : 0)
            browsing = gallery[(index + delta + gallery.count) % gallery.count].source
        }
        .disabled(selection.isActive)
        #if os(iOS)
        .background { if gallery.count > 1 { OCDecisionPreviewMarker(area: previewArea) } }
        #endif
    }

    @ViewBuilder private func customChoices(_ field: OCFormField, needsAttention: Bool) -> some View {
        let draft = Binding<String>(get: { answers.multiDraft[field.key] ?? "" }, set: {
            if !selection.isActive { answers.multiDraft[field.key] = $0 }
        })
                ownAnswer(draft, field: field, needsAttention: needsAttention)
            .onSubmit { addCustomMulti(field) }
        navButton("Add") { addCustomMulti(field) }
            .disabled(selection.isActive || blocksEdit(for: field) || !answers.canAddCustomMulti(field))
    }

    private func blocksEdit(for field: OCFormField) -> Bool { questionDraft?.blocksEdit(for: field) == true }

    private func addCustomMulti(_ field: OCFormField) {
        guard !selection.isActive, !blocksEdit(for: field) else { return }
        answers.addCustomMulti(field)
    }

    private func choose(_ option: OCFormOption, in field: OCFormField, several: Bool, stays: Bool) {
        guard !blocksEdit(for: field), !selection.isActive, !busy, !settling else { return }
        browsing = nil
        lastPicked = option.value
        guard several else {
            let select = {
                answers.usingCustom.remove(field.key)
                answers.strings[field.key] = option.value
            }
            if stays {
                editing.wrappedValue = nil
                select()
                OCTap.light()
            } else {
                pick(select)
            }
            return
        }
        answers.toggleMulti(option.value, in: field)
    }

    private func write(in field: OCFormField, several: Bool) {
        guard !selection.isActive, !blocksEdit(for: field) else { return }
        browsing = nil
        lastPicked = nil
        if !several { answers.strings[field.key] = nil }
        answers.usingCustom.insert(field.key)
        if OCFormDate(field.format) == nil { editing.wrappedValue = field.key }
    }

    private func text(of field: OCFormField) -> Binding<String> {
        Binding(get: { answers.strings[field.key] ?? "" }, set: { setText($0, in: field) })
    }

    private func setText(_ text: String?, in field: OCFormField) {
        guard !selection.isActive else { return }
        answers.strings[field.key] = text
    }

    private func ownAnswer(_ text: Binding<String>, field: OCFormField, needsAttention: Bool) -> some View {
        answerEditor(field) {
            TextField("Your own answer", text: text, prompt: Text("Your own answer").foregroundStyle(palette.muted), axis: .vertical)
                .lineLimit(2...10)
                .ocShiftReturn()
                .ocField(needsAttention: needsAttention)
                .focused(editing, equals: field.key)
                .accessibilityIdentifier("opencode.form.text")
        }
    }

    @ViewBuilder private func freeInput(_ field: OCFormField, needsAttention: Bool) -> some View {
        if let format = OCFormDate(field.format) {
            let text = answers.strings[field.key] ?? ""
            if let day = format.date(text) {
                HStack(spacing: 8) {
                    DatePicker(field.title, selection: Binding(get: { day }, set: { setText(format.text($0), in: field) }),
                               displayedComponents: format == .day ? .date : [.date, .hourAndMinute])
                        .labelsHidden()
                    Spacer(minLength: 0)
                    if !field.required {
                        Button("Clear") { setText(nil, in: field) }
                            .buttonStyle(.plain).font(.subheadline).foregroundStyle(palette.muted)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                }
                .disabled(selection.isActive)
            } else if text.isEmpty {
                OCCardButton(format == .day ? "Choose a date" : "Choose a date and time") {
                    setText(format.text(.now), in: field)
                }
                .disabled(selection.isActive)
                .accessibilityIdentifier("opencode.form.date")
            } else {
                textInput(field, needsAttention: needsAttention)
            }
        } else {
            textInput(field, needsAttention: needsAttention)
        }
    }

    @ViewBuilder private func textInput(_ field: OCFormField, needsAttention: Bool) -> some View {
        // At large text one line shows only a few letters of a hint or an answer.
        let wraps = field.multiline || (field.type == "string" && typeSize.isAccessibilitySize)
        let input = TextField(field.title, text: text(of: field), prompt: Text(verbatim: field.prompt).foregroundStyle(palette.muted),
                              axis: wraps ? .vertical : .horizontal)
            .lineLimit(field.multiline ? 2...10 : wraps ? 1...10 : 1...1)
            .ocShiftReturn(field.multiline)
            .ocField(needsAttention: needsAttention)
            .focused(editing, equals: field.key)
            .accessibilityLabel(form.headline(for: field))
            .accessibilityIdentifier("opencode.form.text")
        answerEditor(field) {
            #if os(iOS)
            input
                .keyboardType(field.keyboardType)
                .textInputAutocapitalization(field.multiline ? .sentences : .never)
                .autocorrectionDisabled(!field.multiline)
            #else
            input.autocorrectionDisabled(!field.multiline)
            #endif
        }
    }

    @ViewBuilder private func answerEditor<Editor: View>(_ field: OCFormField, @ViewBuilder editor: () -> Editor) -> some View {
        if let microphone, questionDraft?.destination(for: field) != nil {
            HStack(spacing: 4) {
                editor().ocShowsNewestWords(of: questionDraft?.dictation)
                if let button = microphone(field) { button }
            }
            .disabled(selection.isActive)
        } else {
            editor().disabled(selection.isActive)
        }
    }

    @ViewBuilder private func external(_ rawURL: String) -> some View {
        if let url = OCFormData.safeExternalURL(rawURL) {
            Link(destination: url) {
                Label(url.host ?? url.absoluteString, systemImage: "arrow.up.right.square")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityHint("Opens in your browser")
            .accessibilityAction(named: Text("Copy Link")) { copyOCTranscriptText(url.absoluteString) }
            .contextMenu {
                Button("Copy Link") { copyOCTranscriptText(url.absoluteString) }
            }
        } else {
            OCDecisionText(rawURL, verbatim: true).font(.footnote).foregroundStyle(palette.muted)
        }
    }

    private func warning(_ text: String) -> some View {
        Label { OCDecisionText(text) } icon: { Image(systemName: "exclamationmark.circle") }
            .font(.subheadline).foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    // MARK: All answers

    private func review(_ questions: [OCFormField], eval: OCFormEval) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            headline(String(localized: "Ready to send?")).padding(.horizontal, 4).padding(.bottom, 6)
            ForEach(Array(questions.enumerated()), id: \.element.id) { index, field in
                OCAnswerRow(name: field.title, answer: field.displayAnswer(eval.answers[field.key]),
                            preview: OCAnswerRow.preview(field, eval.answers[field.key]), pictures: pictures,
                            isQuestion: field.type != "external", problem: eval.errors[field.key]) {
                    let known = Set(questions.map(\.key))
                    move(to: index)
                    returnToReview(known: known)
                }
                .accessibilityIdentifier("opencode.form.review.\(index)")
            }
            if !eval.errors.isEmpty {
                // A required answer can be missing for good.
                Button("Skip all questions") { if !selection.isActive { skip() } }
                    .disabled(blocksCommit || selection.isActive)
                    .buttonStyle(.plain).font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    .accessibilityIdentifier("opencode.form.cancel")
            }
        }
    }

    // MARK: The row that stays in its place

    @ViewBuilder private func buttons(_ questions: [OCFormField], place: Int, eval: OCFormEval) -> some View {
        if questions.count > 1 {
            let reviews = place == questions.count
            // Large text needs the whole width for the two buttons.
            if typeSize.isAccessibilitySize { position(questions, place: place, eval: eval).frame(maxWidth: .infinity) }
            HStack(spacing: 8) {
                navButton("Back") { move(to: place - 1) }
                    .opacity(place > 0 ? 1 : 0).disabled(place == 0).accessibilityHidden(place == 0)
                    .accessibilityIdentifier("opencode.form.back")
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize {
                    position(questions, place: place, eval: eval)
                    Spacer(minLength: 0)
                }
                if reviews {
                    navButton(sendTitle, filled: true, waiting: finishingCommit == .send, action: send)
                        .disabled(!dictating && (!eval.errors.isEmpty || (questionDraft?.hasIncompleteDictation == true && !eval.hasValidAnswers)))
                        .accessibilityIdentifier("opencode.form.submit")
                } else {
                    let field = questions[place], hasInput = eval.hasInput(for: field, values: answers)
                    navButton(dictating || hasInput || field.type == "external" ? "Next" : "Skip",
                              filled: dictating || hasInput, waiting: finishingCommit == .next) {
                        next(from: place, field: field)
                    }
                    .accessibilityHint(dictating ? "Finishes dictation, then continues." : "")
                    .accessibilityIdentifier("opencode.form.next")
                }
            }
        } else if let field = questions.first {
            let own = answers.usingCustom.contains(field.key) && !field.options.isEmpty
            let answered = eval.hasValidAnswers
            let taps = field.type == "boolean" || (field.type == "string" && !field.options.isEmpty && !own)
            HStack(spacing: 8) {
                if own {
                    navButton("Back") {
                        guard !blocksEdit(for: field) else { return }
                        editing.wrappedValue = nil
                        answers.usingCustom.remove(field.key)
                        answers.multiDraft[field.key] = nil
                        if field.type == "string" { answers.strings[field.key] = nil }
                    }
                    .disabled(blocksEdit(for: field))
                    .accessibilityIdentifier("opencode.form.back")
                } else {
                    navButton(close, action: skip)
                        .disabled(blocksCommit)
                        .accessibilityHint("Goes on without an answer")
                        .accessibilityIdentifier("opencode.form.cancel")
                }
                Spacer(minLength: 0)
                // A tap on a choice sends it. Everything else needs a button, and so does an answer that is already there.
                if !taps || answered {
                    navButton(field.type == "external" ? "Done" : sendTitle, filled: true, waiting: finishingCommit == .send) {
                        guard dictating || eval.errors[field.key] == nil else { return showsError = true }
                        send()
                    }
                    .disabled(!dictating && field.type != "external" && !answered && !eval.hasInput(for: field, values: answers))
                    .accessibilityHint(dictating ? "Finishes dictation, then sends." : "")
                    .accessibilityIdentifier("opencode.form.submit")
                }
            }
        }
    }

    private func position(_ questions: [OCFormField], place: Int, eval: OCFormEval) -> some View {
        VStack(spacing: 0) {
            if questions.count <= 6, !typeSize.isAccessibilitySize {
                HStack(spacing: 0) {
                    ForEach(Array(questions.enumerated()), id: \.element.id) { index, field in
                        let answered = eval.answers[field.key] != nil
                        Button {
                            guard index != place else { return }
                            let back = place == questions.count
                            let known = Set(questions.map(\.key))
                            move(to: index)
                            if back { returnToReview(known: known) }
                        } label: {
                            Capsule().fill(index == place ? palette.ink : answered ? palette.muted : palette.border)
                                .frame(width: index == place ? 22 : 18, height: 4)
                                .frame(width: 26, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Question \(index + 1): \(field.title)")
                        .accessibilityValue(answered ? "Answered" : "Open")
                        .accessibilityAddTraits(index == place ? .isSelected : [])
                    }
                }
            }
            Group {
                if place == questions.count {
                    let answered = questions.count { eval.answers[$0.key] != nil }
                    Text("\(answered) of \(questions.count) answered")
                } else {
                    Text("\(place + 1) of \(questions.count)")
                }
            }
            .font(.footnote).monospacedDigit().foregroundStyle(palette.muted)
            .accessibilityIdentifier("opencode.form.position")
        }
    }

    private func navButton(_ title: LocalizedStringKey, filled: Bool = false, waiting: Bool = false,
                           action: @escaping () -> Void) -> some View {
        OCNavButton(title: title, filled: filled, busy: waiting || (busy && filled),
                    progressLabel: waiting && finishingCommit == .next ? "Finishing dictation" : "Sending", action: action)
    }

    @ViewBuilder private func large(_ enlargement: Enlargement) -> some View {
        if let item = enlargement.artifact, let app, let workspace = app.workspace,
           workspace.api.scopeID == pictures?.api.scopeID {
            OCDecisionArtifactView(app: app, workspace: workspace, item: item) { enlarged = nil }
        } else {
            OCLargeChoice(label: enlargement.label, picture: enlargement.picture) { enlarged = nil }
        }
    }
}

/// The decision's own opening: separate from any reader in the window, with its
/// own reading, back stack and visitor review, and nothing registered globally.
private struct OCDecisionArtifactView: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let item: OCArtifactItem
    let close: () -> Void
    @State private var opening: OCArtifactWindowPresentation
    @Environment(\.ocWindowRoom) private var room

    init(app: OpenCodeApplication, workspace: OCWorkspace, item: OCArtifactItem,
         close: @escaping () -> Void) {
        self.app = app
        self.workspace = workspace
        self.item = item
        self.close = close
        _opening = State(initialValue: OCArtifactWindowPresentation(item: .artifact(item),
                                                                    originID: workspace.activeID))
    }

    var body: some View {
        OCOpenedArtifact(app: app, workspace: workspace, opening: opening, item: item,
                         pane: OCArtifactPane(showEmbeddedConversation: showConversation, close: dismiss))
            .environment(\.ocArtifactReading, opening.reading)
            .environment(\.ocArtifactBack, opening.back)
            .ocOnEscape {
                if let layer = opening.back.top { opening.back.perform(ifTop: layer) }
                else { dismiss() }
            }
            .onDisappear { opening.finish() }
    }

    private func showConversation() {
        guard !opening.finished, app.workspace === workspace else { return }
        app.showPreparedConversation(in: room)
    }

    private func dismiss() {
        guard !opening.finished else { return }
        opening.finish()
        close()
    }
}

/// A button in the bottom row of a decision.
struct OCNavButton: View {
    let title: LocalizedStringKey
    var filled = false
    var busy = false
    var progressLabel: LocalizedStringKey = "Sending"
    let action: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small).accessibilityLabel(Text(progressLabel)) }
                Text(title).lineLimit(1)
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(filled && !off ? palette.primaryButtonForeground : palette.muted)
            .padding(.horizontal, 16)
            #if os(iOS)
            .frame(minWidth: 76, minHeight: 46)
            #else
            .frame(minWidth: 72, minHeight: 34)
            #endif
            .background(!filled ? .clear : off ? palette.ink.opacity(0.08) : palette.primaryButtonBackground, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(OCReadableButtonStyle())
    }

    private var off: Bool { !enabled && !busy }
}

/// One way to answer: its name, what it leads to, and why it is recommended.
struct OCChoiceRow: View {
    enum Mark { case none, round, square }

    let title: String
    var detail: String?
    var verbatimDetail = false
    var recommended = false
    var reason: String?
    let mark: Mark
    var selected = false
    var busy = false
    var canChoose = true
    let action: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.ocOpenedParts) private var parts

    /// On the dark card the usual quiet fill can hardly be seen, and every choice has to read as a button of its own.
    private var fill: Color { scheme == .dark ? palette.ink.opacity(0.09) : palette.subtle }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                OCDecisionText(title).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
                if recommended {
                    Text("Recommended").font(.subheadline.weight(.semibold)).foregroundStyle(palette.accentInk)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                if let detail, !detail.isEmpty {
                    OCDecisionText(detail, verbatim: verbatimDetail).font(.subheadline).foregroundStyle(palette.muted)
                }
                if recommended, let reason {
                    OCDecisionText(reason).font(.footnote).foregroundStyle(palette.muted)
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel("Sending").allowsHitTesting(false)
            } else if mark != .none {
                OCChoiceMark(selected: selected, square: mark == .square).allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        #if os(iOS)
        .frame(minHeight: 56)
        #else
        .frame(minHeight: 44)
        #endif
        .modifier(OCDecisionTextAction(label: OCDecisionText.choiceLabel(title, detail: detail, verbatimDetail: verbatimDetail,
                                                                        artifacts: parts != nil),
                                       selected: selected, fill: selected ? palette.surface : fill,
                                       cornerRadius: 18, action: canChoose ? action : nil))
        .overlay(shape.strokeBorder(selected ? palette.ink : .clear, lineWidth: 1.5).allowsHitTesting(false))
    }
}

private struct OCChoiceMark: View {
    let selected: Bool
    let square: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: square ? 8 : 12, style: .continuous)
        shape.fill(selected ? palette.ink : .clear)
            .overlay(shape.strokeBorder(selected ? palette.ink : palette.muted.opacity(0.55), lineWidth: 1.7))
            .overlay {
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(palette.background)
                    .scaleEffect(selected ? 1 : 0.4).opacity(selected ? 1 : 0)
            }
            .frame(width: 24, height: 24)
            .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.4), value: selected)
            .accessibilityHidden(true)
    }
}

/// A question's short name with what was answered, and the way back to it.
struct OCAnswerRow: View {
    let name: String
    let answer: String?
    var preview: String?
    var pictures: OCDecisionPictures?
    var isQuestion = true
    var problem: String?
    let change: (() -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The picture of the one choice that was taken.
    static func preview(_ field: OCFormField, _ answer: OCValue?) -> String? {
        guard let value = answer?.string else { return nil }
        return field.options.first { $0.value == value }?.preview
    }

    var body: some View {
        HStack(spacing: 12) {
            if let preview, let pictures {
                OCChoicePicture(preview: preview, name: name, pictures: pictures)
                    .frame(width: 34, height: 44).clipShape(.rect(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 1) {
                OCDecisionText(name).font(.subheadline).foregroundStyle(palette.muted)
                if isQuestion {
                    OCDecisionText(answer ?? String(localized: "Skipped"), verbatim: true).font(.callout.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                        .foregroundStyle(answer == nil ? palette.accentInk : palette.ink)
                }
                if let problem { OCDecisionText(problem).font(.subheadline).foregroundStyle(palette.warn) }
                if typeSize.isAccessibilitySize { way }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize { way }
        }
        .padding(.horizontal, 4).padding(.vertical, 8)
        .frame(minHeight: 56)
        .modifier(OCDecisionTextAction(label: [name, answer, problem].compactMap { $0 }.joined(separator: ", "), action: change))
    }

    @ViewBuilder private var way: some View {
        if change != nil {
            Text(!isQuestion ? "Open" : answer == nil ? "Answer" : "Change").font(.subheadline).foregroundStyle(palette.muted)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// The card of a decision, with the ones that still come as a pile behind it. Unfolded in a list, it has no frame.
struct OCDecisionPile: ViewModifier {
    let behind: Int
    @Environment(\.ocRowTitle) private var row
    @Environment(\.duetPalette) private var palette

    @ViewBuilder func body(content: Content) -> some View {
        if row != nil {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            content
                .padding(.horizontal, 12).padding(.top, 18).padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipShape(shape)
                .duetCard(cornerRadius: 26)
                .background {
                    ForEach(Array((0..<behind).reversed()), id: \.self) { index in
                        shape.fill(palette.surface).overlay(shape.strokeBorder(palette.border, lineWidth: 1))
                            .padding(.horizontal, CGFloat(index + 1) * 14)
                            .offset(y: CGFloat(index + 1) * 7)
                    }
                    .accessibilityHidden(true)
                }
                .padding(.bottom, CGFloat(behind) * 7)
        }
    }
}

#if os(iOS)
/// A preview owns the swipe that began in it, even in an offset hosting view.
@MainActor
final class OCDecisionPreviewArea {
    weak var view: UIView?

    func contains(_ pan: OCWindowPan) -> Bool {
        guard let view, let window = view.window, window === pan.view?.window else { return false }
        return view.bounds.contains(view.convert(pan.origin, from: window))
    }
}

struct OCDecisionPreviewMarker: UIViewRepresentable {
    let area: OCDecisionPreviewArea

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { area.view = view }
}

/// Goes from card to card, unless a control such as a text selection already owns the touch.
struct OCCardSwipe: UIGestureRecognizerRepresentable {
    let canGoNext: Bool
    let canGoBack: Bool
    var excluding: OCDecisionPreviewArea? = nil
    var within: OCDecisionPreviewArea? = nil
    /// Decks that follow the touch also own the bounce at the first and last card.
    var track: ((OCSuggestionDrag) -> Void)? = nil
    /// True for the next card.
    var ended: (Bool) -> Void = { _ in }

    // The button shouldn't win once the touch becomes a page swipe. This pan
    // is disabled altogether while a text selection owns the card.
    private final class Pan: OCWindowPan {
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var canGoNext = false
        var canGoBack = false
        fileprivate var excluding: OCDecisionPreviewArea?
        fileprivate var within: OCDecisionPreviewArea?
        fileprivate var tracksDrag = false

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? OCWindowPan else { return false }
            guard excluding?.contains(pan) != true, within?.contains(pan) != false else { return false }
            let distance = pan.displacement
            if tracksDrag { return OCSuggestionPaging.begins(x: distance.x, y: distance.y, startX: pan.origin.x) }
            guard !OCDrawerEdge.reservesSwipe(startX: pan.origin.x, displacementX: distance.x) else { return false }
            return abs(distance.x) > 1.8 * abs(distance.y) && (distance.x < 0 ? canGoNext : canGoBack)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = Pan()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        updateUIGestureRecognizer(pan, context: context)
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canGoNext = canGoNext
        context.coordinator.canGoBack = canGoBack
        context.coordinator.excluding = excluding
        context.coordinator.within = within
        context.coordinator.tracksDrag = track != nil
        let enabled = canGoNext || canGoBack
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard let pan = pan as? OCWindowPan else { return }
        if let track {
            switch pan.state {
            case .began, .changed: track(.moved(pan.displacement.x))
            case .ended: track(.ended(pan.displacement.x, velocity: pan.velocity(in: nil).x))
            case .cancelled, .failed: track(.cancelled)
            default: break
            }
            return
        }
        guard pan.state == .ended else { return }
        let going = pan.displacement.x + pan.velocity(in: nil).x * 0.15
        if abs(going) > 55 { ended(going < 0) }
    }
}

private extension OCFormField {
    var keyboardType: UIKeyboardType {
        if type == "number" || type == "integer" { return .numbersAndPunctuation }
        switch format {
        case "email": return .emailAddress
        case "uri": return .URL
        default: return .default
        }
    }
}
#endif
