// LocationComposerSheet.swift
//
// Shows where the device is and sends it once, when asked. The place is read
// only while this sheet is open.

import CoreLocation
import MapKit
import RelayInterface
import RelayKit
import SwiftUI

struct LocationComposerSheet: View {
    let onSend: (_ geoURI: String, _ description: String?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var location: CLLocation?
    /// Updates stop while the device stays put, so an old place is still right.
    @State private var isStationary = false
    @State private var caption = ""
    @State private var failure: String?
    @State private var isSending = false

    var body: some View {
        NavigationStack {
            Form {
                if let location {
                    Map(initialPosition: .region(MKCoordinateRegion(
                        center: location.coordinate, latitudinalMeters: 600, longitudinalMeters: 600
                    ))) {
                        Marker("You", coordinate: location.coordinate)
                    }
                    .frame(height: 240)
                    .listRowInsets(EdgeInsets())
                    TextField("Add a description", text: $caption)

                } else if failure == nil {
                    ProgressView("Finding where you are…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let failure {
                    ContentUnavailableView("Location", systemImage: "location.slash", description: Text(failure))
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Send Location")

            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", role: .confirm, action: send).disabled(location == nil || isSending)
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .sheetFrame(width: 340, height: 420)
        .task { await locate() }
    }

    private func locate() async {
        #if os(macOS)
        let manager = CLLocationManager()
        manager.requestWhenInUseAuthorization()
        defer { withExtendedLifetime(manager) {} }
        #else
        let session = CLServiceSession(authorization: .whenInUse)
        defer { session.invalidate() }
        #endif
        do {
            for try await update in CLLocationUpdate.liveUpdates() {
                if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
                    location = nil
                    failure = "Metrix may not use your location. You can allow it in the system's privacy settings."
                    return
                }
                isStationary = update.stationary
                // The first may be one the system kept from earlier.
                guard let found = update.location, found.horizontalAccuracy >= 0,
                      found.timestamp.timeIntervalSinceNow > -30 else { continue }
                // Followed until the sheet closes, so what is sent is where
                // the device is when Send is pressed.
                location = found
            }
        } catch is CancellationError {
        } catch {
            if location == nil { failure = error.readableDescription }
        }
    }

    private func send() {
        guard let location else { return }
        guard isStationary || location.timestamp.timeIntervalSinceNow > -60 else {
            // Too old to call where the device is: wait for the next one.
            self.location = nil
            return
        }
        isSending = true
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { isSending = false }
            do {
                try await onSend(GeoURI.string(
                    latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                    accuracy: location.horizontalAccuracy
                ), text.isEmpty ? nil : text)
                dismiss()
            } catch {
                failure = error.readableDescription
            }
        }
    }
}
