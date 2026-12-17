import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct AVIFDateMetadataTests {
    @Test(arguments: [false, true])
    func usesPrimaryAVIFMetadataWithoutSynthesizingEditorialDate(hasEditorialDate: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appending(component: hasEditorialDate ? "Editorial.AVIF" : "Capture.avif")
        let base64 = hasEditorialDate ? Self.editorialFixture : Self.captureFixture
        let bytes = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        try bytes.write(to: image)

        let container = try #require(BMFFCaptureMetadata(image: image))
        guard case .avif = container else {
            Issue.record("Expected the AVIF reader")
            return
        }
        let earlierReaders: [ImageMetadataReaderVersion] = [
            .original, .containerClocks, .boundedJPEGAndHEIFXMP, .primaryHEIFDescriptions
        ]
        for previous in earlierReaders {
            #expect(BMFFCaptureMetadata(image: image, version: previous) == nil)
        }

        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2020-04-19T10:22:01.12345-04:00")
        let embedded = try await XMPStore().readEmbedded(image)
        #expect(embedded.iptc[.dateCreated] == (hasEditorialDate ? .text("2001-01-02T03:04:05-06:00") : nil))
    }

    // These 96 × 64 stills were generated with avifenc from the same EXIF-bearing JPEG.
    // The second adds a Photoshop DateCreated packet with a different clock and offset.
    private static let captureFixture = """
        AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAAEsbWV0YQAAAAAAAAAhaGRscgAAAAAA
        AAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAACxpbG9jAAAAAEQAAAIAAQAAAAEA
        AAIiAAAAyQACAAAAAQAAAVQAAADOAAAAQWlpbmYAAAAAAAIAAAAaaW5mZQIAAAAAAQAAYXYwMUNv
        bG9yAAAAABlpbmZlAgAAAAACAABFeGlmRXhpZgAAAAAaaXJlZgAAAAAAAAAOY2RzYwACAAEAAQAA
        AGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAABgAAAAQAAAABBwaXhpAAAAAAMICAgAAAAMYXYx
        Q4EgAAAAAAATY29scm5jbHgAAQANAAaAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAAGfbWRhdAAA
        AABNTQAqAAAACAAFARoABQAAAAEAAABKARsABQAAAAEAAABSASgAAwAAAAEAAQAAAhMAAwAAAAEA
        AQAAh2kABAAAAAEAAABaAAAAAAAAAAEAAAABAAAAAQAAAAEABpAAAAcAAAAEMDIzMpADAAIAAAAU
        AAAAqJARAAIAAAAHAAAAvJEBAAcAAAAEAQIDAJKRAAIAAAAGAAAAxKABAAMAAAAB//8AAAAAAAAy
        MDIwOjA0OjE5IDEwOjIyOjAxAC0wNDowMAAAMTIzNDUAEgAKCTgZb/7SAhoNIDK5ARPBMYJhJJJJ
        kEAA2ypM1ysOnbG/skj64H2rmM6S70ghelVeyT/5Yl0T3+oUNtVbF9qnap0GhzLsmu+yDeSuuo9J
        kPFjRfDaKWgXmi5Wxy5NbNAtIVbhnJPGoj7WFiDd+OuWieKXIFWBFJdBxZQ1neHWKB26wYXsMcMh
        kWDNliOKMoI1GD1G/Xy3hf3Dhc5mc52UCzzJXteOYrBJvERObJJMDQhTsNLlk1jBmV8pNlLZyAca
        Cq7TSNsO
        """

    private static let editorialFixture = """
        AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAAF0bWV0YQAAAAAAAAAhaGRscgAAAAAA
        AAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAADppbG9jAAAAAEQAAAMAAQAAAAEA
        AAN4AAAAyQACAAAAAQAAAZwAAADOAAMAAAABAAACagAAAQ4AAABtaWluZgAAAAAAAwAAABppbmZl
        AgAAAAABAABhdjAxQ29sb3IAAAAAGWluZmUCAAAAAAIAAEV4aWZFeGlmAAAAACxpbmZlAgAAAAAD
        AABtaW1lWE1QAGFwcGxpY2F0aW9uL3JkZit4bWwAAAAAKGlyZWYAAAAAAAAADmNkc2MAAgABAAEA
        AAAOY2RzYwADAAEAAQAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAABgAAAAQAAAABBwaXhp
        AAAAAAMICAgAAAAMYXYxQ4EgAAAAAAATY29scm5jbHgAAQANAAaAAAAAF2lwbWEAAAAAAAAAAQAB
        BAECgwQAAAKtbWRhdAAAAABNTQAqAAAACAAFARoABQAAAAEAAABKARsABQAAAAEAAABSASgAAwAA
        AAEAAQAAAhMAAwAAAAEAAQAAh2kABAAAAAEAAABaAAAAAAAAAAEAAAABAAAAAQAAAAEABpAAAAcA
        AAAEMDIzMpADAAIAAAAUAAAAqJARAAIAAAAHAAAAvJEBAAcAAAAEAQIDAJKRAAIAAAAGAAAAxKAB
        AAMAAAAB//8AAAAAAAAyMDIwOjA0OjE5IDEwOjIyOjAxAC0wNDowMAAAMTIzNDUAPHg6eG1wbWV0
        YSB4bWxuczp4PSJhZG9iZTpuczptZXRhLyI+CiAgPHJkZjpSREYgeG1sbnM6cmRmPSJodHRwOi8v
        d3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj4KICAgIDxyZGY6RGVzY3JpcHRp
        b24gcmRmOmFib3V0PSIiIHhtbG5zOnBob3Rvc2hvcD0iaHR0cDovL25zLmFkb2JlLmNvbS9waG90
        b3Nob3AvMS4wLyIgcGhvdG9zaG9wOkRhdGVDcmVhdGVkPSIyMDAxLTAxLTAyVDAzOjA0OjA1LTA2
        OjAwIi8+CiAgPC9yZGY6UkRGPgo8L3g6eG1wbWV0YT4KEgAKCTgZb/7SAhoNIDK5ARPBMYJhJJJJ
        kEAA2ypM1ysOnbG/skj64H2rmM6S70ghelVeyT/5Yl0T3+oUNtVbF9qnap0GhzLsmu+yDeSuuo9J
        kPFjRfDaKWgXmi5Wxy5NbNAtIVbhnJPGoj7WFiDd+OuWieKXIFWBFJdBxZQ1neHWKB26wYXsMcMh
        kWDNliOKMoI1GD1G/Xy3hf3Dhc5mc52UCzzJXteOYrBJvERObJJMDQhTsNLlk1jBmV8pNlLZyAca
        Cq7TSNsO
        """
}
