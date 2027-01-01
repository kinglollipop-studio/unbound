import SwiftUI

/// Tasks or the plan they belong to, in the header of the task panel.
struct OCPlanSwitch: View {
    @Binding var plan: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var place

    var body: some View {
        HStack(spacing: 0) {
            side("Tasks", plan: false)
            side("Plan", plan: true)
        }
        .padding(3)
        .background(palette.nightInk ? palette.subtle : palette.hover.opacity(0.7), in: Capsule())
        .ocIconSize()
        .accessibilityElement(children: .contain)
    }

    private func side(_ title: LocalizedStringKey, plan side: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) { plan = side }
        } label: {
            Text(title).font(.callout.weight(.semibold))
                .foregroundStyle(plan == side ? palette.ink : palette.muted)
                .padding(.horizontal, 20)
                .frame(minHeight: 40)
                .background {
                    if plan == side {
                        Capsule().fill(palette.nightInk ? palette.border : palette.surface)
                            .matchedGeometryEffect(id: "side", in: place)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(plan == side ? .isSelected : [])
        .accessibilityIdentifier(side ? "tasks.plan" : "tasks.list")
    }
}

/// The colors of one piece of work.
struct OCPlanColors {
    let fill: Color
    let line: Color

    init(_ name: String, palette: DuetPalette) {
        fill = palette.channelFill(name, dark: palette.nightInk)
        line = palette.channelTint(name)
    }
}

/// The whole project at a glance: where it is going, what is open and what is finished.
struct OCPlanOverview: View {
    let plan: OCPlan
    let frames: OCRowFrames
    /// Whether the panel can show this task.
    let hasTask: (String) -> Bool
    let onLedger: (OCPlan.Ledger) -> Void
    let onTask: (String) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var goal: Int?
    @State private var showsArchive = false

    private var headline: OCPlan.Goal? { plan.goals.first { $0.long && !$0.reached } ?? plan.goals.first(where: \.long) }

    var body: some View {
        let tints = plan.tints
        let headline = self.headline
        let goals = plan.goals.filter { $0.id != headline?.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if plan.isEmpty { empty }
                if let headline {
                    Text(verbatim: headline.title).font(.title.weight(.bold)).tracking(-0.4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8).padding(.bottom, goals.isEmpty ? 4 : 12)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(goals) { item in
                    if item.id != goals.first?.id { line }
                    goalRow(item, place: goals.firstIndex { $0.id == item.id } ?? 0)
                }
                if !plan.ledgers.isEmpty {
                    title(goal == nil ? "Open work" : "What leads there")
                    if let goal, !plan.ledgers.contains(where: { $0.goals.contains(goal) }) {
                        Text("No open work leads there yet.").font(.callout).foregroundStyle(palette.muted)
                            .padding(.bottom, 12)
                    }
                    VStack(spacing: 12) {
                        ForEach(plan.ledgers) { ledger in
                            Button { onLedger(ledger) } label: {
                                OCPlanCard(ledger: ledger, colors: .init(tints[ledger.id] ?? "gray", palette: palette))
                                    .ocGrows("plan." + ledger.id, in: frames)
                            }
                            .buttonStyle(OCPlanPress())
                            .opacity(goal.map { ledger.goals.contains($0) } ?? true ? 1 : 0.32)
                            .accessibilityHint("Show its path")
                            .accessibilityIdentifier("plan.work." + ledger.id)
                        }
                    }
                }
                if !plan.asks.isEmpty {
                    title("Small things")
                    ForEach(plan.asks) { ask in
                        if ask.id != plan.asks.first?.id { line }
                        askRow(ask)
                    }
                }
                if !plan.archive.isEmpty { archive }
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(.horizontal, 18).padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("plan.overview")
    }

    private var line: some View { Rectangle().fill(palette.border).frame(height: 0.75).accessibilityHidden(true) }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title3.weight(.semibold)).padding(.top, 26).padding(.bottom, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No plan yet").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text("Ask for something bigger in the chat. Its goals, milestones and decisions show up here.")
                .foregroundStyle(palette.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 20)
    }

    private func goalRow(_ item: OCPlan.Goal, place: Int) -> some View {
        let progress = plan.progress(of: item)
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { goal = goal == item.id ? nil : item.id }
        } label: {
            HStack(spacing: 14) {
                OCPlanRing(progress: progress, color: palette.channelTint(OCPlan.goalTint(place)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: item.title).font(.body.weight(.semibold))
                    if item.reached { Text("Reached").font(.subheadline).foregroundStyle(palette.muted) }
                    else if let due = item.due {
                        Text("By \(OCPlan.short(due))").font(.subheadline).foregroundStyle(palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if goal == item.id {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 8).frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
        .accessibilityHint("Show what leads there")
        .accessibilityAddTraits(goal == item.id ? .isSelected : [])
        .accessibilityIdentifier("plan.goal.\(item.id)")
    }

    private func askRow(_ ask: OCPlan.Ask) -> some View {
        let state: OCPlan.Step.State = switch ask.state {
        case .working: .working
        case .owner: .owner
        case .open: .open
        case .parked: .waiting
        }
        return OCPlanRow(title: ask.title, note: ask.state == .owner ? ask.reason : nil, side: ask.label, state: state,
                         color: palette.muted, open: opener(ask.sessionID))
    }

    private func opener(_ id: String?) -> (() -> Void)? {
        guard let id, hasTask(id) else { return nil }
        return { onTask(id) }
    }

    @ViewBuilder private var archive: some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) { showsArchive.toggle() }
        } label: {
            HStack(spacing: 8) {
                Text("Archive").font(.title3.weight(.semibold))
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
                    .rotationEffect(.degrees(showsArchive ? 90 : 0)).accessibilityHidden(true)
                Spacer(minLength: 8)
                Text(plan.archived, format: .number).foregroundStyle(palette.muted)
            }
            .frame(minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 18)
        .accessibilityValue(showsArchive ? Text("Open") : Text("Closed"))
        .accessibilityIdentifier("plan.archive")
        if showsArchive {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(plan.archive) { item in
                    if item.id != plan.archive.first?.id { line }
                    OCPlanRow(title: item.title, note: item.outcome, side: item.dropped ? String(localized: "Dropped") : nil,
                              state: item.dropped ? nil : .done, color: palette.muted, open: nil)
                }
                if plan.archived > plan.archive.count {
                    Text("The newest \(plan.archive.count) of \(plan.archived)").font(.subheadline)
                        .foregroundStyle(palette.muted).padding(.top, 10)
                }
            }
        }
    }
}

private struct OCPlanPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
    }
}

private struct OCPlanRing: View {
    let progress: Double
    let color: Color
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        ZStack {
            Circle().stroke(palette.border, lineWidth: 4)
            Circle().trim(from: 0, to: drawn ? progress : 0)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(progress > 0 ? 1 : 0)
            if progress >= 1 { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(color) }
        }
        .frame(width: 30, height: 30).padding(2)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: drawn)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: progress)
        .onAppear { drawn = true }
        .accessibilityHidden(true)
    }
}

