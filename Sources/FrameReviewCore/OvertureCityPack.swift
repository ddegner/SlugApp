import Foundation

/// Overture partitions division areas geographically, not by country. Check the
/// attributes first, then fetch geometry only for groups with matching land localities.
public struct OvertureCityPack: Sendable {
    public enum Progress: Sendable {
        case checking(completed: Int, total: Int)
        case downloading(bytes: Int, total: Int)
    }

    enum Issue: LocalizedError, Equatable {
        case unavailable, format, noCities

        var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t download all the required data from Overture Maps. Try again later."
            case .format: "Slug couldn’t read this Overture Maps release. You can still import a prepared city pack."
            case .noCities: "Overture Maps has no city boundaries for this country."
            }
        }
    }

    private static let attribution = "© OpenStreetMap contributors, Overture Maps Foundation. ODbL 1.0. "
        + "Includes geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). https://docs.overturemaps.org/attribution/"
    private static let stac = URL(string: "https://stac.overturemaps.org/")!
    private typealias Chunk = OvertureParquetReader.Chunk

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let transport: Transport

    @concurrent
    public static func download(country: String, to file: URL,
                                progress: @Sendable (Progress) async -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let source = Self { try await session.data(for: $0) }
        try await source.build(country: country, to: file, progress: progress)
    }

    func build(country: String, to file: URL, progress: @Sendable (Progress) async -> Void) async throws {
        guard country.wholeMatch(of: /[A-Z]{2}/) != nil else { throw Issue.noCities }
        let release = try await catalog(Catalog.self, at: Self.stac.appending(path: "catalog.json")).latest
        guard release.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.[0-9]+/) != nil else { throw Issue.format }
        let folder = Self.stac.appending(path: "\(release)/divisions/division_area/")
        let collection = try await catalog(Collection.self, at: folder.appending(path: "collection.json"))
        let items = collection.links.filter { $0.rel == "item" }.map(\.href)
        guard !items.isEmpty, items.count == collection.count, items.count <= 128,
              Set(items).count == items.count, items.allSatisfy({ $0.absoluteString.hasPrefix(folder.absoluteString) })
        else { throw Issue.format }

        let reader = try OvertureParquetReader()
        var candidates: [Chunk] = []
        try await withThrowingTaskGroup(of: (URL, Data).self) { group in
            for url in items {
                group.addTask { try await footer(at: url, release: release) }
            }
            for try await (url, data) in group {
                candidates += try reader.candidates(in: url, footer: data, country: country)
            }
        }

        var geometries: [Chunk] = []
        var completed = 0
        try await fetch(candidates, concurrency: 6) { chunk, data in
            geometries += try reader.cities(in: chunk, data: data)
            completed += 1
            await progress(.checking(completed: completed, total: candidates.count))
        }
        try Task.checkCancellation()
        guard !geometries.isEmpty else { throw Issue.noCities }
        let total = geometries.reduce(0) { $0 + $1.range.count }
        var received = 0
        await progress(.downloading(bytes: 0, total: total))
        let writer = try CityPackWriter(url: file, country: country, release: release, attribution: Self.attribution)
        try await fetch(geometries, concurrency: 2) { chunk, data in
            try autoreleasepool { try reader.insertBoundaries(in: chunk, data: data, into: writer) }
            received += data.count
            await progress(.downloading(bytes: received, total: total))
        }
        try writer.finish()
    }

    // Keep only a bounded number of byte ranges in memory, even for large countries.
    private func fetch(_ chunks: [Chunk], concurrency: Int,
                       consume: (Chunk, Data) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: (Chunk, Data).self) { group in
            var pending = chunks.makeIterator()
            for _ in 0..<min(concurrency, chunks.count) {
                if let chunk = pending.next() {
                    group.addTask { (chunk, try await read(chunk.file, range: chunk.range)) }
                }
            }
            for try await (chunk, data) in group {
                try Task.checkCancellation()
                try await consume(chunk, data)
                if let next = pending.next() {
                    group.addTask { (next, try await read(next.file, range: next.range)) }
                }
            }
        }
    }

    private struct Catalog: Decodable { let latest: String }
    private struct Collection: Decodable {
        struct Link: Decodable { let rel: String; let href: URL }
        let links: [Link]
        let count: Int
        enum CodingKeys: String, CodingKey { case links, count = "partition:file_count" }
    }
    private struct Item: Decodable {
        struct Assets: Decodable { let aws: Asset }
        struct Asset: Decodable {
            let href: URL
            let size: Int
            enum CodingKeys: String, CodingKey { case href, size = "file:size" }
        }
        let assets: Assets
    }

    private func catalog<T: Decodable>(_ type: T.Type, at url: URL) async throws -> T {
        let data = try await read(url)
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw Issue.format }
    }

    private func footer(at url: URL, release: String) async throws -> (URL, Data) {
        let asset = try await catalog(Item.self, at: url).assets.aws
        let prefix = "https://overturemaps-us-west-2.s3.us-west-2.amazonaws.com/release/\(release)/theme=divisions/type=division_area/"
        guard asset.href.absoluteString.hasPrefix(prefix), asset.href.pathExtension == "parquet", asset.size > 8 else {
            throw Issue.format
        }
        let size = min(asset.size, 640 * 1_024)
        var data = try await read(asset.href, range: (asset.size - size)..<asset.size)
        // Parquet stores the little-endian footer length just before its four-byte magic.
        let length = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: size - 8, as: UInt32.self))) + 8 }
        guard length <= min(asset.size, 8 * 1_024 * 1_024) else { throw Issue.format }
        if length > size {
            data = try await read(asset.href, range: (asset.size - length)..<(asset.size - size)) + data
        }
        return (asset.href, data)
    }

    private func read(_ url: URL, range: Range<Int>? = nil) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await transport(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Issue.unavailable }
        if let range {
            let prefix = "bytes \(range.lowerBound)-\(range.upperBound - 1)/"
            guard http.statusCode == 206, data.count == range.count,
                  http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix(prefix) == true else { throw Issue.unavailable }
        } else {
            guard http.statusCode == 200, data.count <= 8 * 1_024 * 1_024 else { throw Issue.unavailable }
        }
        return data
    }
}
