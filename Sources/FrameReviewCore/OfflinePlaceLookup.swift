import Foundation
import SQLite3
import zlib

public struct OfflinePlace: Equatable, Sendable {
    public struct NearbyCity: Equatable, Sendable {
        public let name: String
        public let distanceKilometers: Double
    }

    public let country: String?
    public let countryCode: String?
    public let region: String?
    public let city: String?
    public let nearbyCity: NearbyCity?

    public init(country: String?, countryCode: String?, region: String?, city: String?, nearbyCity: NearbyCity? = nil) {
        self.country = country
        self.countryCode = countryCode
        self.region = region
        self.city = city
        self.nearbyCity = nearbyCity
    }
}

public struct OfflinePlacePack: Equatable, Sendable {
    public let countryCode: String
    public let release: String
    public let attribution: String
    public let byteCount: Int64

    public static func inspect(at url: URL) throws -> Self {
        let database = try PlaceDatabase(url: url, isBaseline: false)
        try database.validatePack()
        return database.manifest
    }
}

public enum OfflinePlaceError: LocalizedError, Equatable, Sendable {
    case missingBaseline, invalidPack, duplicateCountry(String)

    public var errorDescription: String? {
        switch self {
        case .missingBaseline: "The bundled location data is unavailable."
        case .invalidPack: "This file is not a readable location pack."
        case .duplicateCountry(let country): "More than one location pack is installed for \(country)."
        }
    }
}

/// Writes a private staging file. Only the pack library publishes it, after inspection.
final class CityPackWriter {
    private let db: OpaquePointer
    private let country: String
    private var hasCities = false

    init(url: URL, country: String, release: String, attribution: String) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil)
        guard let connection else { throw OfflinePlaceError.invalidPack }
        do {
            try PlaceDatabase.check(status)
            let setup = """
                BEGIN;
                PRAGMA application_id=\(PlaceDatabase.applicationID);
                PRAGMA user_version=\(PlaceDatabase.formatVersion);
                \(PlaceDatabase.schema.values.joined(separator: ";"));
                """
            try PlaceDatabase.check(sqlite3_exec(connection, setup, nil, nil, nil))
            try PlaceDatabase.statement("INSERT INTO manifest VALUES(?,?,?)", in: connection) { stmt in
                try PlaceDatabase.bind(country, to: stmt, at: 1)
                try PlaceDatabase.bind(release, to: stmt, at: 2)
                try PlaceDatabase.bind(attribution, to: stmt, at: 3)
                try PlaceDatabase.check(sqlite3_step(stmt), expected: SQLITE_DONE)
            }
        } catch {
            sqlite3_close(connection)
            throw error
        }
        db = connection
        self.country = country
    }

    deinit { sqlite3_close(db) }

    func insert(feature: String, name: String, bounds: [Double], polygon: UnsafeRawBufferPointer) throws {
        try Task.checkCancellation()
        guard bounds.count == 4, (32...PlaceDatabase.maximumGeometryBytes).contains(polygon.count) else {
            throw OfflinePlaceError.invalidPack
        }
        var length = compressBound(uLong(polygon.count))
        var blob = Data(count: 4 + Int(length))
        try blob.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            output.storeBytes(of: UInt32(polygon.count).littleEndian, as: UInt32.self)
            let status = compress2(output.baseAddress?.advanced(by: 4).assumingMemoryBound(to: UInt8.self), &length,
                                   polygon.baseAddress?.assumingMemoryBound(to: UInt8.self), uLong(polygon.count), Z_DEFAULT_COMPRESSION)
            guard status == Z_OK else { throw OfflinePlaceError.invalidPack }
        }
        try PlaceDatabase.statement("INSERT INTO places(kind,country,feature,name,geometry) VALUES('city',?,?,?,?)", in: db) { stmt in
            try PlaceDatabase.bind(country, to: stmt, at: 1)
            try PlaceDatabase.bind(feature, to: stmt, at: 2)
            try PlaceDatabase.bind(name, to: stmt, at: 3)
            try blob.withUnsafeBytes { bytes in
                try PlaceDatabase.check(sqlite3_bind_blob(stmt, 4, bytes.baseAddress, Int32(length + 4), nil))
                try PlaceDatabase.check(sqlite3_step(stmt), expected: SQLITE_DONE)
            }
        }
        try PlaceDatabase.statement("INSERT INTO bounds VALUES(?,?,?,?,?)", in: db) { stmt in
            try PlaceDatabase.check(sqlite3_bind_int64(stmt, 1, sqlite3_last_insert_rowid(db)))
            for (index, value) in bounds.enumerated() {
                try PlaceDatabase.check(sqlite3_bind_double(stmt, Int32(index + 2), value))
            }
            try PlaceDatabase.check(sqlite3_step(stmt), expected: SQLITE_DONE)
        }
        hasCities = true
    }

    func finish() throws {
        try Task.checkCancellation()
        guard hasCities else { throw OvertureCityPack.Issue.noCities }
        try PlaceDatabase.check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
    }
}

