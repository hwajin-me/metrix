import ActivityKit

nonisolated struct UploadActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable {
        var count: Int
        var fraction: Double?
        var state: String
        var canCancel: Bool = false
    }
}

import AppIntents

@MainActor
enum UploadCancellationHook {
    static var cancel: (() async -> Void)?
}

nonisolated struct CancelUploadsIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Cancel uploads"
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        if let cancel = UploadCancellationHook.cancel {
            await cancel()
        } else {
            for activity in Activity<UploadActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        return .result()
    }
}

@MainActor
enum HistoryRetryHook {
    static var retry: ((String) -> Void)?
}

struct RetryHistoryIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Retry Fetch All"
    static let openAppWhenRun = true
    @Parameter(title: "Request") var request: String
    init() {}
    init(request: String) { self.request = request }

    @MainActor
    func perform() async throws -> some IntentResult {
        HistoryRetryHook.retry?(request)
        return .result()
    }
}
