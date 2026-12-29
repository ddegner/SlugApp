import CoreLocation
import Foundation
import Testing
@testable import FrameReviewApp
@testable import FrameReviewCore

struct LocationPackTests {
    @Test func macLocationUsesFreshLocalCountryMatchOnly() throws {
        #expect(try CityPackCountry.country(for: CLLocation(latitude: 48.8566, longitude: 2.3522)) == "FR")
        #expect(try CityPackCountry.country(for: CLLocation(latitude: 0, longitude: 0)) == nil)
        let stale = CLLocation(coordinate: .init(latitude: 48.8566, longitude: 2.3522), altitude: 0,
                               horizontalAccuracy: 100, verticalAccuracy: 0, timestamp: .distantPast)
        #expect(try CityPackCountry.country(for: stale) == nil)
    }

    @Test func selectedCountryInstallsOnlyItsNamedLandLocalities() async throws {
        let directory = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LocationPackLibrary(directory: directory.appending(path: "Packs"))
        let city = try #require(GPSCoordinate(latitude: 48.8566, longitude: 2.3522))
        let hole = try #require(GPSCoordinate(latitude: 48.75, longitude: 2.2))
        let second = try #require(GPSCoordinate(latitude: 43.3, longitude: 5.37))
        #expect(try await library.places(for: [city])[city]?.city == nil)
        let file = directory.appending(path: "staging.sqlite")
        try await Self.testSource().build(country: "FR", to: file) { _ in }
        let packs = try await library.install(from: file, expectingCountry: "FR")
        #expect(packs.map(\.countryCode) == ["FR"])
        #expect(packs.first?.release == "2026-12-16.0")
        #expect(packs.first?.attribution.contains("Overture Maps") == true)
        let places = try await library.places(for: [city, hole, second])
        #expect(places[city]?.city == "Cité")
        #expect(places[second]?.city == "Cité")
        #expect(places[hole]?.city == nil)
        await #expect(throws: OfflinePlaceError.invalidPack) {
            try await library.install(from: file, expectingCountry: "DE")
        }
        #expect(try await library.installed() == packs)
    }

    @Test func noCoverageFailedRangesAndCancellationLeaveNoPack() async throws {
        let file = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: OvertureCityPack.Issue.noCities) {
            try await Self.testSource().build(country: "US", to: file) { _ in }
        }
        await #expect(throws: OvertureCityPack.Issue.unavailable) {
            try await Self.testSource(ignoreRange: true).build(country: "FR", to: file) { _ in }
        }
        let cancelled = Task {
            try await Self.testSource().build(country: "FR", to: file) { progress in
                if case .checking = progress { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_TEST_OVERTURE"] == "1"))
    func liveOvertureCountryDownload() async throws {
        let directory = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LocationPackLibrary(directory: directory)
        let packs = try await LocationPackDownload.install(country: "AD", into: library) { _ in }
        #expect(packs.map(\.countryCode) == ["AD"])
        #expect(try await library.installed() == packs)
    }

    private static func testSource(ignoreRange: Bool = false) -> OvertureCityPack {
        OvertureCityPack { request in
            let url = try #require(request.url)
            #expect(url.query == nil && request.httpBody == nil)
            let data: Data
            var headers: [String: String] = [:]
            let folder = "https://stac.overturemaps.org/2026-12-16.0/divisions/division_area/"
            switch url.lastPathComponent {
            case "catalog.json":
                data = Data(#"{"latest":"2026-12-16.0"}"#.utf8)
            case "collection.json":
                data = Data(#"{"partition:file_count":1,"links":[{"rel":"item","href":"\#(folder)one.json"}]}"#.utf8)
            case "one.json":
                let source = "https://overturemaps-us-west-2.s3.us-west-2.amazonaws.com/release/2026-12-16.0/theme=divisions/type=division_area/"
                data = Data(#"{"assets":{"aws":{"href":"\#(source)one.parquet","file:size":\#(fixture.count)}}}"#.utf8)
            default:
                let range = try #require(request.value(forHTTPHeaderField: "Range"))
                let parts = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                try #require(parts.count == 2)
                headers["Content-Range"] = "bytes \(parts[0])-\(parts[1])/\(fixture.count)"
                data = fixture.subdata(in: parts[0]..<(parts[1] + 1))
            }
            let status = headers.isEmpty || ignoreRange ? 200 : 206
            return (data, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)))
        }
    }

    // DuckDB 1.5 Zstandard Parquet. Five overlapping rows include a null name, another
    // country, a maritime area, a two-part locality with a hole, and a region.
    private static let fixture = Data(base64Encoded: """
        UEFSMRUAFcoKFeACLBUKFQAVBhUGAAAotS/9YKUBNQUAZAUCAAAACgFdAAAAAQMAAAAFAEDNzMzMzExIQJqZBWdmZmZmpkhAFwEAAAEGAA
        AAAgLMAEjMADMBWQJmSEBI4XoUrkcVQMP1KFyPokVArkeQwvUoXK9FQCIgoIKRM+0OzgQEAIFZgkcPaCvAPSYREwRmaea4YDBvjMeuo3Df
        4FbMHghBDsF81GATJHzkxDMiIl8nIvBHRkECQmCK4HkYsInRB6vTARUAFUgVRiwVChUAFQYVBgAAKLUv/SAk1QAAcAIAAAAKAQIAAABGUk
        RFBACAwMsAEDhBSQIVABWAARVWLBUKFQAVBhUGAAAotS/9IEAVAQDgAgAAAAoBCAAAAGxvY2FsaXR5BgAAAHJlZ2lvbgEAnixhFQAVDhUg
        LBUKFQAVBhUGAAAotS/9IAc5AAACAAAACgEbFQAV2AEVfCwVChUAFQYVBgAAKLUv/SBsrQEAtAJBAAAAQagCAAcAAABGb3JlaWduBQAAAF
        dhdGVyQ2l0w6kGAAAAUmVnaW9uAgBYAiYJcAEVABVWFWgsFQoVABUGFQYAACi1L/0gK1kBAAIAAAAKAQMAAABuaWwCAAAAZGUDAAAAc2Vh
        BAAAAGNpdHkFAAAAc3RhdGUVAhmMNQAYDWR1Y2tkYl9zY2hlbWEVDAAVDCUCGAhnZW9tZXRyeQAVDCUCGAdjb3VudHJ5JQAAFQwlAhgHc3
        VidHlwZSUAABUAJQIYB2lzX2xhbmQANQIYBW5hbWVzFQIAFQwlAhgHcHJpbWFyeSUAABUMJQIYC2RpdmlzaW9uX2lkJQAAFgoZHBlsJgAc
        FQwZFQAZGAhnZW9tZXRyeRUMFgoW8AoWhgMmCDwYgAIBBgAAAAIAAAABAwAAAAIAAAAFAAAAzczMzMzMAEDNzMzMzExIQJqZmZmZmQVAzc
        zMzMxMSECamZmZmZkFQJqZmZmZmUhAzczMzMzMAECamZmZmZlIQM3MzMzMzABAzczMzMxMSEAFAAAAMzMzMzMzAUCamZmZmVlIQAAAAAAA
        AAJAmpmZmZlZSEAAAAAAAAACQGdmZmZmZkhAMzMzMzMzAUBnZmZmZmZIQDMzMzMzMwFAmpmZmZlZSEABAwAAAAEAAAAFAAAASOF6FK5HFU
        DD9Shcj6JFQK5H4XoUrhVAw/UoXI+iRUCuR+F6FK4VQJDC9Shcr0VASOF6FK5HFUCRGF0BAwAAAAEAAAAFAAAAAAAAAAAAAEDNzMzMzExI
        QJqZmZmZmQVAzczMzMxMSECamZmZmZkFQGdmZmZmpkhAAAAAAAAAAEBnZmZmZqZIQAAAAAAAAABAzczMzMxMSEAWACiAAgEGAAAAAgAAAA
        EDAAAAAgAAAAUAAADNzMzMzMwAQM3MzMzMTEhAmpmZmZmZBUDNzMzMzExIQJqZmZmZmQVAmpmZmZmZSEDNzMzMzMwAQJqZmZmZmUhAzczM
        zMzMAEDNzMzMzExIQAUAAAAzMzMzMzMBQJqZmZmZWUhAAAAAAAAAAkCamZmZmVlIQAAAAAAAAAJAZ2ZmZmZmSEAzMzMzMzMBQGdmZmZmZk
        hAMzMzMzMzAUCamZmZmVlIQAEDAAAAAQAAAAUAAABI4XoUrkcVQMP1KFyPokVArkfhehSuFUDD9Shcj6JFQK5H4XoUrhVAkML1KFyvRUBI
        4XoUrkcVQJEYXQEDAAAAAQAAAAUAAAAAAAAAAAAAQM3MzMzMTEhAmpmZmZmZBUDNzMzMzExIQJqZmZmZmQVAZ2ZmZmamSEAAAAAAAAAAQG
        dmZmZmpkhAAAAAAAAAAEDNzMzMzExIQBIRAAAAJgAcFQwZFQAZGAdjb3VudHJ5FQwWChZqFmgmjgM8GAJGUhgCREUWACgCRlIYAkRFEREA
        AAAmABwVDBkVABkYB3N1YnR5cGUVDBYKFqQBFnom9gM8GAZyZWdpb24YCGxvY2FsaXR5FgAoBnJlZ2lvbhgIbG9jYWxpdHkREQAAACYAHB
        UAGRUAGRgHaXNfbGFuZBUMFgoWMBZCJvAEPBgBARgBABYAKAEBGAEAEREAAAAmABwVDBkVABkoBW5hbWVzB3ByaW1hcnkVDBYKFvwBFqAB
        JrIFPBgFV2F0ZXIYBUNpdMOpFgIoBVdhdGVyGAVDaXTDqRERAAAAJgAcFQwZFQAZGAtkaXZpc2lvbl9pZBUMFgoWeBaKASbSBjwYBXN0YX
        RlGARjaXR5FgAoBXN0YXRlGARjaXR5EREAAAAWohAWCiYIFtQHACgoRHVja0RCIHZlcnNpb24gdjEuNS4wIChidWlsZCAzYTM5NjdhYTgx
        KRlsHAAAHAAAHAAAHAAAHAAAHAAAAP0EAABQQVIx
        """, options: .ignoreUnknownCharacters)!
}