/// An open, read-only snapshot. Packs are resolved explicitly and no network requests are made.
public struct OfflinePlaceLookup: Sendable {
    private let baseline: PlaceDatabase
    private let cityPacks: [String: PlaceDatabase]
    private let cityIndex: OfflineCityIndex

    public init(packURLs: [URL] = []) throws {
        guard let baseURL = Bundle.module.url(forResource: "NaturalEarth", withExtension: "sqlite",
                                              subdirectory: "Resources") else {
            throw OfflinePlaceError.missingBaseline
        }
        baseline = try PlaceDatabase(url: baseURL, isBaseline: true)
        cityIndex = try OfflineCityIndex.bundled()
        var packs: [String: PlaceDatabase] = [:]
        for url in packURLs {
            let pack = try PlaceDatabase(url: url, isBaseline: false)
            let code = pack.manifest.countryCode
            guard packs[code] == nil else { throw OfflinePlaceError.duplicateCountry(code) }
            packs[code] = pack
        }
        cityPacks = packs
    }

    public func place(latitude: Double, longitude: Double) throws -> OfflinePlace? {
        guard latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude),
              (-180...180).contains(longitude) else { return nil }
        try Task.checkCancellation()
        let point = MapPoint(longitude: longitude, latitude: latitude)
        if try baseline.matches(.dispute, at: point).hasMatch { return nil }
        guard let country = try baseline.matches(.country, at: point).unique else { return nil }
        let code = country.countryCode.nilIfEmpty
        let region = try code.flatMap { try baseline.matches(.region, at: point, country: $0).unique?.name }
        let city = try code.flatMap { try cityPacks[$0]?.matches(.city, at: point, country: $0).unique?.name }
        let nearby = city == nil ? code.flatMap { cityIndex.nearest(to: point, in: $0) } : nil
        return OfflinePlace(country: country.name, countryCode: code, region: region, city: city, nearbyCity: nearby)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct MapPoint {
    let longitude: Double
    let latitude: Double

    var unitVector: SIMD3<Double> {
        let latitude = latitude * .pi / 180
        let longitude = longitude * .pi / 180
        let radius = cos(latitude)
        return SIMD3(radius * cos(longitude), radius * sin(longitude), sin(latitude))
    }
}

private struct OfflineCityIndex: Sendable {
    private struct City: Sendable {
        let name: String
        let unitVector: SIMD3<Double>
    }

    private let citiesByCountry: [String: [City]]

