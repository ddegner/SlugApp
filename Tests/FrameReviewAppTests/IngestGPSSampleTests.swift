import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct IngestGPSSampleTests {
    @Test func publishesFiveUniqueReadsBeforeCheckingTheRest() async throws {
        let folder = try makeSource(count: 7)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        var provisional: IngestSourceEntry?
        var readsAtPublication: [String] = []

        let source = try await Workspace.scanIngestSource(FolderLease(folder), includesGPS: true, readGPS: { capture in
            reads.withLock { $0.append(capture.id) }
            return try CaptureGPSReport.read(for: capture)
        }, didSample: { sample in
            #expect(provisional == nil)
            provisional = sample
            readsAtPublication = reads.withLock { $0 }
        })

        let sampled = try #require(provisional)
        let sample = try #require(sampled.gpsSample)
        #expect(sampled.scanning)
        #expect(sampled.captures.count == 7)
        #expect(sample.photoCount == 7)
        #expect(sample.sampledCount == 5)
        #expect(sample.coordinatesFound == sampled.gpsReports.values.count { $0.coordinate != nil })
        #expect(sample.likelyAllHaveGPS == (sample.coordinatesFound == 5))
        #expect(readsAtPublication.count == 5)
        #expect(Set(readsAtPublication) == Set(sampled.gpsReports.keys))

        let allReads = reads.withLock { $0 }
        #expect(allReads.count == 7)
        #expect(Set(allReads) == Set(source.gpsReports.keys))
        #expect(source.gpsSample == sample)
        #expect(!source.scanning)
        let missing = try #require(source.captures.first { $0.filename == "Photo 7.JPG" })
        #expect(source.gpsReports[missing.id]?.availability == .missing)
    }

    @Test func countsSmallSourcesDirectly() async throws {
        let folder = try makeSource(count: 2)
        defer { try? FileManager.default.removeItem(at: folder) }

        let source = try await Workspace.scanIngestSource(FolderLease(folder), includesGPS: true, didSample: { _ in
            Issue.record("A source this small can finish its GPS check without publishing a provisional result.")
        })

        let sample = try #require(source.gpsSample)
        #expect(sample.photoCount == 2)
        #expect(sample.sampledCount == 2)
        #expect(sample.coordinatesFound == 1)
        #expect(!sample.likelyAllHaveGPS)
        #expect(source.gpsReports.count == 2)
    }

    private func makeSource(count: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let image = try #require(context.makeImage())
            let gps: [CFString: Any] = [
                kCGImagePropertyGPSLatitude: 42.25, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 71.125, kCGImagePropertyGPSLongitudeRef: "W",
            ]
            for index in 1...count {
                let path = url.appending(path: "Photo \(index).JPG")
                let destination = try #require(CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                let properties = index == count ? nil : [kCGImagePropertyGPSDictionary: gps] as CFDictionary
                CGImageDestinationAddImage(destination, image, properties)
                try #require(CGImageDestinationFinalize(destination))
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