/// One piece of open work, with its path from the first milestone to the last.
private struct OCPlanCard: View {
    let ledger: OCPlan.Ledger
    let colors: OCPlanColors
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stops = ledger.stops
        let heading = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(alignment: .leading, spacing: 10) {
            heading {
                Text(verbatim: ledger.title).font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let due = ledger.due { Text(verbatim: OCPlan.short(due)).font(.subheadline.weight(.semibold)) }
            }
            if stops.count > 1 { OCPlanTrail(stops: stops.map(\.state), colors: colors).frame(height: 60) }
            next.font(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.leading)
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 20).padding(.vertical, 17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.fill, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityValue(stops.isEmpty ? Text(verbatim: "")
                            : Text("\(stops.count { $0.state == .done }) of \(stops.count) milestones done"))
    }

    @ViewBuilder private var next: some View {
        switch ledger.next {
        case .owner(let title):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().fill(palette.accent).frame(width: 9, height: 9).accessibilityHidden(true)
                Text("Waits for you: \(title)").fontWeight(.semibold)
            }
        case .now(let title): Text("\(Text("Now:").fontWeight(.semibold)) \(title)")
        case .next(let title): Text("\(Text("Next:").fontWeight(.semibold)) \(title)")
        case .done: Text("Everything is done").fontWeight(.semibold)
        }
    }
}

