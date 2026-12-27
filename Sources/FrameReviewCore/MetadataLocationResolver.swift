import Foundation

/// Injectable location-lookup seam shared by batch preparation and headless Core worker tests.
public struct MetadataLocationResolver: Sendable {
    public var readGPSReport: @Sendable (PhotoCapture, Bool, MetadataReadOrder) throws -> CaptureGPSReport
    public var offlinePlaces: @Sendable (Set<GPSCoordinate>, @Sendable () -> Bool) async throws -> [GPSCoordinate: OfflinePlace]
    public var onlineCities: @Sendable ([GeoapifyCityLookup.Location], @Sendable () -> Bool) async throws -> GeoapifyCityLookup.Result?

    public init(
        readGPSReport: @escaping @Sendable (PhotoCapture, Bool, MetadataReadOrder) throws -> CaptureGPSReport = { capture, includesGPS, readOrder in
            try CaptureGPSReport.read(for: capture, includesGPS: includesGPS, readOrder: readOrder)
        },
        offlinePlaces: @escaping @Sendable (Set<GPSCoordinate>, @Sendable () -> Bool) async throws -> [GPSCoordinate: OfflinePlace],
        onlineCities: @escaping @Sendable ([GeoapifyCityLookup.Location], @Sendable () -> Bool) async throws -> GeoapifyCityLookup.Result? = { _, _ in nil }
    ) {
        self.readGPSReport = readGPSReport
        self.offlinePlaces = offlinePlaces
        self.onlineCities = onlineCities
    }
}
