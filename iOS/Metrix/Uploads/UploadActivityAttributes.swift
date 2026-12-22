import ActivityKit

nonisolated struct UploadActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable {
        var count: Int
        var fraction: Double?
        var state: String
    }
}
