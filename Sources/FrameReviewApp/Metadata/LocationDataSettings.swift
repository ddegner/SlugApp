import Foundation
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

actor LocationPackLibrary {
    private let directory: URL
    private var lookup: OfflinePlaceLookup?

    init(directory: URL) { self.directory = directory }

    func installed() throws -> [OfflinePlacePack] {
        try packFiles().map { try OfflinePlacePack.inspect(at: $0) }
    }

    func install(from url: URL) throws -> [OfflinePlacePack] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appending(path: UUID().uuidString + ".import")
        defer { try? manager.removeItem(at: staging) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        try manager.copyItem(at: url, to: staging)
        let pack = try OfflinePlacePack.inspect(at: staging)
        let destination = try packURL(country: pack.countryCode)
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
        lookup = nil
        return try installed()
    }

    func remove(country: String) throws -> [OfflinePlacePack] {
        let url = try packURL(country: country)
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        lookup = nil
        return try installed()
    }

    func places(for coordinates: Set<GPSCoordinate>) throws -> [GPSCoordinate: OfflinePlace] {
        guard !coordinates.isEmpty else { return [:] }
        try Task.checkCancellation()
        let resolver: OfflinePlaceLookup
        if let lookup {
            resolver = lookup
        } else {
            resolver = try OfflinePlaceLookup(packURLs: packFiles())
            lookup = resolver
        }
        var places: [GPSCoordinate: OfflinePlace] = [:]
        for coordinate in coordinates {
            try Task.checkCancellation()
            places[coordinate] = try resolver.place(latitude: coordinate.latitude, longitude: coordinate.longitude)
        }
        return places
    }

    private func packFiles() throws -> [URL] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles]).filter { $0.pathExtension == "sqlite" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func packURL(country: String) throws -> URL {
        guard country.utf8.count == 2, country.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return directory.appending(path: country + ".sqlite")
    }
}

struct LocationDataSettings: View {
    let library: LocationPackLibrary
    @Binding var automaticallyLooksUpLocation: Bool
    let onChange: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var packs: [OfflinePlacePack] = []
    @State private var showsImporter = false
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Toggle("Look Up Missing Location Data", isOn: $automaticallyLooksUpLocation)
                    .help("Use GPS coordinates to fill missing locations during Ingest.")
            }
            Section("Worldwide Coverage") {
                LabeledContent("Country and Region", value: "Included")
                Link("Natural Earth", destination: URL(string: "https://www.naturalearthdata.com/about/")!)
            }
            Section("Offline City Data") {
                if packs.isEmpty {
                    Text("Add a country pack to look up cities where boundaries are available.")
                        .foregroundStyle(.secondary)
                }
                ForEach(packs, id: \.countryCode) { pack in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(Locale.current.localizedString(forRegionCode: pack.countryCode) ?? pack.countryCode)
                            Text("\(pack.release) · \(ByteCountFormatter.string(fromByteCount: pack.byteCount, countStyle: .file))")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: pack.attribution)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove \(pack.countryCode)", systemImage: "minus.circle") {
                            update { try await library.remove(country: pack.countryCode) }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(working)
                    }
                }
                HStack {
                    Button("Import Location Pack…") { showsImporter = true }.disabled(working)
                    Spacer()
                    Link("About Overture City Data", destination: URL(string: "https://docs.overturemaps.org/guides/divisions/")!)
                }
                if working { ProgressView().controlSize(.small) }
                if let message { Text(message).foregroundStyle(.orange) }
            }
            GeoapifyLocationSettings(onChange: onChange)
                .disabled(!automaticallyLooksUpLocation)
        }
        .formStyle(.grouped)
        .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
        .task {
            do { packs = try await library.installed() }
            catch { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data]) { result in
            switch result {
            case let .success(url): update { try await library.install(from: url) }
            case let .failure(error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
    }

    private func update(_ action: @escaping () async throws -> [OfflinePlacePack]) {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                packs = try await action()
                onChange()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
