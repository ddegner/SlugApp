import Foundation
import SQLite3
import Testing
import zlib
@testable import FrameReviewCore

struct OfflinePlaceLookupTests {
    @Test func bundledCountryAndRegionDataWorksWithoutCityPacks() throws {
        let lookup = try OfflinePlaceLookup()
        let parisResult = try lookup.place(latitude: 48.8566, longitude: 2.3522)
        let paris = try #require(parisResult)
        #expect(paris.country == "France")
        #expect(paris.countryCode == "FR")
        #expect(paris.region == "Île-de-France")
        #expect(paris.city == nil)
        let nearbyParis = try #require(paris.nearbyCity)
        #expect(nearbyParis.name == "Paris")
        #expect((0.1...0.3).contains(nearbyParis.distanceKilometers))
        let amsterdamResult = try lookup.place(latitude: 52.3676, longitude: 4.9041)
        let amsterdam = try #require(amsterdamResult)
        #expect(amsterdam.countryCode == "NL")
        #expect(amsterdam.region != nil)
        #expect(amsterdam.nearbyCity?.name == "Amsterdam")
        let cambridge = try #require(try lookup.place(latitude: 42.3736, longitude: -71.1097))
        #expect(cambridge.city == nil)
        let nearbyBoston = try #require(cambridge.nearbyCity)
        #expect(nearbyBoston.name == "Boston")
        #expect((5.0...6.0).contains(nearbyBoston.distanceKilometers))
        #expect(try lookup.place(latitude: 0, longitude: 0) == nil)
        #expect(try lookup.place(latitude: .nan, longitude: 0) == nil)
        #expect(try lookup.place(latitude: 48, longitude: 181) == nil)
    }

    @Test func cityPackRequiresUnambiguousContainment() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pack = directory.appending(path: "FR.sqlite")
        try makePack(at: pack) { database in
            try add("Paris", to: database, id: 1, rings: [
                rectangle(2_100_000, 48_600_000, 2_700_000, 49_100_000),
                rectangle(2_150_000, 48_700_000, 2_250_000, 48_800_000)
            ])
            try add("Overlap", to: database, id: 2, rings: [rectangle(2_400_000, 48_750_000, 2_650_000, 49_000_000)])
        }
        let manifest = try OfflinePlacePack.inspect(at: pack)
        #expect(manifest.countryCode == "FR")
        #expect(manifest.release == "2026-11-18.0")
        #expect(manifest.byteCount > 0)
        let lookup = try OfflinePlaceLookup(packURLs: [pack])
        let exact = try #require(try lookup.place(latitude: 48.8566, longitude: 2.3522))
        #expect(exact.city == "Paris")
        #expect(exact.nearbyCity == nil)
        #expect(try lookup.place(latitude: 48.75, longitude: 2.20)?.city == nil)
        #expect(try lookup.place(latitude: 48.85, longitude: 2.50)?.city == nil)
        #expect(try lookup.place(latitude: 48.85, longitude: 2.10)?.city == nil)
        #expect(try lookup.place(latitude: 43.30, longitude: 5.37)?.city == nil)
        #expect(throws: OfflinePlaceError.duplicateCountry("FR")) {
            _ = try OfflinePlaceLookup(packURLs: [pack, pack])
        }
    }

    @Test func rejectsUnrelatedAndCorruptPacks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let invalidFile = directory.appending(path: "Unknown.sqlite")
        try Data("unrelated document".utf8).write(to: invalidFile)
        #expect(throws: OfflinePlaceError.invalidPack) { _ = try OfflinePlacePack.inspect(at: invalidFile) }
        let pack = directory.appending(path: "FR.sqlite")
        try makePack(at: pack) { database in
            try execute("INSERT INTO places VALUES(1,'city','FR','1','Place',x'2000000000')", in: database)
            try execute("INSERT INTO bounds VALUES(1,2,3,48,49)", in: database)
        }
        #expect(throws: OfflinePlaceError.invalidPack) { _ = try OfflinePlacePack.inspect(at: pack) }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "frame-review-places-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func rectangle(_ left: Int32, _ bottom: Int32, _ right: Int32, _ top: Int32) -> [(Int32, Int32)] {
        [(left, bottom), (right, bottom), (right, top), (left, top)]
    }

    private func makePack(at url: URL, rows: (OpaquePointer) throws -> Void) throws {
        var connection: OpaquePointer?
        let status = sqlite3_open(url.path, &connection)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        try #require(status == SQLITE_OK)
        try execute("""
            PRAGMA application_id=1179799628;
            PRAGMA user_version=1;
            CREATE TABLE manifest(country TEXT NOT NULL, release TEXT NOT NULL, attribution TEXT NOT NULL);
            CREATE TABLE places(id INTEGER PRIMARY KEY,kind TEXT NOT NULL,country TEXT NOT NULL,feature TEXT NOT NULL,name TEXT NOT NULL,geometry BLOB NOT NULL);
            CREATE VIRTUAL TABLE bounds USING rtree(id,min_lon,max_lon,min_lat,max_lat);
            INSERT INTO manifest VALUES('FR','2026-11-18.0','Example geometry');
            """, in: database)
        try rows(database)
    }

    private func execute(_ sql: String, in database: OpaquePointer) throws {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        try #require(status == SQLITE_OK)
    }

    private func add(_ name: String, to database: OpaquePointer, id: Int, rings: [[(Int32, Int32)]]) throws {
        var coordinates = [Int32(rings.count)]
        for ring in rings {
            coordinates.append(Int32(ring.count))
            var lastX: Int32 = 0, lastY: Int32 = 0
            for (x, y) in ring {
                coordinates += [x - lastX, y - lastY]
                lastX = x
                lastY = y
            }
        }
        let input = coordinates.map(\.littleEndian).withUnsafeBytes { Data($0) }
        var compressedSize = compressBound(uLong(input.count))
        var compressed = Data(count: Int(compressedSize))
        let status = compressed.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            input.withUnsafeBytes { (inputBytes: UnsafeRawBufferPointer) in
                compress2(output.baseAddress?.assumingMemoryBound(to: UInt8.self), &compressedSize,
                          inputBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), uLong(input.count), Z_BEST_COMPRESSION)
            }
        }
        try #require(status == Z_OK)
        var rawSize = UInt32(input.count).littleEndian
        let payload = withUnsafeBytes(of: &rawSize) { Data($0) } + compressed.prefix(Int(compressedSize))
        let hex = payload.map { String(format: "%02x", $0) }.joined()
        try execute("INSERT INTO places VALUES(\(id),'city','FR','\(id)','\(name)',x'\(hex)')", in: database)
        let exterior = try #require(rings.first)
        let xs = exterior.map { Double($0.0) / 1_000_000 }, ys = exterior.map { Double($0.1) / 1_000_000 }
        let minX = try #require(xs.min()), maxX = try #require(xs.max())
        let minY = try #require(ys.min()), maxY = try #require(ys.max())
        try execute("INSERT INTO bounds VALUES(\(id),\(minX),\(maxX),\(minY),\(maxY))", in: database)
    }
}
