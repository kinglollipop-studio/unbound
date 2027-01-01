import AppIntents
import Foundation
import SwiftUI
import WidgetKit

@main
struct UnboundLive: WidgetBundle {
    var body: some Widget {
        MicrophoneActivity()
        #if UNBOUND_VOICE_WIDGET
        UnboundVoiceWidget()
        #endif
    }
}

struct MicrophoneActivity: Widget {
    private static func link(for id: String) -> URL? {
        var url = URLComponents()
        url.scheme = "unbound"
        url.host = "microphone"
        url.queryItems = [.init(name: "activity", value: id)]
        return url.url
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MicrophoneAttributes.self) { context in
            MicrophoneCard(state: context.state, since: context.since, activityID: context.activityID)
                .padding(16)
                .foregroundStyle(.white)
                .activityBackgroundTint(.black.opacity(0.86))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(Self.link(for: context.activityID))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    MicrophoneCard(state: context.state, since: context.since, activityID: context.activityID)
                }
            } compactLeading: {
                MicrophoneSymbol(on: context.since != nil).foregroundStyle(.orange)
            } compactTrailing: {
                if let since = context.since { MicrophoneTimer(since: since).foregroundStyle(.orange) }
            } minimal: {
                MicrophoneSymbol(on: context.since != nil).foregroundStyle(.orange)
            }
            .widgetURL(Self.link(for: context.activityID))
            .keylineTint(.orange)
        }
    }
}

private extension ActivityViewContext<MicrophoneAttributes> {
    /// Nil once the microphone is off, also when the app was closed before it could say so.
    var since: Date? { isStale ? nil : state.since }
}

private struct MicrophoneTimer: View {
    let since: Date
    @Environment(\.isDynamicIslandLimitedInWidth) private var narrow

    var body: some View {
        if !narrow {
            // A running timer asks for all the width there is.
            Text(since, style: .timer)
                .font(.callout.weight(.semibold)).monospacedDigit()
                .multilineTextAlignment(.trailing).minimumScaleFactor(0.7)
                .frame(maxWidth: 46, alignment: .trailing)
        }
    }
}

private struct MicrophoneSymbol: View {
    let on: Bool

    var body: some View {
        Image(systemName: on ? "mic" : "mic.slash")
            .accessibilityLabel(on ? "Microphone on" : "Microphone off")
    }
}

private struct MicrophoneCard: View {
    let state: MicrophoneAttributes.ContentState
    let since: Date?
    let activityID: String

    var body: some View {
        HStack(spacing: 13) {
            MicrophoneSymbol(on: since != nil)
                .font(.title3.weight(.semibold)).foregroundStyle(.black)
                .frame(width: 44, height: 44)
                .background(since == nil ? Color.gray : .orange, in: .circle)
            VStack(alignment: .leading, spacing: 1) {
                heading.font(.headline).monospacedDigit()
                Text(verbatim: state.detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if since != nil {
                Button(intent: StopMicrophone(activityID: activityID)) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.red)
                        .frame(width: 16, height: 16)
                        .frame(width: 46, height: 46)
                        .background(.white, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop")
            }
        }
    }

    private var heading: Text {
        guard let since else { return state.since == nil ? Text(verbatim: state.heading) : Text("Microphone off") }
        return Text("\(state.heading) \(Text(since, style: .timer))")
    }
}
