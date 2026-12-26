import Foundation
import Testing

@testable import FrameReviewCore

struct StandaloneScanTests {
    @Test func loneImagesMatchGeneralGrouping() async throws {
        let root = testPrivateDirectory.appending(path: "Scan É 100% #\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let stems = [
            "IMG_0001", "Café 2", "Cafe\u{301} 3", "A+B @", "One.Two.", "What#?", " leading & trailing ", "a%2Fb",
            "猫", "👩‍💻", "a:b", "🟧 32", "a...2", "Only#́", "A\nname",
        ]
        for (index, stem) in stems.enumerated() {
            let ext = index.isMultiple(of: 2) ? "JpG" : "nEf"
            try Data([1, 2, 3]).write(to: root.appendingPathComponent(stem + "." + ext))
        }
        try Data([1]).write(to: root.appendingPathComponent("orphan.xmp"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("skip.jpg"),
            withDestinationURL: root.appendingPathComponent("IMG_0001.JpG"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("skipdir.jpeg"), withIntermediateDirectories: false)
        var completed = false
        for try await result in PhotoLibrary.scan(root) where result.isComplete {
            #expect(result.captures.count == stems.count)
            for item in result.captures {
                let general = try #require(PhotoLibrary.groupFiles(key: item.id, files: item.files).first)
                #expect(item == general)
                #expect(item.sidecar.absoluteString == general.sidecar.absoluteString)
                #expect(item.storageStem.utf8.elementsEqual(general.storageStem.utf8))
            }
            completed = true
        }
        #expect(completed)
    }
}
