import Foundation
import Testing
@testable import FrameReviewCore

struct ARWXMPStoreTests {
    @Test(arguments: PublishChange.allCases, [false, true])
    func refusesPublicationIfTheCaptureChanges(_ change: PublishChange, fromSavedSidecar: Bool) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appending(path: "Original.ARW")
        let jpeg = folder.appending(path: "Original.JPG")
        let sidecar = folder.appending(path: "Original.xmp")
        let original = SonyARWFixture().file(packet: SonyARWFixture.reservedPacket)
        let companionBytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        try original.write(to: url)
        try companionBytes.write(to: jpeg)
        if fromSavedSidecar { try SonyARWFixture.packet.write(to: sidecar) }
        let image = try #require(PhotoFile(url: url, kind: .raw))
        let companion = try #require(PhotoFile(url: jpeg, kind: .raster))
        let changedFile = folder.appending(path: change.filename)
        let store = XMPStore(beforePublish: { try change.bytes.write(to: changedFile, options: .atomic) })
        if fromSavedSidecar {
            await #expect(throws: change.error) {
                try await store.embedSavedMetadata(from: sidecar, in: image, sourceFiles: [companion])
            }
        } else {
            let before = try await store.readARW(image)
            let savedSidecar = try await store.read(sidecar)
            await #expect(throws: change.error) {
                try await store.embedARW(
                    XMPPatch(rating: .set(4)), in: image, expected: before.version,
                    sourceFiles: [companion], expectedSidecar: (sidecar, savedSidecar.version)
                )
            }
        }

        let expectedOriginal = change == .original ? change.bytes : original
        #expect(try Data(contentsOf: url) == expectedOriginal)
        #expect(try Data(contentsOf: changedFile) == change.bytes)
        let expectedJPEG = change == .companion ? change.bytes : companionBytes
        #expect(try Data(contentsOf: jpeg) == expectedJPEG)
        var expectedFiles: Set<String> = [url.lastPathComponent, jpeg.lastPathComponent, change.filename]
        if fromSavedSidecar {
            expectedFiles.insert(sidecar.lastPathComponent)
            if change != .sidecar { #expect(try Data(contentsOf: sidecar) == SonyARWFixture.packet) }
        }
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == expectedFiles)
    }

    @Test func longFilenameCanEmbedAndStillFindsStemManifest() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stem = String(repeating: "A", count: 247)
        let url = folder.appending(path: stem + ".ARW")
        let sidecar = folder.appending(path: stem + ".xmp")
        try SonyARWFixture().file(packet: SonyARWFixture.reservedPacket).write(to: url)
        try SonyARWFixture.packet.write(to: sidecar)
        let image = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore()
        let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
        let saved = try await store.readARW(updated)
        #expect(saved.metadata.label == "Blue")

        let manifest = folder.appending(path: stem + ".c2pa")
        try Data([7, 9]).write(to: manifest)
        let original = try Data(contentsOf: url)
        await #expect(throws: XMPStoreError.unsupportedARW) {
            try await store.embedARW(XMPPatch(rating: .set(5)), in: updated, expected: saved.version)
        }
        await #expect(throws: XMPStoreError.unsupportedARW) {
            try await store.embedSavedMetadata(from: sidecar, in: updated)
        }
        #expect(try Data(contentsOf: url) == original)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "FrameReviewARW-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    enum PublishChange: CaseIterable {
        case original, sidecar, companion, manifestByFilename, manifestByStem

        var filename: String {
            switch self {
            case .original: "Original.ARW"
            case .sidecar: "Original.xmp"
            case .companion: "Original.JPG"
            case .manifestByFilename: "Original.ARW.c2pa"
            case .manifestByStem: "Original.C2PA"
            }
        }

        var bytes: Data {
            self == .sidecar ? SonyARWFixture.packet + Data([0x0a]) : Data([7, 9])
        }

        var error: XMPStoreError {
            switch self {
            case .sidecar: .conflict
            case .original, .companion: .sourceChanged
            case .manifestByFilename, .manifestByStem: .unsupportedARW
            }
        }
    }
}
