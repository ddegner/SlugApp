import Foundation

public struct GeoapifyCitySuggestion: Equatable, Sendable {
    public let city: String
    public let region: String?
    public let country: String?
    public let countryCode: String?
    /// Uses the same city-specific score and reported match distance as proximity reuse.
    public let isHighConfidence: Bool
    public let attribution: String
    /// Distance from the requested coordinate to the coordinate sent to Geoapify.
    public let anchorDistanceMeters: Double
}

/// Provides advisory city results. Reuse and limits are shared by lookups on one instance.
public actor GeoapifyCityLookup {
    public struct Location: Hashable, Sendable {
        public let coordinate: GPSCoordinate
        public let countryCode: String?
        public let region: String?

        public init(coordinate: GPSCoordinate, countryCode: String? = nil, region: String? = nil) {
            self.coordinate = coordinate
            self.countryCode = Self.normalizedCountryCode(countryCode)
            self.region = region?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
        }

        fileprivate static func normalizedCountryCode(_ code: String?) -> String? {
            guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
            return code
        }
    }

    public struct Result: Sendable {
        public let suggestions: [GPSCoordinate: GeoapifyCitySuggestion]
        public let issue: Issue?
    }

    public enum Issue: LocalizedError, Equatable, Sendable {
        case missingAPIKey, authorization, quota, unavailable

        public var errorDescription: String? {
            switch self {
            case .missingAPIKey: "Add a Geoapify API key in Location Data settings."
            case .authorization: "Geoapify rejected the API key. Check Location Data settings."
            case .quota: "Geoapify lookup reached its request limit. Offline location data is still available."
            case .unavailable: "Geoapify lookup was unavailable. Offline location data is still available."
            }
        }
    }

    public static let maximumReuseDistanceMeters = 402.336 // One quarter mile.
    private static let maximumCachedCities = 1_024
    private static let cacheLifetime = Duration.seconds(30 * 60)
    private static let maximumRequestsPerDay = 3_000
    private static let requestInterval = Duration.milliseconds(210)

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    private let apiKey: String
    private let transport: Transport
    private let cacheNow: @Sendable () -> ContinuousClock.Instant
    private var cache: [Location: CachedCity] = [:]
    private var cacheOrder: [Location] = []
    private var requestTimes: [ContinuousClock.Instant] = []

    public init(apiKey: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        self.init(apiKey: apiKey) { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Issue.unavailable }
            return (data, http.statusCode)
        }
    }

    init(apiKey: String, cacheNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         transport: @escaping Transport) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cacheNow = cacheNow
        self.transport = transport
    }

    public func suggestions(for locations: [Location]) async throws -> Result {
        try Task.checkCancellation()
        guard !locations.isEmpty else { return Result(suggestions: [:], issue: nil) }
        guard !apiKey.isEmpty else { return Result(suggestions: [:], issue: .missingAPIKey) }
        removeExpiredCacheEntries()
        var index = AnchorIndex()
        for location in cacheOrder { index.add(location) }
        var suggestions: [GPSCoordinate: GeoapifyCitySuggestion] = [:]
        var issue: Issue?
        for location in Self.uniqueLocations(locations) {
            try Task.checkCancellation()
            let now = cacheNow()
            if let match = cachedMatch(for: location, at: now) {
                suggestions[location.coordinate] = match.suggestion(anchorDistance: 0)
                continue
            }
            if let closest = index.closest(to: location, accepting: { cachedMatch(for: $0, at: now) != nil }),
               let match = cachedMatch(for: closest.location, at: now) {
                suggestions[location.coordinate] = match.suggestion(anchorDistance: closest.distance)
                continue
            }
            guard issue == nil else { continue }
            do {
                guard let match = try await lookup(location) else { continue }
                suggestions[location.coordinate] = match.suggestion(anchorDistance: 0)
                if match.isReusable { index.add(location) }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw CancellationError() }
                issue = error as? Issue ?? .unavailable
            }
        }
        return Result(suggestions: suggestions, issue: issue)
    }

    private struct CachedCity {
        let match: CityMatch
        let expiresAt: ContinuousClock.Instant
    }

    private func cachedMatch(for location: Location, at now: ContinuousClock.Instant) -> CityMatch? {
        guard let entry = cache[location], now < entry.expiresAt else { return nil }
        return entry.match
    }

    private func removeExpiredCacheEntries() {
        let now = cacheNow()
        let expired = cacheOrder.prefix { cachedMatch(for: $0, at: now) == nil }
        for location in expired { cache.removeValue(forKey: location) }
        cacheOrder.removeFirst(expired.count)
    }

    private static func uniqueLocations(_ locations: [Location]) -> [Location] {
        var unique: [GPSCoordinate: Location] = [:]
        for location in locations {
            if let existing = unique[location.coordinate], existing != location {
                // Conflicting context cannot establish safe proximity reuse for this coordinate.
                unique[location.coordinate] = Location(coordinate: location.coordinate)
            } else {
                unique[location.coordinate] = location
            }
        }
        return unique.values.sorted { left, right in
            (left.coordinate.latitude, left.coordinate.longitude) < (right.coordinate.latitude, right.coordinate.longitude)
        }
    }

    private func lookup(_ location: Location) async throws -> CityMatch? {
        try await waitForRequestSlot()
        if let cached = cachedMatch(for: location, at: cacheNow()) { return cached }
        try Task.checkCancellation()
        let now = ContinuousClock.now
        let window = now - .seconds(24 * 60 * 60)
        requestTimes.removeFirst(requestTimes.prefix(while: { $0 <= window }).count)
        guard requestTimes.count < Self.maximumRequestsPerDay else { throw Issue.quota }
        requestTimes.append(now)

        let (data, status) = try await transport(Self.request(for: location, apiKey: apiKey))
        try Task.checkCancellation()
        let match = try CityMatch.decode(data, status: status, expectedCountryCode: location.countryCode)
        if let match, match.isReusable {
            let entry = CachedCity(match: match, expiresAt: cacheNow() + Self.cacheLifetime)
            if cache.updateValue(entry, forKey: location) != nil { cacheOrder.removeAll { $0 == location } }
            cacheOrder.append(location)
            if cacheOrder.count > Self.maximumCachedCities { cache.removeValue(forKey: cacheOrder.removeFirst()) }
        }
        return match
    }

    private func waitForRequestSlot() async throws {
        while let last = requestTimes.last {
            try Task.checkCancellation()
            let next = last + Self.requestInterval
            if next <= ContinuousClock.now { return }
            try await ContinuousClock().sleep(until: next)
        }
    }

    private static func request(for location: Location, apiKey: String) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.geoapify.com"
        components.path = "/v1/geocode/reverse"
        components.queryItems = [
            .init(name: "lat", value: String(location.coordinate.latitude)),
            .init(name: "lon", value: String(location.coordinate.longitude)),
            .init(name: "type", value: "city"),
            .init(name: "format", value: "json"),
            .init(name: "apiKey", value: apiKey)
        ]
        if let countryCode = location.countryCode {
            components.queryItems?.append(.init(name: "countrycodes", value: countryCode.lowercased()))
        }
        guard let url = components.url else { throw Issue.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private struct CityMatch: Decodable {
        let city: String?
        let name: String?
        let state: String?
        let country: String?
        let countryCode: String?
        let resultType: String?
        let distance: Double?
        let rank: Rank?
        let datasource: Datasource?

        struct Rank: Decodable {
            let confidence: Double?
            let confidenceCityLevel: Double?
        }

        struct Datasource: Decodable {
            let sourcename: String?
            let attribution: String?
            let license: String?
            let url: String?

            var additionalCredit: String? {
                guard let name = Self.singleLine(attribution) ?? Self.singleLine(sourcename),
                      name.caseInsensitiveCompare("© OpenStreetMap contributors") != .orderedSame,
                      name.caseInsensitiveCompare("openstreetmap") != .orderedSame else { return nil }
                let details = [Self.singleLine(license), publicAttributionURL].compactMap { $0 }
                return details.isEmpty ? name : "\(name) (\(details.joined(separator: ", ")))"
            }

            private var publicAttributionURL: String? {
                guard let url, let components = URLComponents(string: url),
                      let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
                      components.host != nil, components.user == nil, components.password == nil,
                      components.query == nil else { return nil }
                return components.url?.absoluteString
            }

            private static func singleLine(_ value: String?) -> String? {
                value?.split(whereSeparator: \.isWhitespace).joined(separator: " ").nilIfBlank
            }
        }

        struct Envelope: Decodable {
            let results: [CityMatch]
        }

        private var cityName: String? {
            city?.nilIfBlank ?? (resultType == "city" || resultType == "locality" ? name?.nilIfBlank : nil)
        }

        // Require a city-specific score before applying this match to other coordinates.
        var isReusable: Bool {
            guard let confidence = rank?.confidenceCityLevel, (0.9...1).contains(confidence) else { return false }
            return distance.map { (0...1_000).contains($0) } ?? true
        }

        private var isHighConfidence: Bool {
            if isReusable { return true }
            // Geoapify can return a city at the requested point without a city-level score.
            guard rank?.confidenceCityLevel == nil, distance == 0, city?.nilIfBlank != nil else { return false }
            return rank?.confidence.map { (0.9...1).contains($0) } ?? true
        }

        func suggestion(anchorDistance: Double) -> GeoapifyCitySuggestion {
            let standardAttribution = "Powered by Geoapify (https://www.geoapify.com/) · "
                + "© OpenStreetMap contributors (https://www.openstreetmap.org/copyright)"
            let attribution = [standardAttribution, datasource?.additionalCredit].compactMap { $0 }.joined(separator: " · ")
            return GeoapifyCitySuggestion(city: cityName ?? "", region: state?.nilIfBlank, country: country?.nilIfBlank,
                                          countryCode: Location.normalizedCountryCode(countryCode),
                                          isHighConfidence: isHighConfidence, attribution: attribution,
                                          anchorDistanceMeters: anchorDistance)
        }

        static func decode(_ data: Data, status: Int, expectedCountryCode: String?) throws -> Self? {
            switch status {
            case 200..<300: break
            case 401, 403: throw Issue.authorization
            case 402, 429: throw Issue.quota
            default: throw Issue.unavailable
            }
            guard data.count <= 65_536 else { throw Issue.unavailable }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let response = try decoder.decode(Envelope.self, from: data)
            return response.results.first { result in
                let confidence = result.rank?.confidenceCityLevel ?? result.rank?.confidence
                guard result.cityName != nil, let countryCode = Location.normalizedCountryCode(result.countryCode),
                      expectedCountryCode.map({ $0 == countryCode }) ?? true,
                      confidence.map({ (0.75...1).contains($0) }) ?? true,
                      result.distance.map({ (0...25_000).contains($0) }) ?? true else { return false }
                return confidence != nil || result.distance != nil
            }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Fixed anchors are indexed in spherical Cartesian cells, so nearby captures across a meridian
    /// or near the poles are still considered. Group members never get inserted as anchors.
    private struct AnchorIndex {
        private static let earthRadius = 6_371_008.8
        private static let cellWidth = 2 * earthRadius * sin(maximumReuseDistanceMeters / (2 * earthRadius))

        private struct Cell: Hashable {
            let x: Int
            let y: Int
            let z: Int
            let country: String
            let region: String?

            func offset(x: Int, y: Int, z: Int) -> Cell {
                Cell(x: self.x + x, y: self.y + y, z: self.z + z, country: country, region: region)
            }
        }

        private struct Anchor {
            let location: Location
            let point: SIMD3<Double>
        }

        private var cells: [Cell: [Anchor]] = [:]

        mutating func add(_ location: Location) {
            guard let country = location.countryCode else { return }
            let point = Self.cartesian(location.coordinate)
            let cell = Self.cell(for: point, country: country, region: location.region)
            cells[cell, default: []].append(Anchor(location: location, point: point))
        }

        func closest(to location: Location, accepting: (Location) -> Bool) -> (location: Location, distance: Double)? {
            guard let country = location.countryCode else { return nil }
            let point = Self.cartesian(location.coordinate)
            let cell = Self.cell(for: point, country: country, region: location.region)
            let squaredLimit = Self.cellWidth * Self.cellWidth
            var best: (location: Location, squaredDistance: Double)?
            for dx in -1...1 {
                for dy in -1...1 {
                    for dz in -1...1 {
                        guard let anchors = cells[cell.offset(x: dx, y: dy, z: dz)] else { continue }
                        for anchor in anchors {
                            let delta = point - anchor.point
                            let squaredDistance = delta.x * delta.x + delta.y * delta.y + delta.z * delta.z
                            if squaredDistance <= squaredLimit, squaredDistance < (best?.squaredDistance ?? .infinity),
                               accepting(anchor.location) {
                                best = (anchor.location, squaredDistance)
                            }
                        }
                    }
                }
            }
            guard let best else { return nil }
            let distance = 2 * Self.earthRadius * asin(min(1, sqrt(best.squaredDistance) / (2 * Self.earthRadius)))
            return (best.location, distance)
        }

        private static func cell(for point: SIMD3<Double>, country: String, region: String?) -> Cell {
            Cell(x: Int(floor(point.x / cellWidth)), y: Int(floor(point.y / cellWidth)),
                 z: Int(floor(point.z / cellWidth)), country: country, region: region)
        }

        private static func cartesian(_ coordinate: GPSCoordinate) -> SIMD3<Double> {
            let latitude = coordinate.latitude * .pi / 180
            let longitude = coordinate.longitude * .pi / 180
            let radius = earthRadius * cos(latitude)
            return SIMD3(radius * cos(longitude), radius * sin(longitude), earthRadius * sin(latitude))
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
