import AppKit
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func downloadChoosesImagesAndTheirOwnCompanionsFromTheFrozenSelection() async throws {
        try await fixture(count: 2) { root, _, session, server in
            let fm = FileManager.default
            let xmp = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="5"/>
                </rdf:RDF>
                """.utf8)
            for name in ["A0.CR2", "A0.wav", "A0.acr", "A0.xmp", "B.NEF", "B.xmp", "C.ARW",
                         "C.HIF", "C.wav", "D.tif", "D.tif.xmp"] {
                try (name.hasSuffix(".xmp") ? xmp : Data(name.utf8)).write(to: root.appending(path: name))
            }
            server.open([])
            try await eventually { !server.loading && server.connected }
            server.writable = false
            let tab = server.tab
            try #require(tab.visible.count == 5)
            let all = Set(tab.visible.map(\.id))
            let jpeg = try #require(tab.visible.first { $0.filename == "A0.CR2" })
            let jpegRow = try #require(server.rows[jpeg.id])
            let jpegFile = try #require(jpegRow.files.first { $0.name == "A0.jpg" })
            let expected: [(String, [String])] = [
                ("Developed (JPEG only) (2 of 5)", ["A0.jpg", "A0.wav", "A0.xmp", "A1.jpg"]),
                ("Developed (4 of 5)", ["A0.jpg", "A0.wav", "A0.xmp", "A1.jpg", "C.HIF", "C.wav", "D.tif", "D.tif.xmp"]),
                ("RAW (3 of 5)", ["A0.CR2", "A0.acr", "A0.wav", "A0.xmp", "B.NEF", "B.xmp", "C.ARW", "C.wav"]),
                ("All (5)", try fm.contentsOfDirectory(atPath: root.path))
            ]
            for (index, entry) in expected.enumerated() {
                let (title, names) = entry
                let destination = root.deletingLastPathComponent().appending(path: "Output\(index)")
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                tab.selection = all
                let action = server.downloadAction { picker in
                    let accessory = picker.accessory()
                    #expect(accessory.frame.width > 100 && accessory.frame.height > 30)
                    #expect(picker.files.itemTitles.contains(title))
                    picker.files.selectItem(withTitle: title)
                    #expect(picker.sidecars.isEnabled && picker.includesSidecars)
                    return destination
                }
                tab.selection = [jpeg.id]
                action.perform()
                try await eventually { !server.busy }
                #expect(tab.selection == [jpeg.id])
                let received = try fm.contentsOfDirectory(atPath: destination.path)
                #expect(Set(received) == Set(names))
                for name in received {
                    let original = try Data(contentsOf: root.appending(path: name))
                    #expect(try Data(contentsOf: destination.appending(path: name)) == original)
                }
                if index == 0 {
                    #expect(await session.downloads.first?.first == jpegRow.id)
                    #expect(await session.downloadedFiles.first?.first == jpegFile)
                }
            }
            #expect(await session.downloads.count == 4)
            #expect(await session.saveCount == 0)
        }
    }

    @Test func downloadCanTakeJustThePairedImageOrThePrimaryAndSkipEverySidecar() async throws {
        try await fixture { root, _, session, server in
            try Data("Raw".utf8).write(to: root.appending(path: "A0.NEF"))
            try Data("Audio".utf8).write(to: root.appending(path: "A0.wav"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            server.includeCompanions = false
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let parent = root.deletingLastPathComponent()
            server.downloadAction { picker in
                #expect(picker.components == nil && !picker.includesSidecars)
                return parent
            }.perform()
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: parent.appending(path: "A0.NEF")) == Data("Raw".utf8))
            server.includeCompanions = true
            server.downloadAction { picker in
                picker.files.selectItem(withTitle: "Developed (JPEG only) (1)")
                picker.sidecars.state = .off
                return parent
            }.perform()
            try await eventually { !server.busy }
            #expect(await session.downloadedFiles.map { $0.map(\.name) } == [["A0.NEF"], ["A0.jpg"]])
            let original = try Data(contentsOf: root.appending(path: "A0.jpg"))
            #expect(try Data(contentsOf: parent.appending(path: "A0.jpg")) == original)
            #expect(!FileManager.default.fileExists(atPath: parent.appending(path: "A0.wav").path))
            #expect(server.includeCompanions)
        }
    }

    @Test func downloadDisablesEmptyChoicesAndCancellingLeavesTheDestinationAlone() async throws {
        try await fixture { _, _, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            var displayed = false
            server.downloadAction { picker in
                displayed = true
                #expect(picker.files.item(withTitle: "RAW (0 of 1)")?.isEnabled == false)
                #expect(picker.files.item(withTitle: "Developed (JPEG only) (1)")?.isEnabled == true)
                #expect(!picker.sidecars.isEnabled)
                return nil
            }.perform()
            #expect(displayed && !server.busy)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func filteredDownloadStopsAtAConflictAndDiscardsAnInterruptedFile() async throws {
        try await fixture(count: 2) { root, _, _, server in
            let folder = root.deletingLastPathComponent()
            let existing = folder.appending(path: "A1.jpg")
            try Data("Protected".utf8).write(to: existing)
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.files.selectItem(withTitle: "Developed (JPEG only) (2)")
                return folder
            }.perform()
            try await eventually { !server.busy }
            #expect(server.message?.contains("already exists") == true)
            let first = try Data(contentsOf: root.appending(path: "A0.jpg"))
            #expect(try Data(contentsOf: folder.appending(path: "A0.jpg")) == first)
            #expect(try Data(contentsOf: existing) == Data("Protected".utf8))
            let empty = folder.appending(path: "Interrupted")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            let row = try #require(server.rows.values.first)
            let transfer = try #require(RemoteDownload(row, types: [.jpeg], primaryOnly: false))
            do {
                _ = try await RemoteDownload.write([transfer], to: empty) { request in
                    guard case .download(_, _, _, 0) = request.first else { throw RemoteError("Disconnected") }
                    return [.chunk(Data([1]), end: false)]
                }
                Issue.record("An incomplete photo was published")
            } catch {
                #expect(error.localizedDescription.contains("Disconnected"))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
        }
    }

    @Test func serverCopyAndDownloadChooseTheSamePhotoMembers() async throws {
        try await fixture(count: 2) { root, _, _, server in
            for name in ["A0.CR2", "A0.wav", "A0.acr", "B.NEF", "B.wav", "C.tif"] {
                try Data(name.utf8).write(to: root.appending(path: name))
            }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photos = server.tab.visible
            try #require(photos.count == 4)
            let keys = photos.map(\.id)
            let rows = try keys.map { key in try #require(server.rows[key]) }
            let scope = try #require(server.copyScope)
            let copy = ServerCopyDraft(server: server, scope: scope, keys: keys, photos: rows)
            let picker = ServerDownloadPicker(photos: photos, includeCompanions: true)
            let expected = [4, 4, 3, 2, 2]
            try #require(picker.files.numberOfItems == expected.count)
            for (index, count) in expected.enumerated() {
                picker.files.selectItem(at: index)
                let choice = picker.components
                #expect(copy.count(choice) == count)
                for companions in [false, true] {
                    copy.sidecars = companions
                    picker.sidecars.state = companions ? .on : .off
                    let download = picker.transfers(for: rows)
                    let plan = copy.items(choice).map { $0.1 }
                    #expect(download.count == count)
                    #expect(plan.map(\.photo.id) == download.map(\.id))
                    let names = download.map { $0.files.map(\.name) }
                    #expect(plan.map(\.names) == names)
                    let chosen = names.flatMap { $0 }
                    #expect(chosen.contains("A0.wav") == companions)
                    #expect(chosen.contains("A0.acr") == (companions && chosen.contains("A0.CR2")))
                    if choice == nil { #expect(!chosen.contains("A0.jpg")) }
                }
            }
        }
    }
}