    static func bundled() throws -> Self {
        guard let url = Bundle.module.url(forResource: "NaturalEarthCities", withExtension: "tsv",
                                          subdirectory: "Resources") else { throw OfflinePlaceError.missingBaseline }
        let text = try String(contentsOf: url, encoding: .utf8)
        var cities: [String: [City]] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0].count == 2, !fields[1].isEmpty,
                  let latitude = Double(fields[2]), (-90...90).contains(latitude),
                  let longitude = Double(fields[3]), (-180...180).contains(longitude) else {
                throw OfflinePlaceError.missingBaseline
            }
            let point = MapPoint(longitude: longitude, latitude: latitude)
            cities[String(fields[0]), default: []].append(City(name: String(fields[1]), unitVector: point.unitVector))
        }
        guard !cities.isEmpty else { throw OfflinePlaceError.missingBaseline }
        return Self(citiesByCountry: cities)
    }

    func nearest(to point: MapPoint, in country: String) -> OfflinePlace.NearbyCity? {
        guard let candidates = citiesByCountry[country] else { return nil }
        let query = point.unitVector
        var nearest: City?
        var minimumSquaredDistance = Double.infinity
        for city in candidates {
            let delta = query - city.unitVector
            let squaredDistance = delta.x * delta.x + delta.y * delta.y + delta.z * delta.z
            if squaredDistance < minimumSquaredDistance {
                nearest = city
                minimumSquaredDistance = squaredDistance
            }
        }
        guard let nearest else { return nil }
        // Ranking chords on the unit sphere is equivalent to ranking great-circle distances.
        let halfChord = min(1, sqrt(minimumSquaredDistance) / 2)
        return .init(name: nearest.name, distanceKilometers: 2 * 6_371.0088 * asin(halfChord))
    }
}

private enum PlaceKind: String {
    case country, region, city, dispute
}

private struct PlaceMatch {
    let countryCode: String
    let name: String
}

private struct PlaceMatches {
    var features: [String: PlaceMatch] = [:]
    var touchesBoundary = false

    var hasMatch: Bool { touchesBoundary || !features.isEmpty }
    var unique: PlaceMatch? { !touchesBoundary && features.count == 1 ? features.values.first : nil }
}

private final class PlaceDatabase: @unchecked Sendable {
    fileprivate static let applicationID = 0x4652504C
    fileprivate static let formatVersion = 1
    private static let maximumBytes = 1_000_000_000
    fileprivate static let maximumGeometryBytes = 32 * 1_024 * 1_024
    fileprivate static let schema = [
        "manifest": "CREATE TABLE manifest(country TEXT NOT NULL, release TEXT NOT NULL, attribution TEXT NOT NULL)",
        "places": "CREATE TABLE places(id INTEGER PRIMARY KEY,kind TEXT NOT NULL,country TEXT NOT NULL,"
                  + "feature TEXT NOT NULL,name TEXT NOT NULL,geometry BLOB NOT NULL)",
        "bounds": "CREATE VIRTUAL TABLE bounds USING rtree(id,min_lon,max_lon,min_lat,max_lat)",
    ]

    // A database handle is accessed serially, while an ingest can reuse one snapshot across tasks.
    private let lock = NSLock()
    private let connection: OpaquePointer
    let manifest: OfflinePlacePack

