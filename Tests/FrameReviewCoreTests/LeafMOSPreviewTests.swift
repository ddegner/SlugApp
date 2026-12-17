import CoreImage
import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore

struct LeafMOSPreviewTests {
    private static let jpegMarkers = Data([0xff, 0xd8, 0xff, 0xd9])

    @Test func admitsOnlyTheQualifiedLeafCameraProfile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = folder.appendingPathComponent("camera.MOS")

        try tiff(packets()).write(to: fixture)
        let valid = try #require(LeafMOSPreview.read(fixture))
        #expect(valid.jpeg == Self.jpegMarkers)
        #expect(valid.orientation == 6)

        try tiff(packets(backType: "13")).write(to: fixture)
        #expect(LeafMOSPreview.read(fixture) == nil)
        try tiff(packets(viewRotation: "91")).write(to: fixture)
        #expect(LeafMOSPreview.read(fixture) == nil)
        try tiff(packets(rawRotation: "90", viewRotation: "0")).write(to: fixture)
        #expect(LeafMOSPreview.read(fixture)?.orientation == 8)
    }

    @Test func rejectsDuplicateOrUnboundedLeafDataAndPreviewRecords() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = folder.appendingPathComponent("damaged.MOS")
        let preview = record("JPEG_preview_data", bytes: Self.jpegMarkers)
        let cases = [
            tiff(packets(), duplicateTag: true),
            tiff(packets(), declaredSize: UInt32.max),
            tiff(packets() + preview),
            tiff(packets() + record("invalid_length", bytes: Data(), declaredSize: UInt32.max)),
            tiff(packets() + Data([0x01])),
            tiff(packets(jpeg: Data([0x89, 0x50, 0x4e, 0x47]))),
        ]
        for (index, data) in cases.enumerated() {
            try data.write(to: fixture)
            #expect(LeafMOSPreview.read(fixture) == nil, "Malformed case \(index)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_MEDIUM_FORMAT_FIXTURES"] != nil))
    func cameraJPEGsMatchPinnedLibRawAndDecodeInTheRecordedOrientation() throws {
        let directory = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_MEDIUM_FORMAT_FIXTURES"])
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        // LibRaw 0.22.3 independently extracted both original camera JPEGs.
        let expected = [
            "Leaf-Aptus-22-Lossless.MOS": "6f487c96ad974d3d2f6a95736b03c7ef4c3f6e2e61da5932eadacf4d6c0629b1",
            "Leaf-Aptus-22-Uncompressed.MOS": "5020d7a7be4f18edb9bb7efbc6febea899443888b556450213cbe6d346ef0ebc",
        ]
        for (name, sha256) in expected {
            let preview = try #require(LeafMOSPreview.read(folder.appendingPathComponent(name)))
            #expect(preview.orientation == 6)
            #expect(SHA256.hash(data: preview.jpeg).map { String(format: "%02x", $0) }.joined() == sha256)
            let context = CIContext(options: [.cacheIntermediates: false])
            let thumbnail = try #require(RawPreviewService.decodeJPEG(
                preview.jpeg, fallbackOrientation: preview.orientation, maximumPixelSize: 384,
                expectedDimensions: LeafMOSPreview.previewDimensions, context: context
            ))
            #expect(thumbnail.width == 244 && thumbnail.height == 332)
        }
    }

    private func temporaryFolder() throws -> URL {
        let result = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false)
        return result
    }

    private func packets(
        backType: String = "12", rawRotation: String = "0", viewRotation: String = "90", jpeg: Data = Self.jpegMarkers
    ) -> Data {
        let capture = record("CaptProf_raw_data_rotation", bytes: Data("\(rawRotation)\0".utf8))
        let shooting = record("ShootObj_back_type", bytes: Data("\(backType)\0".utf8))
        let image = record("ImgProf_shoot_setup", bytes: shooting) +
            record("ImgProf_rotation_angle", bytes: Data("\(viewRotation)\0".utf8))
        let camera = record("CamProf_capture_profile", bytes: capture) + record("CamProf_image_profile", bytes: image)
        return record("camera_profile", bytes: camera) +
            record("JPEG_preview_info", bytes: Data("8\n332\n244\n1\0".utf8)) + record("JPEG_preview_data", bytes: jpeg)
    }

    private func record(_ name: String, bytes: Data, declaredSize: UInt32? = nil) -> Data {
        var result = Data([0x50, 0x4b, 0x54, 0x53, 0, 0, 0, 1])
        result.append(contentsOf: name.utf8)
        result.append(Data(repeating: 0, count: 48 - result.count))
        append(declaredSize ?? UInt32(bytes.count), to: &result)
        result.append(bytes)
        return result
    }

    private func tiff(_ packets: Data, duplicateTag: Bool = false, declaredSize: UInt32? = nil) -> Data {
        let count: UInt16 = duplicateTag ? 2 : 1
        var data = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8])
        append(count, to: &data)
        for _ in 0..<count {
            append(UInt16(0x8606), to: &data)
            append(UInt16(2), to: &data)
            append(declaredSize ?? UInt32(packets.count), to: &data)
            append(UInt32(14 + count * 12), to: &data)
        }
        append(UInt32(0), to: &data)
        data.append(packets)
        return data
    }

    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var value = value.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}
