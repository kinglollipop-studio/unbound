import SwiftUI
import WidgetKit

struct UnboundVoiceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UnboundLiveVoice", provider: VoiceShortcutTimeline()) { _ in
            VoiceShortcutButton()
        }
        .configurationDisplayName("Live voice")
        .description("Start a live voice call in Unbound.")
        .supportedFamilies([.systemSmall, .accessoryCircular])
        .contentMarginsDisabled()
    }
}

private struct VoiceShortcutTimeline: TimelineProvider {
    struct Entry: TimelineEntry { let date: Date }
    func placeholder(in context: Context) -> Entry { .init(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

private struct VoiceShortcutButton: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }

    var body: some View {
        Button(intent: StartUnboundVoice()) {
            Group {
                if family == .accessoryCircular {
                    ZStack {
                        AccessoryWidgetBackground()
                        UnboundSignature(size: 42, ink: .primary, spark: .primary)
                    }
                } else {
                    VStack(spacing: 9) {
                        UnboundSignature(size: 52, ink: dark ? .black : .white,
                                         spark: Color(red: 0.973, green: 0.447, blue: 0.278))
                            .frame(width: 70, height: 70)
                            .background(dark ? Color(red: 0.953, green: 0.953, blue: 0.945)
                                             : Color(red: 0.078, green: 0.078, blue: 0.075), in: .circle)
                            .widgetAccentable()
                            .accessibilityHidden(true)
                        Text("Live voice").font(.headline)
                            .minimumScaleFactor(0.78)
                    }
                    .padding(8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Start Unbound live voice")
        .containerBackground(for: .widget) {
            if family != .accessoryCircular {
                dark ? Color(white: 0.118) : Color(red: 0.988, green: 0.976, blue: 0.953)
            }
        }
    }
}
