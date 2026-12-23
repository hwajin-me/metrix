import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct MetrixWidgets: WidgetBundle {
    var body: some Widget {
        FetchProgressWidget()
        UploadProgressWidget()
    }
}

/// A sync or a history fetch the person started, on the Lock Screen and in
/// the Dynamic Island.
struct FetchProgressWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FetchActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StateSymbol(state: context.state, isStale: context.isStale).font(.title3)
                    Text(context.attributes.title).font(.headline)
                    Spacer(minLength: 8)
                    Text(context.isStale ? "No Update" : context.state.state).font(.subheadline).foregroundStyle(.secondary)
                }
                ProgressRow(state: context.state)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { StateSymbol(state: context.state, isStale: context.isStale).font(.title2) }
                DynamicIslandExpandedRegion(.center) { Text(context.attributes.title).font(.headline).lineLimit(1) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.isStale ? "No Update" : context.state.state).font(.caption).foregroundStyle(.secondary)
                }
                DynamicIslandExpandedRegion(.bottom) { ProgressRow(state: context.state) }
            } compactLeading: {
                StateSymbol(state: context.state, isStale: context.isStale)
            } compactTrailing: {
                if let fraction = context.state.fraction {
                    ProgressView(value: fraction).progressViewStyle(.circular).frame(width: 18, height: 18)
                } else {
                    let status = context.isStale ? "No Update" : context.state.state
                    ViewThatFits(in: .horizontal) {
                        Text(status).font(.caption2).fixedSize()
                        if context.state.outcome != nil {
                            StateSymbol(state: context.state, isStale: context.isStale)
                        } else {
                            Image(systemName: context.isStale ? "clock.badge.exclamationmark" : "hourglass")
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(status))
                }
            } minimal: {
                StateSymbol(state: context.state, isStale: context.isStale)
            }
        }
    }
}

private struct StateSymbol: View {
    let state: FetchActivityAttributes.ContentState
    /// Nothing has been heard from the app for a while.
    let isStale: Bool

    var body: some View {
        switch state.outcome {
        case .succeeded?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .stopped?: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case nil where isStale: Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
        case nil: Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tint)
        }
    }
}

private struct ProgressRow: View {
    let state: FetchActivityAttributes.ContentState

    var body: some View {
        if let fraction = state.fraction {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                Text("\(state.roomsDone) of \(state.roomsTotal) rooms · \(state.messages) events requested")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}

struct UploadProgressWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: UploadActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                Label(countLabel(context.state.count), systemImage: "arrow.up.circle")
                Text(context.isStale ? "No Update" : label(context.state.state))
                if !context.isStale, let fraction = context.state.fraction {
                    ProgressView(value: fraction)
                }
                cancelButton(context.state)
            }.padding()
            .widgetURL(URL(string: "metrix://uploads"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    Text(countLabel(context.state.count))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    cancelButton(context.state)
                    Text(context.isStale ? "No Update" : label(context.state.state))
                    if !context.isStale, let fraction = context.state.fraction {
                        ProgressView(value: fraction)
                    }
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "pause.circle" : "arrow.up.circle")
                    .accessibilityLabel(context.isStale ? "No Update" : label(context.state.state))
            } compactTrailing: {
                Text("\(context.state.count)").accessibilityLabel(countLabel(context.state.count))
            } minimal: {
                Image(systemName: context.isStale ? "pause.circle" : "arrow.up.circle")
                    .accessibilityLabel(context.isStale ? "No Update" : label(context.state.state))
            }
            .widgetURL(URL(string: "metrix://uploads"))
        }
    }
    @ViewBuilder
    private func cancelButton(_ state: UploadActivityAttributes.ContentState) -> some View {
        if state.canCancel {
            Button("Cancel uploads", intent: CancelUploadsIntent())
                .accessibilityLabel("Cancel all uploads")
        }
    }
    private func countLabel(_ count: Int) -> String {
        "\(count) " + (count == 1 ? "attachment" : "attachments")
    }
    private func label(_ state: String) -> String {
        switch state {
        case "cancelling": "Cancelling…"
        case "paused": "Paused. Open Metrix to continue."
        case "waiting": "Waiting for a connection"
        case "done": "Done"
        case "failed": "Failed"
        case "cancelled": "Cancelled"
        default: "Sending"
        }
    }
}