/// A curve through points, drawn sideways or down.
struct OCPlanCurve: Shape {
    /// Sideways, x is a share of the width and y of the height.
    let points: [CGPoint]

    func path(in rect: CGRect) -> Path {
        Path { path in
            var last: CGPoint?
            for point in points {
                let to = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
                if let last {
                    let middle = (last.x + to.x) / 2
                    path.addCurve(to: to, control1: .init(x: middle, y: last.y), control2: .init(x: middle, y: to.y))
                } else { path.move(to: to) }
                last = to
            }
        }
    }

    /// Stops alternate between the lower and the upper line.
    static func stops(_ count: Int) -> [CGPoint] {
        (0..<count).map { CGPoint(x: count < 2 ? 0 : Double($0) / Double(count - 1), y: $0.isMultiple(of: 2) ? 1 : 0) }
    }
}

private struct OCPlanTrail: View {
    let stops: [OCPlan.Milestone.State]
    let colors: OCPlanColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        let points = OCPlanCurve.stops(stops.count)
        let size: CGFloat = stops.count > 9 ? 13 : 20
        // The way that is behind: up to what is under way, or to the last finished stop.
        let reached = stops.lastIndex { $0 != .ahead } ?? 0
        ZStack {
            OCPlanCurve(points: points)
                .stroke(colors.line.opacity(0.75), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [0.1, 9]))
            if reached > 0 {
                OCPlanCurve(points: Array(points.prefix(reached + 1)))
                    .trim(from: 0, to: drawn ? 1 : 0)
                    .stroke(colors.line, style: StrokeStyle(lineWidth: 5, lineCap: .round))
            }
            GeometryReader { area in
                ForEach(stops.indices, id: \.self) { index in
                    OCPlanStop(state: stops[index], size: size, line: colors.line, hole: colors.fill)
                        .position(x: points[index].x * area.size.width, y: points[index].y * area.size.height)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 16)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.8).delay(0.1), value: drawn)
        .onAppear { drawn = true }
        .accessibilityHidden(true)
    }
}

private struct OCPlanStop: View {
    let state: OCPlan.Milestone.State
    let size: CGFloat
    let line: Color
    let hole: Color

    var body: some View {
        switch state {
        case .done:
            Circle().fill(line).frame(width: size, height: size)
                .overlay { Image(systemName: "checkmark").font(.system(size: size * 0.5, weight: .heavy)).foregroundStyle(hole) }
        case .now:
            Circle().fill(hole).strokeBorder(line, lineWidth: size * 0.18).frame(width: size * 1.4, height: size * 1.4)
                .overlay { Circle().fill(line).frame(width: size * 0.56, height: size * 0.56) }
        case .ahead:
            Circle().fill(hole).strokeBorder(line, lineWidth: size * 0.14).frame(width: size * 0.82, height: size * 0.82)
        }
    }
}

/// A step, a small ask or something finished.
private struct OCPlanRow: View {
    let title: String
    let note: String?
    let side: String?
    /// Nil for what was dropped.
    let state: OCPlan.Step.State?
    let color: Color
    let open: (() -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let open {
            Button(action: open) { row }.buttonStyle(.plain).accessibilityHint("Show the task")
        } else {
            row.accessibilityElement(children: .combine)
        }
    }

