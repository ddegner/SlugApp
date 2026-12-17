import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@Suite(.serialized)
struct SonyExpandedARWLayoutTests {
    private static var fixtureDirectory: URL? {
        ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW_EXPANSION_DIR"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    private static var alpha7RVFirmwareThreeDirectory: URL? {
        ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ALPHA7RV_V3_DIR"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    enum Sample: String, CaseIterable, Sendable {
        case alpha9Compressed14 = "1541"
        case alpha9Uncompressed14 = "1542"
        case alpha9IICompressed14 = "3989"
        case alpha9IICompressed12 = "3990"
        case alpha9IIUncompressed14 = "3991"
        case alpha7RVFullLossless = "6232"
        case alpha7RVFullCompressed = "6235"
        case alpha7RVCropUncompressed = "6236"
        case alpha7RVCropCompressed = "6239"
        case alpha7RVFullUncompressedOverLimit = "6231"
        case alpha7RVMediumLossless = "6233"
        case alpha7RVSmallLossless = "6234"

        static let supported = allCases.filter { $0.expectedError == nil }
        static let unsupported = allCases.filter { $0.expectedError != nil }

        var expectedError: XMPStoreError? {
            switch self {
            case .alpha7RVFullUncompressedOverLimit: .arwTooLarge
            case .alpha7RVMediumLossless, .alpha7RVSmallLossless: .unsupportedARW
            default: nil
            }
        }

        // Source and checksums are published at https://raw.pixls.us/ under CC0.
        var publisherSHA256: String {
            switch self {
            case .alpha9Compressed14: "598bbc828c279528f504c51a10418521b17a90a25b198368f65e19cfda9e3711"
            case .alpha9Uncompressed14: "22c2158c9796386dba28d7cf040a1ca70f4ec2c927ec50771b78bfb523e21c29"
            case .alpha9IICompressed14: "161c2a9da2b5f1e50be6117a0b4da0ce249660b5d7de13568d301c4034716b97"
            case .alpha9IICompressed12: "a4d81172dad07fb0973f28bb1f5c22a9aae045aea40100aadfad1f56eb8a3903"
            case .alpha9IIUncompressed14: "5d894e337547f36cf1289b91229aadeb648bc1ece428536e501d222702abea67"
            case .alpha7RVFullLossless: "c294c388ad9bccbee169f87b9ceb661001515fb039d63f587dcabba76df5636d"
            case .alpha7RVFullCompressed: "92d962578abe59f686ae57016e87d5f81e03f17404bd1959aa9628bd5a52ca91"
            case .alpha7RVCropUncompressed: "2381c1e04e898770a9827f2180e2b510b559f098391782fb598ea27411946580"
            case .alpha7RVCropCompressed: "aacaf9ad3f63c3e3b9fe2d3dd9759894e4f374254b7c1a081c26463936892c14"
            case .alpha7RVFullUncompressedOverLimit: "8918ba274f0919be4f9902f9eebcab4663445ebe441d22fb48f3f328198ac2ee"
            case .alpha7RVMediumLossless: "6c30cd7121f790402f98099f3a4c90eeb7b9279c72dd1d20a2fcc64a6f8ac2f2"
            case .alpha7RVSmallLossless: "036eb3875b4ab8823c22e0d01c3a2b13224584e98690f771a7f8001c16b6dff4"
            }
        }
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: Sample.supported)
    func updatesOnlyThePacketReferenceInVerifiedSonyLayouts(_ sample: Sample) throws {
        let original = try read(sample)
        let packet = SonyARWFixture.packet
        let layout = try SonyARWXMPLayout(original)
        try #require(layout.packet(in: original) != nil)
        let edited = try layout.replacingPacket(packet, in: original)
        let stored = try SonyARWXMPLayout(edited).packet(in: edited)
        #expect(stored == packet)

        let row = try directoryRow(700, in: original)
        let reference = (row + 4)..<(row + 12)
        let newCount = edited.withUnsafeBytes { TIFFByteOrder.little.uint32($0, at: reference.lowerBound) }
        let newOffset = edited.withUnsafeBytes { TIFFByteOrder.little.uint32($0, at: reference.lowerBound + 4) }
        #expect(edited.prefix(reference.lowerBound) == original.prefix(reference.lowerBound))
        #expect(edited[reference.upperBound..<original.count] == original[reference.upperBound..<original.count])
        #expect(Int(newCount) == packet.count)
        #expect(Int(newOffset) == original.count + original.count % 2)
        #expect(edited.count == Int(newOffset) + packet.count)
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: [Sample.alpha9Compressed14, .alpha9IICompressed14, .alpha7RVFullCompressed])
    func rejectsUnverifiedFirmwareAndAliasedPacketInRecognizedModels(_ sample: Sample) throws {
        let original = try read(sample)
        _ = try SonyARWXMPLayout(original)
        let firmware = try directoryRow(305, in: original)
        let softwareOffset = original.withUnsafeBytes { Int(TIFFByteOrder.little.uint32($0, at: firmware + 8)) }
        let softwareLength = original.withUnsafeBytes { Int(TIFFByteOrder.little.uint32($0, at: firmware + 4)) }
        let majorVersion = softwareOffset + softwareLength - 5
        var updatedFirmware = original
        updatedFirmware[majorVersion] = 0x39
        #expect(throws: XMPStoreError.unsupportedARW) { try SonyARWXMPLayout(updatedFirmware) }

        let xmp = try directoryRow(700, in: original)
        let thumbnail = try directoryRow(513, in: original)
        var overlapping = original
        overlapping.replaceSubrange((xmp + 8)..<(xmp + 12), with: original[(thumbnail + 8)..<(thumbnail + 12)])
        #expect(throws: XMPStoreError.unsupportedARW) { try SonyARWXMPLayout(overlapping) }
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: Sample.unsupported)
    func rejectsUnsupportedAlpha7RVLayouts(_ sample: Sample) throws {
        let original = try read(sample)
        let expectedError = try #require(sample.expectedError)
        #expect(throws: expectedError) { try SonyARWXMPLayout(original) }
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: [Sample.alpha7RVFullCompressed, .alpha7RVCropCompressed])
    func rejectsAlpha7RVPreviewFromDifferentSensorCrop(_ sample: Sample) throws {
        let original = try read(sample)
        _ = try SonyARWXMPLayout(original)
        let thumbnail = nextDirectory(after: 8, in: original)
        let preview = nextDirectory(after: thumbnail, in: original)
        let width = try directoryRow(256, at: preview, in: original)
        let height = try directoryRow(257, at: preview, in: original)
        let mismatchedSize: (UInt16, UInt16) = sample == .alpha7RVFullCompressed ? (6240, 4160) : (9504, 6336)
        var mismatched = original
        mismatched.replaceSubrange((width + 8)..<(width + 10), with: TIFFByteOrder.little.bytes(mismatchedSize.0))
        mismatched.replaceSubrange((height + 8)..<(height + 10), with: TIFFByteOrder.little.bytes(mismatchedSize.1))
        #expect(throws: XMPStoreError.unsupportedARW) { try SonyARWXMPLayout(mismatched) }
    }

