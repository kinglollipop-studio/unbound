import AppIntents
import SwiftUI
import WidgetKit

@main
struct UnboundHomeWidgets: WidgetBundle {
    var body: some Widget {
        LauncherWidget()
        NeedsYouWidget()
        ActivityWidget()
    }
}

private enum HomeKind: Int {
    case launcher, needs, activity
    var action: OCHomeWidgetRoute.Action {
        switch self {
        case .launcher: .launcher
        case .needs: .needs
        case .activity: .activity
        }
    }
    var title: LocalizedStringResource {
        switch self {
        case .launcher: "Launcher"
        case .needs: "Needs you"
        case .activity: "Activity"
        }
    }
    var description: LocalizedStringResource {
        switch self {
        case .launcher: "Open your favorite project, write a message, or start live voice."
        case .needs: "A snapshot of questions and approvals waiting for you."
        case .activity: "A snapshot of running tasks across projects."
        }
    }
    func count(in snapshot: OCHomeWidgetSnapshot?) -> OCHomeWidgetSnapshot.Count? {
        switch self {
        case .launcher: nil
        case .needs: snapshot?.needs
        case .activity: snapshot?.activity
        }
    }
}

private struct HomeEntry: TimelineEntry {
    let date: Date
    let revision: UUID?
    var label: String? = nil
    var count: OCHomeWidgetSnapshot.Count? = nil
}

private struct HomeProvider: TimelineProvider {
    let kind: HomeKind

    func placeholder(in context: Context) -> HomeEntry { sample() }

    func getSnapshot(in context: Context, completion: @escaping (HomeEntry) -> Void) {
        completion(context.isPreview ? sample() : entry(OCHomeWidgetSnapshot.read(), at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HomeEntry>) -> Void) {
        let now = Date.now
        let snapshot = OCHomeWidgetSnapshot.read()
        let first = entry(snapshot, at: now)
        var entries = [first]
        if let count = first.count, count.current(at: now) != nil {
            entries.append(entry(snapshot, at: count.expiresAt))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func entry(_ snapshot: OCHomeWidgetSnapshot?, at date: Date) -> HomeEntry {
        HomeEntry(date: date, revision: snapshot?.revision, label: snapshot?.project, count: kind.count(in: snapshot))
    }

    private func sample() -> HomeEntry {
        let date = Date.now
        return HomeEntry(date: date, revision: nil, label: kind == .launcher ? "Favorite project" : nil,
                         count: kind == .launcher ? nil : .init(value: kind == .needs ? 2 : 3, verifiedAt: date))
    }
}

private struct LauncherWidget: Widget {
    var body: some WidgetConfiguration { HomeKind.launcher.configuration }
}

private struct NeedsYouWidget: Widget {
    var body: some WidgetConfiguration { HomeKind.needs.configuration }
}

private struct ActivityWidget: Widget {
    var body: some WidgetConfiguration { HomeKind.activity.configuration }
}

private extension HomeKind {
    @MainActor var configuration: some WidgetConfiguration {
        StaticConfiguration(kind: OCHomeWidgetSnapshot.kinds[rawValue], provider: HomeProvider(kind: self)) { entry in
            HomeWidgetBody(type: self, entry: entry)
        }
        .configurationDisplayName(title)
        .description(Text(description))
        .supportedFamilies(self == .launcher ? [.systemMedium] : [.systemSmall])
    }
}

private struct HomeWidgetBody: View {
    let type: HomeKind
    let entry: HomeEntry
    @Environment(\.colorScheme) private var scheme

    private var ink: Color { Color(light: 0x282120, dark: 0xfbf5ec, scheme: scheme) }
    private var muted: Color { Color(light: 0x665b54, dark: 0xd3c3b6, scheme: scheme) }
    private var tile: Color { Color(light: 0xf0e6db, dark: 0x3c3431, scheme: scheme) }
    private var voice: Color { Color(light: 0x27211f, dark: 0xefe4d8, scheme: scheme) }

    private func url(_ action: OCHomeWidgetRoute.Action) -> URL {
        OCHomeWidgetRoute(action: action, revision: entry.revision).url
    }

    var body: some View {
        Group {
            if type == .launcher { launcher }
            else { summary }
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(for: .widget) { Color(light: 0xfcf9f3, dark: 0x272324, scheme: scheme) }
        .widgetURL(type == .launcher ? projectURL(.project) : OCHomeWidgetRoute(action: type.action).url)
    }

    private func projectURL(_ action: OCHomeWidgetRoute.Action) -> URL {
        entry.label != nil && entry.revision != nil ? url(action) : OCHomeWidgetRoute(action: .launcher).url
    }

    private var launcher: some View {
        VStack(spacing: 10) {
            Link(destination: projectURL(.project)) {
                HStack(spacing: 8) {
                    UnboundSignature(size: 25, ink: ink, spark: Color(light: 0xc35233, dark: 0xff9273, scheme: scheme))
                        .accessibilityHidden(true)
                    if let label = entry.label {
                        Text(verbatim: label).privacySensitive()
                    } else {
                        Text("Favorite project")
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                }
                .font(.headline).lineLimit(1)
                .padding(.horizontal, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            HStack(spacing: 8) {
                Link(destination: projectURL(.message)) {
                    Label("Message", systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity)
                        .modifier(Pill(fill: tile))
                }
                Link(destination: projectURL(.dictation)) {
                    Image(systemName: "mic")
                        .frame(width: 44)
                        .modifier(Pill(fill: tile))
                }
                .accessibilityLabel("Open dictation in chat")
                Button(intent: StartUnboundVoice()) {
                    Image(systemName: "waveform")
                        .frame(width: 44)
                        .modifier(Pill(fill: voice))
                        .foregroundStyle(Color(light: 0xfbf5ec, dark: 0x282120, scheme: scheme))
                }
                .accessibilityLabel("Start live voice")
            }
            .buttonStyle(.plain)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label {
                Text(type.title).font(.subheadline.weight(.semibold))
            } icon: {
                Image(systemName: type == .needs ? "diamond.fill" : "circle.inset.filled")
                    .foregroundStyle(type == .needs
                                     ? Color(light: 0xd15434, dark: 0xff9576, scheme: scheme)
                                     : Color(light: 0x247355, dark: 0x90c9a7, scheme: scheme))
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            if let count = entry.count, let value = count.current(at: entry.date) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(value.formatted()).font(.system(size: 38, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    if type == .needs {
                        Text(value == 1 ? "request" : "requests")
                    } else {
                        Text(value == 1 ? "task running" : "tasks running")
                    }
                }
                .privacySensitive()
                Text("As of \(count.verifiedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(muted).privacySensitive()
            } else {
                Text("Open to check").font(.title3.weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct Pill: ViewModifier {
    let fill: Color
    func body(content: Content) -> some View {
        content.font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
            .frame(minHeight: 44)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
    }
}

private extension Color {
    init(light: UInt32, dark: UInt32, scheme: ColorScheme) {
        let hex = scheme == .dark ? dark : light
        self.init(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}
