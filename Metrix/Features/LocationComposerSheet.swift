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
    @State private var searchFailure: String?
    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var selectedPlace: MKMapItem?
    @State private var searchTask: Task<Void, Never>?
    @State private var mapPosition: MapCameraPosition = .automatic
    @State private var failure: String?
    @State private var isSending = false

    var body: some View {
        SheetStack(
            title: "Send Location",
            search: $searchText,
            searchPrompt: "Search for a place",
            action: SheetAction(title: "Send", isDisabled: location == nil, isBusy: isSending, perform: send)
        ) {
            Form {
                if !searchResults.isEmpty || searchFailure != nil {
                    Section {
                        ForEach(Array(searchResults.enumerated()), id: \.offset) { _, item in
                            Button {
                                choose(item)
                            } label: {
                                HStack(spacing: UIArea.compose.gap(10)) {
                                    Image(systemName: "mappin.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(.white, .red)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name ?? "Place")
                                        if let address = item.placemark.title {
                                            Text(address).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                        if let searchFailure { Text(searchFailure).foregroundStyle(.secondary) }
                    }
                }
                if let location {
                    Map(position: $mapPosition) {
                        Marker(selectedPlace?.name ?? "You", coordinate: location.coordinate)
                    }
                    .frame(height: 240)
                    .listRowInsets(EdgeInsets())
                    TextField("Description", text: $caption, prompt: Text("Add a description"))
                } else if failure == nil {
                    ProgressView("Finding where you are…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let failure {
                    ContentUnavailableView("Location", systemImage: "location.slash", description: Text(failure))
                }
            }
            .formStyle(.grouped)
            .onChange(of: searchText) { _, value in search(value) }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .sheetFrame(width: 460, height: 560)
        .task { await locate() }
        .onDisappear { searchTask?.cancel() }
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
                guard !Task.isCancelled, selectedPlace == nil else { return }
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

    private func search(_ rawQuery: String) {
        searchTask?.cancel()
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResults = []
        searchFailure = nil
        guard !query.isEmpty else { return }
        searchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                var request = MKLocalSearch.Request()
                request.naturalLanguageQuery = query
                if let location {
                    request.region = MKCoordinateRegion(center: location.coordinate,
                        latitudinalMeters: 40_000, longitudinalMeters: 40_000)
                }
                let response = try await MKLocalSearch(request: request).start()
                guard !Task.isCancelled, searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                searchResults = Array(response.mapItems.prefix(8))
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                searchFailure = error.localizedDescription
            }
        }
    }

    private func choose(_ item: MKMapItem) {
        searchTask?.cancel()
        selectedPlace = item
        searchFailure = nil
        failure = nil
        let coordinate = item.placemark.coordinate
        location = CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 0,
            verticalAccuracy: -1, timestamp: .now)
        mapPosition = .region(MKCoordinateRegion(center: coordinate,
            latitudinalMeters: 600, longitudinalMeters: 600))
        searchResults = []
    }

    private func send() {
        guard let location else { return }
        guard selectedPlace != nil || isStationary || location.timestamp.timeIntervalSinceNow > -60 else {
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