    @Test(.enabled(if: alpha7RVFirmwareThreeDirectory != nil))
    func embedsAlpha7RVFirmwareThreeDuringIngest() async throws {
        let source = try #require(Self.alpha7RVFirmwareThreeDirectory)
        let rawFiles = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "arw" }.sorted { $0.path < $1.path }
        try #require(!rawFiles.isEmpty)
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let destination = work.appending(path: "Ingest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let headline = "Sony ARW embedding verification"
        let groups = rawFiles.map { raw in
            let stem = raw.deletingPathExtension()
            let companion = stem.appendingPathExtension("HIF")
            let files = FileManager.default.fileExists(atPath: companion.path) ? [raw, companion] : [raw]
            return IngestGroup(files: files, metadata: PhotoCopyMetadata(
                image: raw, sidecar: stem.appendingPathExtension("xmp"), patch: XMPPatch(headline: .set(headline)),
                writePolicy: .sidecarAndRAW
            ))
        }
        let operations = try FileOperations(journalURL: work.appending(path: "Transfers.sqlite"))
        let preview = try await operations.previewIngest(groups: groups, primary: destination)
        let accepted = try await operations.confirmIngest(preview)
        let (result, _) = try await operations.runReportingProgress(jobID: accepted.id, stopOnCopyFailure: true) { _ in }
        try #require(result.isComplete)
        #expect(result.items.allSatisfy { $0.metadataIssue == nil })

        let metadata = XMPStore()
        for raw in rawFiles {
            let copied = destination.appending(path: raw.lastPathComponent)
            let image = try #require(PhotoFile(url: copied, kind: .raw))
            let stored = try await metadata.readARW(image)
            #expect(stored.metadata.headline == headline)
            let sidecar = try await metadata.read(copied.deletingPathExtension().appendingPathExtension("xmp"))
            #expect(sidecar.metadata.headline == headline)

            let original = try Data(contentsOf: raw, options: .mappedIfSafe)
            let edited = try Data(contentsOf: copied, options: .mappedIfSafe)
            let row = try directoryRow(700, in: original)
            let reference = (row + 4)..<(row + 12)
            try #require(edited.count > original.count)
            #expect(edited.prefix(reference.lowerBound) == original.prefix(reference.lowerBound))
            #expect(edited[reference.upperBound..<original.count] == original[reference.upperBound..<original.count])

            let companion = raw.deletingPathExtension().appendingPathExtension("HIF")
            if FileManager.default.fileExists(atPath: companion.path) {
                let copiedCompanion = destination.appending(path: companion.lastPathComponent)
                #expect(try Data(contentsOf: copiedCompanion) == Data(contentsOf: companion))
            }
        }
    }

    private func read(_ sample: Sample) throws -> Data {
        let directory = try #require(Self.fixtureDirectory)
        let path = directory.appending(path: "\(sample.rawValue).ARW")
        let data = try Data(contentsOf: path, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try #require(digest == sample.publisherSHA256)
        return data
    }

    private func directoryRow(_ tag: UInt16, at offset: Int = 8, in data: Data) throws -> Int {
        let start = offset + 2
        let row = data.withUnsafeBytes { bytes in
            let count = Int(TIFFByteOrder.little.uint16(bytes, at: offset))
            return stride(from: start, to: start + count * 12, by: 12).first {
                TIFFByteOrder.little.uint16(bytes, at: $0) == tag
            }
        }
        return try #require(row)
    }

    private func nextDirectory(after offset: Int, in data: Data) -> Int {
        data.withUnsafeBytes { bytes in
            let count = Int(TIFFByteOrder.little.uint16(bytes, at: offset))
            return Int(TIFFByteOrder.little.uint32(bytes, at: offset + 2 + count * 12))
        }
    }
}