    private var row: some View {
        let large = typeSize.isAccessibilitySize
        return HStack(alignment: .firstTextBaseline, spacing: large ? 8 : 12) {
            // The largest text needs the room more than its symbol does.
            icon.dynamicTypeSize(...DynamicTypeSize.accessibility1).frame(width: large ? 28 : 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                if let note { Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted) }
                if let side, large { sideText(side) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let side, !large { sideText(side) }
            if open != nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 11).frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    private func sideText(_ text: String) -> some View {
        Text(verbatim: text).font(.subheadline).foregroundStyle(palette.muted)
    }

    @ViewBuilder private var icon: some View {
        switch state {
        case .done: Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(color)
        case .working: Image(systemName: "circle.dotted").foregroundStyle(color)
        case .owner: Image(systemName: "circle.fill").font(.system(size: 10)).foregroundStyle(palette.accent)
        case .waiting: Image(systemName: "clock").foregroundStyle(color)
        case .open: Image(systemName: "circle").foregroundStyle(color)
        case nil: Image(systemName: "minus").foregroundStyle(color)
        }
    }
}

/// The path of one piece of work, from its first milestone to its last.
struct OCPlanPath: View {
    let ledger: OCPlan.Ledger
    let colors: OCPlanColors
    let hasTask: (String) -> Bool
    let onBack: () -> Void
    let onTask: (String) -> Void
    let onTalk: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var opened: Set<Int>
    @State private var drawn = false
    /// How far down a milestone its stop sits, beside the first line of its name.
    @ScaledMetric(relativeTo: .headline) private var stopY = 26.0

    init(ledger: OCPlan.Ledger, colors: OCPlanColors, hasTask: @escaping (String) -> Bool, onBack: @escaping () -> Void,
         onTask: @escaping (String) -> Void, onTalk: @escaping () -> Void) {
        self.ledger = ledger
        self.colors = colors
        self.hasTask = hasTask
        self.onBack = onBack
        self.onTask = onTask
        self.onTalk = onTalk
        _opened = State(initialValue: ledger.stops.firstIndex { $0.state != .done }.map { [$0] } ?? [])
    }

    var body: some View {
        let stops = ledger.stops
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(stops.indices, id: \.self) { stop($0, of: stops) }
                    if !ledger.loose.isEmpty {
                        if !stops.isEmpty { title("After that") }
                        steps(ledger.loose)
                    }
                    if !ledger.decisions.isEmpty { notes("Decided", ledger.decisions) }
                    if !ledger.risks.isEmpty { notes("Worth watching", ledger.risks) }
                    Button(action: onTalk) {
                        Text("Talk about this plan").font(.body.weight(.semibold))
                            .foregroundStyle(palette.primaryButtonForeground)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(palette.primaryButtonBackground, in: Capsule()).contentShape(Capsule())
                    }
                    .buttonStyle(OCPlanPress())
                    .padding(.top, 26)
                    .accessibilityIdentifier("plan.talk")
                }
                .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 28)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(palette.background)
        .overlay(alignment: .topLeading) {
            Button(action: onBack) {
                Image(systemName: "chevron.left").font(.body.weight(.semibold)).ocIconSize()
                    .frame(width: 44, height: 44).background(palette.surface, in: Circle())
                    .overlay { Circle().strokeBorder(palette.border, lineWidth: 0.75) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 12).padding(.top, 10)
            .accessibilityLabel("Back to the plan")
            .accessibilityIdentifier("plan.back")
        }
        .onAppear { drawn = true }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan.page")
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: ledger.title).font(.title.weight(.bold)).tracking(-0.4).accessibilityAddTraits(.isHeader)
            if let goal = ledger.goal { Text(verbatim: goal).opacity(0.86) }
            if let due = ledger.due { Text("By \(OCPlan.short(due))").font(.subheadline.weight(.semibold)).padding(.top, 2) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20).padding(.top, 70).padding(.bottom, 20)
        .frame(maxWidth: 780, alignment: .leading)
        .frame(maxWidth: .infinity)
        // The color goes on above the page while it is pulled down.
        // Beside the clock of an iPhone Duo it goes on to the edge of the screen.
        .background { colors.fill.padding(.top, -600).ignoresSafeArea(.container, edges: .trailing) }
    }

