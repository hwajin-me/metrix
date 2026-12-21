import ActivityKit
import SwiftUI
import WidgetKit

@main
struct MetrixWidgets: WidgetBundle {
    var body: some Widget { FetchProgressWidget() }
}

struct FetchProgressWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FetchActivityAttributes.self) { context in
            VStack(alignment: .leading) {
                Text("Metrix · \(context.state.state)").font(.headline)
                Text("\(context.state.roomsDone)/\(context.state.roomsTotal) rooms · \(context.state.messages) messages")
                ProgressView(value: Double(context.state.roomsDone), total: Double(max(1, context.state.roomsTotal)))
            }.padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("Metrix") }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.state) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack {
                        Text("\(context.state.roomsDone)/\(context.state.roomsTotal) rooms · \(context.state.messages) messages")
                        ProgressView(value: Double(context.state.roomsDone), total: Double(max(1, context.state.roomsTotal)))
                    }
                }
            } compactLeading: {
                Image(systemName: "arrow.down.circle")
            } compactTrailing: {
                Text("\(context.state.roomsDone)/\(context.state.roomsTotal)")
            } minimal: {
                Image(systemName: "arrow.down.circle")
            }
        }
    }
}
