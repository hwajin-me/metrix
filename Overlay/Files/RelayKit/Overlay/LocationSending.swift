// LocationSending.swift (this fork's overlay)
//
// Sends an m.location message into the timeline that is open, a thread's
// included. Plic already shows the ones it receives.

import Foundation
import MatrixRustSDK
import RelayInterface

public protocol LocationSending {
    /// - Parameter geoURI: The place, as ``GeoURI/string(latitude:longitude:accuracy:)`` writes it.
    func sendLocation(geoURI: String, description: String?) async throws
}

extension TimelineViewModel: LocationSending {
    public func sendLocation(geoURI: String, description: String?) async throws {
        guard let sdkTimeline else { throw RoomToolError.unavailable }
        try await sdkTimeline.sendLocation(
            body: "Location: \(geoURI)", geoUri: geoURI, description: description,
            zoomLevel: nil, assetType: .sender, repliedToEventId: nil
        )
    }
}

public enum GeoURI {
    /// A geo: URI (RFC 5870) to five decimals, about a metre.
    public nonisolated static func string(latitude: Double, longitude: Double, accuracy: Double) -> String {
        let posix = Locale(identifier: "en_US_POSIX")
        let place = String(format: "geo:%.5f,%.5f", locale: posix, latitude, longitude)
        guard accuracy > 0 else { return place }
        return place + String(format: ";u=%.0f", locale: posix, accuracy.rounded(.up))
    }
}
