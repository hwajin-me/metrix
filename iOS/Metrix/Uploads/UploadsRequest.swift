import Foundation

/// The Uploads sheet, asked for by a tap on the Live Activity. Kept here, as
/// the link may come before the main view is there.
@Observable @MainActor
final class UploadsRequest {
    static let shared = UploadsRequest()
    var isShown = false

    /// - Returns: Whether the link was for the uploads.
    func open(_ url: URL) -> Bool {
        guard url.scheme == "metrix", url.host() == "uploads" else { return false }
        isShown = true
        return true
    }
}
