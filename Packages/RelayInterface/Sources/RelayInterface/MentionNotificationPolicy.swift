import Foundation

public enum MentionNotificationPolicy {
    public static let focusKey = "notifications.mentionsBreakThroughFocus"

    // An evaluated push rule overrides all client-side guesses.
    public static func isMention(pushResult: Bool?, highlight: Bool? = nil,
                                 userIDs: [String] = [], currentUserID: String?,
                                 body: String, keywords: [String] = [],
                                 requiresEvaluation: Bool = false) -> Bool {
        if requiresEvaluation && pushResult == nil && highlight == nil { return false }
        if let highlight { return highlight }
        if let pushResult { return pushResult }
        if let currentUserID, userIDs.contains(currentUserID) { return true }
        return keywords.contains { !$0.isEmpty && body.localizedStandardContains($0) }
    }
}
