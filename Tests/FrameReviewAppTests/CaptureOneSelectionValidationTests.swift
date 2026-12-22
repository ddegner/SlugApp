import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct CaptureOneSelectionValidationTests {
    @Test func changedSidecarMattersWhenItSuppliedTheCatalogName() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("Selected.NEF")
        try fixture.write("Selected.xmp")
        let captures = try await fixture.reviewedCaptures()
        let photo = try #require(captures.first)
        try fixture.write("Selected.xmp", options: .atomic)
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures) == nil)
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures, readsXMP: true) == photo)
    }

    @Test func arrivingRawInvalidatesTheReviewedSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("Selected.JPG")
        try fixture.write("Other.NEF")
        let captures = try await fixture.reviewedCaptures()
        let jpeg = try #require(captures.first { $0.filename == "Selected.JPG" })
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures) == nil)

        try fixture.write("Selected.ARW")
        #expect(jpeg.primary.isCurrent())
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures) == jpeg)
    }

    @Test func returnsTheFirstChangedCaptureInReviewOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("A.ARW")
        try fixture.write("B.JPG")
        let captures = try await fixture.reviewedCaptures()
        let raw = try #require(captures.first { $0.filename == "A.ARW" })
        let jpeg = try #require(captures.first { $0.filename == "B.JPG" })

        try fixture.write("A.ARW", options: .atomic)
        try fixture.write("B.ARW")
        #expect(!raw.primary.isCurrent())
        #expect(try CaptureOneSelectionValidation.changedCapture(in: [jpeg, raw]) == jpeg)
        #expect(try CaptureOneSelectionValidation.changedCapture(in: [raw, jpeg]) == raw)
    }

    private struct Fixture {
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        func write(_ filename: String, options: Data.WritingOptions = []) throws {
            try Data(filename.utf8).write(to: folder.appending(path: filename), options: options)
        }

        func reviewedCaptures() async throws -> [PhotoCapture] {
            for try await scan in PhotoLibrary.scan(folder) where scan.isComplete {
                return scan.captures
            }
            Issue.record("The fixture scan did not complete.")
            return []
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