    private func opener(_ id: String?) -> (() -> Void)? {
        guard let id, hasTask(id) else { return nil }
        return { onTask(id) }
    }

    /// The largest text needs the room more than the path does.
    private var large: Bool { typeSize.isAccessibilitySize }
    private var indent: CGFloat { large ? 48 : 70 }
    private func x(_ index: Int) -> CGFloat { index.isMultiple(of: 2) ? large ? 12 : 18 : large ? 26 : 42 }

    private func stop(_ index: Int, of stops: [OCPlan.Milestone]) -> some View {
        let milestone = stops[index]
        let isOpen = opened.contains(index)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    if isOpen { opened.remove(index) } else { opened.insert(index) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: milestone.title ?? "")
                            .font(milestone.state == .now ? .title3.weight(.semibold) : .headline)
                        Text(verbatim: milestone.note).font(.subheadline).foregroundStyle(palette.muted)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !milestone.steps.isEmpty {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                            .rotationEffect(.degrees(isOpen ? 90 : 0)).accessibilityHidden(true)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.vertical, 13)
                .frame(minHeight: 76, alignment: .top)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(milestone.steps.isEmpty)
            .accessibilityValue(milestone.steps.isEmpty ? Text(verbatim: "") : isOpen ? Text("Open") : Text("Closed"))
            .accessibilityIdentifier("plan.milestone.\(index)")
            if isOpen, !milestone.steps.isEmpty { steps(milestone.steps).padding(.leading, large ? -indent : 0).padding(.bottom, 14) }
        }
        .padding(.leading, indent)
        .background(alignment: .topLeading) {
            if index + 1 < stops.count {
                let walked = milestone.state == .done && stops[index + 1].state != .ahead
                let part = OCPlanSegment(from: x(index), to: x(index + 1), top: stopY)
                Group {
                    if walked {
                        part.trim(from: 0, to: drawn ? 1 : 0)
                            .stroke(colors.line, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                            .animation(reduceMotion ? nil : .linear(duration: 0.22).delay(0.1 + 0.22 * Double(min(index, 5))), value: drawn)
                    } else {
                        part.stroke(colors.line.opacity(0.6), style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.1, 11]))
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topLeading) {
            OCPlanStop(state: milestone.state, size: 24, line: colors.line, hole: palette.background)
                .frame(width: 40, height: 40)
                .offset(x: x(index) - 20, y: stopY - 20)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func steps(_ steps: [OCPlan.Step]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                if index > 0 { Rectangle().fill(palette.border).frame(height: 0.75).accessibilityHidden(true) }
                OCPlanRow(title: step.title, note: step.note, side: nil, state: step.state, color: colors.line,
                          open: opener(step.sessionID))
            }
        }
        .padding(.horizontal, large ? 10 : 14).padding(.vertical, 3)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(palette.border, lineWidth: 0.75) }
    }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title3.weight(.semibold)).padding(.top, 26).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func notes(_ heading: LocalizedStringKey, _ items: [OCPlan.Decision]) -> some View {
        title(heading)
        ForEach(items.indices, id: \.self) { index in
            if index > 0 { Rectangle().fill(palette.border).frame(height: 0.75).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: items[index].title).fontWeight(.semibold)
                if let detail = items[index].detail { Text(verbatim: detail).font(.callout).foregroundStyle(palette.muted) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 11)
            .accessibilityElement(children: .combine)
        }
    }
}

/// From one milestone's stop to the next one's, which sits at the same height in the row below.
private struct OCPlanSegment: Shape {
    let from: CGFloat
    let to: CGFloat
    let top: CGFloat

    func path(in rect: CGRect) -> Path {
        Path { path in
            let end = rect.height + top, middle = (top + end) / 2
            path.move(to: .init(x: from, y: top))
            path.addCurve(to: .init(x: to, y: end), control1: .init(x: from, y: middle), control2: .init(x: to, y: middle))
        }
    }
}
