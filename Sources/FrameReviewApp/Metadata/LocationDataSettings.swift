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

    func install(from url: URL, expectingCountry: String? = nil) throws -> [OfflinePlacePack] {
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
        if let expectingCountry, pack.countryCode != expectingCountry {
            throw OfflinePlaceError.invalidPack
        }
        let destination = try packURL(country: pack.countryCode)
        let otherPacks = try packFiles().filter { $0.lastPathComponent != destination.lastPathComponent }
            .map { try OfflinePlacePack.inspect(at: $0) }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
        lookup = nil
        return (otherPacks + [pack]).sorted { $0.countryCode < $1.countryCode }
    }

    func remove(country: String) throws -> [OfflinePlacePack] {
        let url = try packURL(country: country)
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        lookup = nil
        return try installed()
    }

    func places(for coordinates: Set<GPSCoordinate>, stop: @Sendable () -> Bool = { false }) throws -> [GPSCoordinate: OfflinePlace] {
        guard !coordinates.isEmpty else { return [:] }
        if stop() { throw CancellationError() }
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
            if stop() { throw CancellationError() }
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

private let sourceColumnWidth: CGFloat = 162

struct LocationSourceRow<Action: View>: View {
    let source: Text
    let coverage: String
    let example: Text
    let detail: String
    var fallback = false
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if fallback {
                    Image(systemName: "arrow.turn.down.right")
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    source.tint(.primary)
                    Text(coverage).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: sourceColumnWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                example
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(.vertical, 3)
    }
}

struct LocationDataSettings: View {
    let library: LocationPackLibrary
    @Binding var automaticallyLooksUpLocation: Bool
    let onChange: () -> Void
    @Environment(\.commandGuide) private var guide
    @State private var revealedByCommand = false
    @State private var showsPacks = false
    @State private var packs: [OfflinePlacePack] = []
    @State private var showsImporter = false
    @State private var showsDownloadPrompt = false
    @State private var downloadLink = ""
    @State private var isLoadingPacks = true
    @State private var operation: Task<Void, Never>?
    @State private var activity: String?
    @State private var isDownloading = false
    @State private var message: String?

    private var bundledCityPacks: [URL] {
        (Bundle.main.urls(forResourcesWithExtension: "sqlite", subdirectory: "Location Packs") ?? [])
            .sorted { countryName(for: $0).localizedStandardCompare(countryName(for: $1)) == .orderedAscending }
    }

    private var availableCityPacks: [URL] {
        let installed = Set(packs.map(\.countryCode))
        return bundledCityPacks.filter { !installed.contains(countryCode(for: $0)) }
    }

    var body: some View {
        SettingsForm {
            Section {
                Toggle(CommandOption.autoLocation.title, isOn: $automaticallyLooksUpLocation)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("locationGPS")
                    .commandOption(.autoLocation)
            }
            if automaticallyLooksUpLocation || revealedByCommand || operation != nil || message != nil {
                Section {
                    LocationSourceRow(
                        source: Text("[Natural Earth](https://www.naturalearthdata.com/about/)"),
                        coverage: "Worldwide · Offline",
                        example: Text("Massachusetts, USA").fontWeight(.semibold),
                        detail: "Country and State/Province"
                    ) {
                        Text("Built in").foregroundStyle(.secondary)
                    }
                    LocationSourceRow(
                        source: Text("[Overture Maps](https://docs.overturemaps.org/guides/divisions/)"),
                        coverage: "By country · Offline",
                        example: Text("\(Text("Cambridge").fontWeight(.semibold)), Massachusetts, USA"),
                        detail: "Inside city boundaries"
                    ) {
                        Button(countryButtonTitle) { showsPacks.toggle() }
                            .buttonStyle(.bordered)
                            .help("Manage offline city packs by country")
                            .accessibilityIdentifier("locationCountries")
                            .commandOption(.cities)
                    }
                    if showsPacks { countryPacks }
                    if let activity {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(activity).foregroundStyle(.secondary)
                            if isDownloading {
                                Spacer()
                                Button("Cancel Download") { operation?.cancel() }
                            }
                        }
                    }
                    if let message { Text(message).foregroundStyle(.orange) }
                    GeoapifyLocationSettings(lookupEnabled: automaticallyLooksUpLocation, onChange: onChange)
                } header: {
                    HStack(spacing: 12) {
                        Text("Source").frame(width: sourceColumnWidth, alignment: .leading)
                        Text("Example for one photo")
                    }
                }
            }
        }
        .onChange(of: automaticallyLooksUpLocation) {
            revealedByCommand = false
            if !automaticallyLooksUpLocation { showsPacks = false }
        }
        .onChange(of: guide?.request?.id, initial: true) {
            guard let option = guide?.request?.option, option.command == .locationSettings else { return }
            revealedByCommand = option != .autoLocation
            if option == .cities { showsPacks = true }
            if option == .geoKey || option == .online { showsPacks = false }
        }
        .onDisappear { revealedByCommand = false }
        .task {
            isLoadingPacks = true
            defer { isLoadingPacks = false }
            do { packs = try await library.installed() }
            catch is CancellationError { return }
            catch { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data]) { result in
            switch result {
            case let .success(url):
                update("Installing city pack…") { try await library.install(from: url) }
            case let .failure(error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
        .alert("Install City Pack from Link", isPresented: $showsDownloadPrompt) {
            TextField("HTTPS download link", text: $downloadLink)
            Button("Download and Install") {
                guard let url = LocationPackDownload.url(from: downloadLink) else { return }
                downloadLink = ""
                update("Downloading city pack…", downloading: true) {
                    try await LocationPackDownload.install(from: url, into: library)
                }
            }
            .disabled(LocationPackDownload.url(from: downloadLink) == nil)
            Button("Cancel", role: .cancel) { downloadLink = "" }
        } message: {
            Text("Paste a direct download link to an offline city pack (.sqlite).")
        }
    }

    private var countryButtonTitle: String {
        switch packs.count {
        case 0: CommandOption.cities.title
        case 1: countryName(packs[0].countryCode) + "…"
        default: "\(packs.count) countries…"
        }
    }

    private var countryPacks: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(packs, id: \.countryCode) { pack in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(countryName(pack.countryCode))
                        Text("\(pack.release) · \(ByteCountFormatter.string(fromByteCount: pack.byteCount, countStyle: .file))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: pack.attribution)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") {
                        update("Removing city pack…") { try await library.remove(country: pack.countryCode) }
                    }
                    .accessibilityLabel("Remove \(countryName(pack.countryCode))")
                    .help("Remove the offline city pack for \(countryName(pack.countryCode))")
                }
            }
            ForEach(isLoadingPacks ? [] : availableCityPacks, id: \.self) { url in
                HStack {
                    Text(countryName(for: url))
                    Spacer()
                    Button("Install") {
                        update("Installing city pack…") {
                            try await library.install(from: url, expectingCountry: countryCode(for: url))
                        }
                    }
                    .accessibilityLabel("Install \(countryName(for: url))")
                }
            }
            HStack {
                Button("From Download Link…") { showsDownloadPrompt = true }
                Button("Import File…") { showsImporter = true }
                Spacer()
                Button("Done") { showsPacks = false }
            }
        }
        .buttonStyle(.bordered)
        .disabled(isLoadingPacks || operation != nil)
        .padding(.leading, 20)
    }

    private func countryCode(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    private func countryName(for url: URL) -> String { countryName(countryCode(for: url)) }

    private func countryName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    private func update(_ label: String, downloading: Bool = false,
                        _ action: @escaping () async throws -> [OfflinePlacePack]) {
        guard operation == nil else { return }
        activity = label
        isDownloading = downloading
        message = nil
        operation = Task {
            defer {
                operation = nil
                activity = nil
                isDownloading = false
            }
            do {
                packs = try await action()
                onChange()
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
