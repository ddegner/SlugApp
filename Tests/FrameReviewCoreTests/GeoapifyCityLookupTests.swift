import Foundation
import Synchronization
import Testing
@testable import FrameReviewCore

struct GeoapifyCityLookupTests {
    @Test func reusesOnlyDirectAnchorsAndRetainsPositiveMatchesAcrossJobs() async throws {
        let server = Server([reply(), reply(), reply()])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 42)
        let second = try location(latitude: 42.00299)
        let third = try location(latitude: 42.006)

        let initial = try await lookup.suggestions(for: [second, third, first, first])
        #expect(await server.calls.count == 2)
        #expect(initial.issue == nil)
        #expect(initial.suggestions[first.coordinate]?.anchorDistanceMeters == 0)
        let reused = try #require(initial.suggestions[second.coordinate])
        #expect((330...340).contains(reused.anchorDistanceMeters))
        #expect(reused.isHighConfidence)
        #expect(initial.suggestions[third.coordinate]?.anchorDistanceMeters == 0)

        // These points are within a quarter mile and occupy different offline regions.
        let differentRegion = try location(latitude: 42.001, region: "New Hampshire")
        let quickImport = try await lookup.suggestions(for: [first, second, differentRegion])
        #expect(await server.calls.count == 3)
        #expect(quickImport.suggestions[second.coordinate] == reused)
        #expect(quickImport.suggestions[differentRegion.coordinate]?.anchorDistanceMeters == 0)
    }

    @Test func proximityReuseRespectsBordersAndUnknownCountries() async throws {
        let server = Server([reply(), reply(country: "ca"), reply(), reply()])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let known = try location(latitude: 42)
        let border = try location(latitude: 42.001, country: "ca")
        let unknownA = try location(latitude: 42.002, country: nil, region: nil)
        let unknownB = try location(latitude: 42.003, country: nil, region: nil)

        let result = try await lookup.suggestions(for: [border, known, unknownA, unknownB, unknownA])
        let calls = await server.calls
        #expect(calls.count == 4)
        #expect(result.suggestions.values.allSatisfy { $0.anchorDistanceMeters == 0 })
        for request in calls {
            let url = try #require(request.url)
            #expect(url.scheme == "https")
            #expect(url.host == "api.geoapify.com")
            #expect(url.path == "/v1/geocode/reverse")
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(query["type"] == "city")
            #expect(query["format"] == "json")
            #expect(query["apiKey"] == "test-key")
            #expect(Set(query.keys).subtracting(["type", "format", "apiKey", "lat", "lon", "countrycodes"]).isEmpty)
        }
        #expect(result.suggestions[border.coordinate]?.countryCode == "CA")
    }

    @Test(arguments: [0.8, 0.0, 0.95])
    func onlyHighConfidenceLocalMatchesCanSeedReuse(confidence: Double) async throws {
        let firstReply = reply(confidence: confidence == 0.0 ? nil : confidence,
                               distance: confidence == 0.95 ? 1_001 : 23)
        let server = Server([firstReply, reply(city: "Somerville")])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 42)
        let second = try location(latitude: 42.001)
        let third = try location(latitude: 42.002)

        let result = try await lookup.suggestions(for: [first, second, third])
        #expect(await server.calls.count == 2)
        #expect(result.suggestions[first.coordinate]?.city == "Cambridge")
        #expect(result.suggestions[first.coordinate]?.anchorDistanceMeters == 0)
        #expect(result.suggestions[first.coordinate]?.isHighConfidence == false)
        #expect(result.suggestions[second.coordinate]?.city == "Somerville")
        #expect(result.suggestions[second.coordinate]?.anchorDistanceMeters == 0)
        #expect(result.suggestions[second.coordinate]?.isHighConfidence == true)
        #expect(result.suggestions[third.coordinate]?.city == "Somerville")
        #expect((100...120).contains(try #require(result.suggestions[third.coordinate]?.anchorDistanceMeters)))
    }

    @Test func acceptsAnUnscoredCityAtTheQueryPointWithoutReusingItNearby() async throws {
        let paris = Data("""
            {"results":[{"city":"Paris","country_code":"fr","result_type":"suburb","distance":0,
            "rank":{"importance":0.897,"popularity":8.945}}]}
            """.utf8)
        let server = Server([(paris, 200), reply(city: "Paris", country: "fr", confidence: 0.8, distance: 0)])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 48.8534951, longitude: 2.3483915, country: "FR", region: "Île-de-France")
        let nearby = try location(latitude: 48.854, longitude: 2.3483915, country: "FR", region: "Île-de-France")

        let direct = try await lookup.suggestions(for: [first])
        #expect(direct.suggestions[first.coordinate]?.city == "Paris")
        #expect(direct.suggestions[first.coordinate]?.isHighConfidence == true)

        let checkedNearby = try await lookup.suggestions(for: [nearby])
        #expect(await server.calls.count == 2)
        #expect(checkedNearby.suggestions[nearby.coordinate]?.isHighConfidence == false)
    }

    @Test func keepsProviderAndDataSourceAttribution() async throws {
        let otherSource = """
            {"results":[{"city":"Cambridge","country_code":"us","distance":20,"rank":{"confidence_city_level":0.99},
            "datasource":{"sourcename":"geonames","attribution":"GeoNames contributors","license":"CC BY 4.0",
            "url":"https://www.geonames.org/about.html"}}]}
            """
        let server = Server([reply(), (Data(otherSource.utf8), 200)])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 42)
        let second = try location(latitude: 42.01)

        let result = try await lookup.suggestions(for: [first, second])
        let fallback = try #require(result.suggestions[first.coordinate]?.attribution)
        let combined = try #require(result.suggestions[second.coordinate]?.attribution)
        #expect(fallback.contains("Powered by Geoapify (https://www.geoapify.com/)"))
        #expect(fallback.contains("© OpenStreetMap contributors (https://www.openstreetmap.org/copyright)"))
        #expect(combined == fallback + " · GeoNames contributors (CC BY 4.0, https://www.geonames.org/about.html)")
    }

    @Test func emptyAnchorResultDoesNotSuppressNearbyPhotoLookup() async throws {
        let server = Server([(Data(#"{"results":[]}"#.utf8), 200), reply()])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 42)
        let second = try location(latitude: 42.001)

        let result = try await lookup.suggestions(for: [first, second])
        #expect(await server.calls.count == 2)
        #expect(result.suggestions[first.coordinate] == nil)
        #expect(result.suggestions[second.coordinate]?.anchorDistanceMeters == 0)
    }

    @Test func cachedMatchesExpireThirtyMinutesAfterTheDirectLookup() async throws {
        let time = Mutex(ContinuousClock.now)
        let server = Server([reply(), reply(city: "Somerville")])
        let lookup = GeoapifyCityLookup(apiKey: "test-key", cacheNow: { time.withLock { $0 } }) {
            try await server.load($0)
        }
        let first = try location(latitude: 42)
        let second = try location(latitude: 42.001)

        _ = try await lookup.suggestions(for: [first])
        time.withLock { $0 += .seconds(1_799) }
        let fresh = try await lookup.suggestions(for: [second])
        #expect(fresh.suggestions[second.coordinate]?.city == "Cambridge")
        #expect(await server.calls.count == 1)

        time.withLock { $0 += .seconds(1) }
        let expired = try await lookup.suggestions(for: [second])
        #expect(await server.calls.count == 2)
        #expect(expired.suggestions[second.coordinate]?.city == "Somerville")
        #expect(expired.suggestions[second.coordinate]?.anchorDistanceMeters == 0)
    }

    @Test func usesSphericalDistanceAcrossAntimeridian() async throws {
        let server = Server([reply(country: "fj")])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let east = try location(latitude: -16, longitude: 179.9982, country: "FJ", region: nil)
        let west = try location(latitude: -16, longitude: -179.9982, country: "FJ", region: nil)

        let result = try await lookup.suggestions(for: [east, west])
        #expect(await server.calls.count == 1)
        let distance = try #require(result.suggestions[east.coordinate]?.anchorDistanceMeters)
        #expect((380...395).contains(distance))
    }

    @Test func rejectsWeakOrMismatchedResultsAndStopsAfterQuotaError() async throws {
        let server = Server([
            reply(confidence: 0.49), reply(country: "ca"), reply(),
            (Data("provider-body-with-request-details".utf8), 429), reply()
        ])
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let locations = try (0..<5).map { try location(latitude: 42 + Double($0) * 0.015) }
        let result = try await lookup.suggestions(for: locations)

        #expect(await server.calls.count == 4)
        #expect(result.suggestions.keys.sorted(by: { $0.latitude < $1.latitude }) == [locations[2].coordinate])
        #expect(result.issue == .quota)
        #expect(result.issue?.localizedDescription.contains("provider-body-with-request-details") == false)
        #expect(result.issue?.localizedDescription.contains("test-key") == false)
    }

    @Test func sharesTheRateLimitAfterCancellation() async throws {
        let server = Server([reply(), reply()], pausesFirstRequest: true)
        let lookup = GeoapifyCityLookup(apiKey: "test-key") { try await server.load($0) }
        let first = try location(latitude: 42)
        let second = try location(latitude: 43)
        let task = Task { try await lookup.suggestions(for: [first]) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await server.calls.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await server.calls.count == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let result = try await lookup.suggestions(for: [second])
        #expect(result.suggestions[second.coordinate]?.city == "Cambridge")
        let started = await server.started
        try #require(started.count == 2)
        #expect(started[0].duration(to: started[1]) >= .milliseconds(200))
    }

    private func location(latitude: Double, longitude: Double = -71, country: String? = "US",
                          region: String? = "Massachusetts") throws -> GeoapifyCityLookup.Location {
        let coordinate = try #require(GPSCoordinate(latitude: latitude, longitude: longitude))
        return .init(coordinate: coordinate, countryCode: country, region: region)
    }

    private func reply(city: String = "Cambridge", country: String = "us", confidence: Double? = 0.9,
                       distance: Int = 23) -> (Data, Int) {
        let cityConfidence = confidence.map { #", "confidence_city_level": \#($0)"# } ?? ""
        return (Data("""
            {"results":[{"city":"\(city)","state":"Massachusetts","country":"United States",
            "country_code":"\(country)","result_type":"city","distance":\(distance),
            "rank":{"confidence":0.99\(cityConfidence)}}]}
            """.utf8), 200)
    }

    private actor Server {
        let replies: [(Data, Int)]
        let pausesFirstRequest: Bool
        private(set) var calls: [URLRequest] = []
        private(set) var started: [ContinuousClock.Instant] = []

        init(_ replies: [(Data, Int)], pausesFirstRequest: Bool = false) {
            self.replies = replies
            self.pausesFirstRequest = pausesFirstRequest
        }

        func load(_ request: URLRequest) async throws -> (Data, Int) {
            let index = calls.count
            calls.append(request)
            started.append(.now)
            if pausesFirstRequest && index == 0 { try await Task.sleep(for: .seconds(10)) }
            guard replies.indices.contains(index) else { throw GeoapifyCityLookup.Issue.unavailable }
            return replies[index]
        }
    }
}
