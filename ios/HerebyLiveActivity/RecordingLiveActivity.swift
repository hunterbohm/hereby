import ActivityKit
import SwiftUI
import WidgetKit

@main
struct HerebyLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
    }
}

private let recordRed = Color(red: 0xF2 / 255, green: 0x55 / 255, blue: 0x5A / 255)

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Lamp(paused: context.state.pausedAt != nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Text(detail(context.state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Clock(state: context.state)
                    .font(.title2.weight(.medium))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .activityBackgroundTint(Color.black.opacity(0.82))
            .activitySystemActionForegroundColor(.white)
            .foregroundStyle(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Lamp(paused: context.state.pausedAt != nil).padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Clock(state: context.state).font(.title3.weight(.medium))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title).font(.body.weight(.semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(detail(context.state)).font(.subheadline).foregroundStyle(.secondary)
                }
            } compactLeading: {
                Lamp(paused: context.state.pausedAt != nil)
            } compactTrailing: {
                Clock(state: context.state).font(.body.weight(.medium)).frame(maxWidth: 52)
            } minimal: {
                Lamp(paused: context.state.pausedAt != nil)
            }
            .keylineTint(recordRed)
        }
    }

    private func detail(_ state: RecordingActivityAttributes.ContentState) -> String {
        let status = state.pausedAt == nil ? "Recording" : "Paused"
        return state.marks == 0 ? status : "\(status) · \(state.marks) marked"
    }
}

/// Hereby's tally light: a red dot while recording, a pause mark when it is not.
private struct Lamp: View {
    let paused: Bool

    var body: some View {
        if paused {
            Image(systemName: "pause.fill").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        } else {
            Circle().fill(recordRed).frame(width: 10, height: 10)
                .frame(width: 18, height: 18)
                .accessibilityLabel("Recording")
        }
    }
}

/// The system counts while recording, so the time stays right when the app is suspended.
private struct Clock: View {
    let state: RecordingActivityAttributes.ContentState

    var body: some View {
        Group {
            if let pausedAt = state.pausedAt {
                Text(Duration.seconds(pausedAt), format: .time(pattern: pausedAt >= 3600 ? .hourMinuteSecond : .minuteSecond))
            } else {
                Text(timerInterval: state.timerStart...Date.distantFuture, countsDown: false)
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
    }
}
