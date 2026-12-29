import CoreLocation
import FrameReviewCore
import SwiftUI

/// The location is only a suggestion for the picker. It never enters the photo lookup pipeline.
enum CityPackCountry {
    static let choices = Locale.Region.isoRegions.compactMap { region -> (code: String, name: String)? in
        let code = region.identifier
        guard code.utf8.count == 2, let name = Locale.current.localizedString(forRegionCode: code) else { return nil }
        return (code, name)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

    static func country(for location: CLLocation) throws -> String? {
        // Reduced-accuracy fixes can be up to twenty minutes old.
        guard location.horizontalAccuracy >= 0, abs(location.timestamp.timeIntervalSinceNow) <= 1_200 else { return nil }
        let point = location.coordinate
        return try OfflinePlaceLookup().place(latitude: point.latitude, longitude: point.longitude)?.countryCode
    }

    static func current() async throws -> String? {
        for try await update in CLLocationUpdate.liveUpdates() {
            try Task.checkCancellation()
            if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted ||
                update.locationUnavailable || update.serviceSessionRequired { break }
            if let location = update.location { return try country(for: location) }
        }
        return nil
    }
}

struct LocationCountryPicker: View {
    let installed: Set<String>
    let bundled: [URL]
    let install: (String, URL?) -> Void
    @State private var selection = ""
    @State private var locating = false
    @State private var unavailable = false

    private var bundledPack: URL? {
        bundled.first { $0.deletingPathExtension().lastPathComponent == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Picker("Country", selection: Binding(get: { selection }, set: choose)) {
                    Text("Choose Country…").tag("")
                    ForEach(CityPackCountry.choices, id: \.code) { country in
                        Text(country.name).tag(country.code)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("locationCountry")
                Button("Use My Location", systemImage: "location") { locating = true }
                    .disabled(locating)
                    .help("Suggest a country using this Mac’s location. This never changes photo metadata.")
                    .accessibilityIdentifier("locationUseMac")
                if installed.contains(selection) {
                    Text("Installed").foregroundStyle(.secondary)
                } else {
                    Button(bundledPack == nil ? "Download and Install" : "Install") {
                        install(selection, bundledPack)
                    }
                    .disabled(selection.isEmpty || locating)
                    .accessibilityIdentifier("locationInstallCountry")
                }
            }
            if locating {
                Text("Finding this Mac’s country…").font(.caption).foregroundStyle(.secondary)
            } else if unavailable {
                Text("Couldn’t determine your country. Choose one from the list.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !selection.isEmpty && bundledPack == nil && !installed.contains(selection) {
                Text("City boundaries can take several hundred MB to download.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if selection.isEmpty && CLLocationManager().authorizationStatus == .authorized { locating = true }
        }
        .task(id: locating) {
            guard locating else { return }
            let code = try? await CityPackCountry.current()
            guard !Task.isCancelled, locating else { return }
            locating = false
            if let code, CityPackCountry.choices.contains(where: { $0.code == code }) {
                choose(code)
            } else {
                unavailable = true
            }
        }
    }

    private func choose(_ code: String) {
        locating = false
        unavailable = false
        selection = code
    }
}
