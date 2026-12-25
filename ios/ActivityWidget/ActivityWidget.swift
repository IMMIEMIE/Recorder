import ActivityKit
import AppIntents
import WidgetKit
import SwiftUI

@main
struct TranslationWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TranslationActivity.self) { context in
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(context.attributes.title, systemImage: "waveform")
                        Spacer()
                        Text(context.attributes.start, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                    }
                    .font(.caption.bold()).foregroundStyle(.mint)
                    Text(context.state.status).font(.subheadline)
                    if !context.state.translation.isEmpty {
                        Text(context.state.translation).lineLimit(2).font(.headline).privacySensitive()
                    }
                }
                stopButton(context)
            }
            .padding().foregroundStyle(.white).activityBackgroundTint(Color(red: 0.05, green: 0.16, blue: 0.13))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.title, systemImage: "waveform").foregroundStyle(.mint)
                }
                DynamicIslandExpandedRegion(.trailing) { stopButton(context) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        Text(context.state.status).font(.caption).foregroundStyle(.secondary)
                        Text(context.state.translation).font(.headline).lineLimit(2).privacySensitive()
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: "waveform").foregroundStyle(.mint)
            } compactTrailing: {
                Text(context.attributes.start, style: .timer).monospacedDigit().frame(width: 52).font(.caption)
            } minimal: {
                Image(systemName: "waveform").foregroundStyle(.mint)
            }
        }
    }

    private func stopButton(_ context: ActivityViewContext<TranslationActivity>) -> some View {
        Button(intent: StopTranslationIntent(session: context.attributes.session)) {
            Image(systemName: "stop.fill").frame(width: 28, height: 28)
        }
        .buttonStyle(.borderedProminent).tint(.red)
        .accessibilityLabel(context.attributes.stopLabel)
    }
}
