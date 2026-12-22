import ActivityKit
import SwiftUI
import WidgetKit

@main
struct MetrixWidgets: WidgetBundle {
    var body: some Widget { FetchProgressWidget() }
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
                    Text(context.isStale ? "No Update" : context.state.state).font(.caption2).lineLimit(1).frame(maxWidth: 64)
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
                Text("\(state.roomsDone) of \(state.roomsTotal) rooms · \(state.messages) messages")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}