    init(url: URL, isBaseline: Bool) throws {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= Self.maximumBytes,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            throw OfflinePlaceError.invalidPack
        }
        components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        guard let uri = components.string else { throw OfflinePlaceError.invalidPack }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        guard let handle else { throw OfflinePlaceError.invalidPack }
        do {
            try Self.check(status)
            try Self.check(sqlite3_exec(handle, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil))
            guard try Self.integer("PRAGMA application_id", in: handle) == Self.applicationID,
                  try Self.integer("PRAGMA user_version", in: handle) == Self.formatVersion else {
                throw OfflinePlaceError.invalidPack
            }
            try Self.validateSchema(in: handle)
            manifest = try Self.statement("SELECT country,release,attribution FROM manifest LIMIT 2", in: handle) { stmt in
                guard try Self.next(stmt) else { throw OfflinePlaceError.invalidPack }
                let country = try Self.string(stmt, 0)
                let release = try Self.string(stmt, 1)
                let attribution = try Self.string(stmt, 2)
                let isCountryCode = country.utf8.count == 2 && country.utf8.allSatisfy { (65...90).contains($0) }
                guard isBaseline ? country.isEmpty : isCountryCode,
                      !release.isEmpty, !attribution.isEmpty, try !Self.next(stmt) else {
                    throw OfflinePlaceError.invalidPack
                }
                return OfflinePlacePack(countryCode: country, release: release, attribution: attribution,
                                        byteCount: Int64(size))
            }
        } catch {
            sqlite3_close(handle)
            throw error
        }
        connection = handle
    }

    deinit { sqlite3_close(connection) }

    func validatePack() throws {
        try lock.withLock {
            try Self.statement("PRAGMA quick_check(1)", in: connection) { stmt in
                guard try Self.next(stmt), try Self.string(stmt, 0) == "ok" else { throw OfflinePlaceError.invalidPack }
            }
            try Self.statement("""
                SELECT id,geometry FROM places
                WHERE kind <> 'city' OR country <> ?1 OR feature = '' OR name = '' OR length(geometry) < 5
                   OR length(geometry) > ?2 OR NOT EXISTS(SELECT 1 FROM bounds WHERE bounds.id = places.id)
                LIMIT 1
                """, in: connection) { stmt in
                try Self.bind(manifest.countryCode, to: stmt, at: 1)
                try Self.check(sqlite3_bind_int(stmt, 2, Int32(Self.maximumGeometryBytes)))
                guard try !Self.next(stmt), try Self.integer("SELECT count(*) FROM places", in: connection) > 0 else {
                    throw OfflinePlaceError.invalidPack
                }
            }
            try Self.statement("SELECT geometry FROM places", in: connection) { stmt in
                while try Self.next(stmt) {
                    try Task.checkCancellation()
                    _ = try Self.contains(MapPoint(longitude: 0, latitude: 0), blob: stmt, column: 0)
                }
            }
        }
    }

    func matches(_ kind: PlaceKind, at point: MapPoint, country: String? = nil) throws -> PlaceMatches {
        try lock.withLock {
            try Self.statement("""
                SELECT p.feature,p.country,p.name,p.geometry FROM bounds AS b
                JOIN places AS p ON p.id=b.id
                WHERE b.min_lon <= ?1 AND b.max_lon >= ?1 AND b.min_lat <= ?2 AND b.max_lat >= ?2
                  AND p.kind = ?3 AND (?4 IS NULL OR p.country = ?4)
                """, in: connection) { stmt in
                try Self.check(sqlite3_bind_double(stmt, 2, point.latitude))
                try Self.bind(kind.rawValue, to: stmt, at: 3)
                if let country { try Self.bind(country, to: stmt, at: 4) }
                var matches = PlaceMatches()
                // Imported rings that cross the antimeridian may have an unwrapped longitude.
                for offset in [0.0, -360.0, 360.0] {
                    let query = MapPoint(longitude: point.longitude + offset, latitude: point.latitude)
                    try Self.check(sqlite3_bind_double(stmt, 1, query.longitude))
                    while try Self.next(stmt) {
                        try Task.checkCancellation()
                        switch try Self.contains(query, blob: stmt, column: 3) {
                        case .outside: continue
                        case .boundary: matches.touchesBoundary = true
                        case .inside:
                            let id = try Self.string(stmt, 0)
                            matches.features[id] = try PlaceMatch(countryCode: Self.string(stmt, 1), name: Self.string(stmt, 2))
                        }
                    }
                    try Self.check(sqlite3_reset(stmt))
                }
                return matches
            }
        }
    }

    private static func validateSchema(in connection: OpaquePointer) throws {
        try statement("SELECT name,sql FROM sqlite_schema WHERE name IN ('manifest','places','bounds')", in: connection) { stmt in
            var found = 0
            while try next(stmt) {
                guard schema[try string(stmt, 0)] == (try string(stmt, 1)) else { throw OfflinePlaceError.invalidPack }
                found += 1
            }
            guard found == schema.count else { throw OfflinePlaceError.invalidPack }
        }
    }

    private static func integer(_ sql: String, in connection: OpaquePointer) throws -> Int {
        try statement(sql, in: connection) { stmt in
            guard try next(stmt) else { throw OfflinePlaceError.invalidPack }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    fileprivate static func statement<T>(_ sql: String, in connection: OpaquePointer,
                                     _ run: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &statement, nil))
        guard let statement else { throw OfflinePlaceError.invalidPack }
        defer { sqlite3_finalize(statement) }
        return try run(statement)
    }

    private static func string(_ stmt: OpaquePointer, _ index: Int32) throws -> String {
        guard let chars = sqlite3_column_text(stmt, index) else { throw OfflinePlaceError.invalidPack }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count <= 4096, let value = String(bytes: UnsafeBufferPointer(start: chars, count: count), encoding: .utf8),
              !value.utf8.contains(0) else { throw OfflinePlaceError.invalidPack }
        return value
    }

    fileprivate static func bind(_ value: String, to stmt: OpaquePointer, at index: Int32) throws {
        try check(sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }

    private static func next(_ stmt: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(stmt)
        if status == SQLITE_ROW { return true }
        try check(status, expected: SQLITE_DONE)
        return false
    }

    fileprivate static func check(_ status: Int32, expected: Int32 = SQLITE_OK) throws {
        guard status == expected else { throw OfflinePlaceError.invalidPack }
    }

    private enum Containment { case outside, inside, boundary }

    private static func contains(_ point: MapPoint, blob stmt: OpaquePointer, column: Int32) throws -> Containment {
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard let bytes = sqlite3_column_blob(stmt, column), (5...maximumGeometryBytes).contains(byteCount) else {
            throw OfflinePlaceError.invalidPack
        }
        let inflatedSize = Int(UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self)))
        guard (32...maximumGeometryBytes).contains(inflatedSize), inflatedSize.isMultiple(of: 4) else {
            throw OfflinePlaceError.invalidPack
        }
        var uncompressed = Data(count: inflatedSize)
        var written = uLong(inflatedSize)
        let result = uncompressed.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            uncompress(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &written,
                       bytes.advanced(by: 4).assumingMemoryBound(to: UInt8.self), uLong(byteCount - 4))
        }
        guard result == Z_OK, written == inflatedSize else { throw OfflinePlaceError.invalidPack }
        return try uncompressed.withUnsafeBytes { try polygon($0, contains: point) }
    }

    private static func polygon(_ buffer: UnsafeRawBufferPointer, contains point: MapPoint) throws -> Containment {
        var position = 0
        func nextInt() throws -> Int {
            guard position + 4 <= buffer.count else { throw OfflinePlaceError.invalidPack }
            let value = buffer.loadUnaligned(fromByteOffset: position, as: Int32.self)
            position += 4
            return Int(Int32(littleEndian: value))
        }
        let rings = try nextInt()
        guard rings > 0, rings <= (buffer.count - 4) / 28 else { throw OfflinePlaceError.invalidPack }
        let x = point.longitude * 1_000_000, y = point.latitude * 1_000_000
        var inside = false, boundary = false
        func cross(_ ax: Int, _ ay: Int, _ bx: Int, _ by: Int) {
            let startX = Double(ax), startY = Double(ay), endX = Double(bx), endY = Double(by)
            let dx = endX - startX, dy = endY - startY
            guard dx != 0 || dy != 0 else { return }
            if x >= min(startX, endX), x <= max(startX, endX), y >= min(startY, endY), y <= max(startY, endY),
               abs((x - startX) * dy - (y - startY) * dx) <= max(abs(dx), abs(dy)) * 0.25 {
                boundary = true
            }
            if (startY > y) != (endY > y), x < startX + (y - startY) * dx / dy { inside.toggle() }
        }
        for _ in 0..<rings {
            let length = try nextInt()
            guard length >= 3, length <= (buffer.count - position) / 8 else { throw OfflinePlaceError.invalidPack }
            let firstX = try nextInt(), firstY = try nextInt()
            guard (-540_000_000...540_000_000).contains(firstX), (-90_000_000...90_000_000).contains(firstY) else {
                throw OfflinePlaceError.invalidPack
            }
            var previousX = firstX, previousY = firstY
            for _ in 1..<length {
                let nextX = previousX + (try nextInt()), nextY = previousY + (try nextInt())
                guard (-540_000_000...540_000_000).contains(nextX), (-90_000_000...90_000_000).contains(nextY) else {
                    throw OfflinePlaceError.invalidPack
                }
                cross(previousX, previousY, nextX, nextY)
                previousX = nextX
                previousY = nextY
            }
            cross(previousX, previousY, firstX, firstY)
        }
        guard position == buffer.count else { throw OfflinePlaceError.invalidPack }
        return boundary ? .boundary : (inside ? .inside : .outside)
    }
}
