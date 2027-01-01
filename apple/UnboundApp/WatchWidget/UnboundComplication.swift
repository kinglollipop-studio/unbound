import SwiftUI
import WidgetKit

@main
struct UnboundWatchWidgets: WidgetBundle {
    var body: some Widget {
        UnboundComplication()
        UnboundComplication(liveVoice: true)
    }
}

/// Choose whether the watch face opens the app or goes straight to Live voice.
struct UnboundComplication: Widget {
    var liveVoice = false

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: liveVoice ? "unbound.live-voice" : "unbound", provider: Provider()) { _ in
            ZStack {
                AccessoryWidgetBackground()
                WatchMarkFrame()
                    .padding(8)
                    .padding(.bottom, liveVoice ? 4 : 0)
                    .widgetAccentable()
                if liveVoice {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(.trailing, 9)
                        .padding(.bottom, 5)
                        .accessibilityHidden(true)
                }
            }
            .containerBackground(.clear, for: .widget)
            .accessibilityLabel(liveVoice ? "Start Unbound live voice" : "Open Unbound")
            .widgetURL(liveVoice ? OCWatchVoiceLaunch.widgetURL : nil)
        }
        .configurationDisplayName(liveVoice ? "Live voice" : "Unbound")
        .description(liveVoice ? "Start a live voice call in Unbound." : "Opens Unbound.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner])
    }

    struct Entry: TimelineEntry { let date = Date.now }

    struct Provider: TimelineProvider {
        func placeholder(in context: Context) -> Entry { Entry() }
        func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry()) }
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
            completion(Timeline(entries: [Entry()], policy: .never))
        }
    }
}
