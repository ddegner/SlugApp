import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct CaptureOneSelectionValidationTests {
    @Test(arguments: [ExternalEditorFiles.primaryOriginal, .rawOnly])
    func arrivingRawInvalidatesTheReviewedSelection(files: ExternalEditorFiles) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("Selected.JPG")
        try fixture.write("Other.NEF")
        let captures = try await fixture.reviewedCaptures()
        let jpeg = try #require(captures.first { $0.filename == "Selected.JPG" })
        let originals = captures.flatMap { files.files(for: $0) }
        #expect(originals.contains(jpeg.primary) == (files == .primaryOriginal))
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures, originals: originals) == nil)

        try fixture.write("Selected.ARW")
        #expect(jpeg.primary.isCurrent())
        #expect(try CaptureOneSelectionValidation.changedCapture(in: captures, originals: originals) == jpeg)
    }

    @Test func returnsTheFirstChangedCaptureInReviewOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("A.ARW")
        try fixture.write("B.JPG")
        let captures = try await fixture.reviewedCaptures()
        let raw = try #require(captures.first { $0.filename == "A.ARW" })
        let jpeg = try #require(captures.first { $0.filename == "B.JPG" })
        let originals = [raw.primary, jpeg.primary]

        try fixture.write("A.ARW", options: .atomic)
        try fixture.write("B.ARW")
        #expect(!raw.primary.isCurrent())
        #expect(try CaptureOneSelectionValidation.changedCapture(in: [jpeg, raw], originals: originals) == jpeg)
        #expect(try CaptureOneSelectionValidation.changedCapture(in: [raw, jpeg], originals: originals) == raw)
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
