import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func remotePhotoInfoMatchesLocalAndOnlyReadsTheSettledTarget() async throws {
        try await fixture(count: 18) { folder, _, session, server in
            let url = folder.appending(path: "A0.jpg")
            try CaptureInfoTests().writeJPEG(url, withCaptureClock: true)
            server.open([])
            try await eventually { !server.loading && server.fields.count == 12 }
            let tab = server.tab
            let photos = tab.visible
            let requests = photos.prefix(3).map {
                MetadataReadCache.CameraRequest(source: $0.primary, includeImageFacts: true, leaseID: ObjectIdentifier(tab.lease))
            }
            let moving = Task { await server.cameraInfo(for: requests[1]) }
            moving.cancel()
            #expect(await moving.value == .empty)
            #expect(await session.cameraBatches.isEmpty)
            server.writable = false
            let expected = await CaptureInfo.read(for: url)
            let info = await server.cameraInfo(for: requests[0])
            #expect(info == expected)
            #expect(info[.captureTime] == "23:02:57.0070 +05:45")
            #expect(info[.dimensions] == "9 × 13")
            #expect(info[.iso] == "400")
            let second = await server.cameraInfo(for: requests[1])
            #expect(second[.captureTime] == nil)
            #expect(second[.dimensions] == "32 × 24")
            #expect(await server.cameraInfo(for: requests[0]) == expected)
            #expect(await session.cameraBatches.count == 2)
            _ = await server.cameraInfo(for: requests[2])
            _ = await server.cameraInfo(for: requests[1])
            #expect(await session.cameraBatches.count == 4)
            try CaptureInfoTests().writeJPEG(url, withCaptureClock: false)
            server.open([])
            try await eventually { !server.loading }
            #expect(await server.cameraInfo(for: requests[0]) == .empty)
        }
    }

    @Test func remoteCaptureTimeAndCustomSortUseTheCameraClockAndRetainSelection() async throws {
        try await fixture(count: 3) { folder, workspace, session, server in
            let fixtures = CaptureInfoTests()
            try fixtures.writeJPEG(folder.appending(path: "A0.jpg"), withCaptureClock: true, iso: 400, fraction: "0019")
            try fixtures.writeJPEG(folder.appending(path: "A1.jpg"), withCaptureClock: true, iso: 800, fraction: "0011")
            try fixtures.writeJPEG(folder.appending(path: "A2.jpg"), withCaptureClock: true, iso: 100, offset: "+06:45")
            server.open([])
            try await eventually { !server.loading }
            let tab = server.tab
            let ids = tab.visible.map(\.id)
            tab.selection = [ids[1]]
            let focus = tab.focus
            let action = workspace.reviewCommandAction(.sortCaptureTime, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            await tab.dateTask?.value
            #expect(tab.sort == .captured)
            #expect(tab.visible.map(\.id) == [ids[2], ids[1], ids[0]])
            let first = try #require(tab.dates[ids[0]])
            let second = try #require(tab.dates[ids[1]])
            #expect(abs(first.timeIntervalSince(second) - 0.0008) < 0.000001)
            var presets = workspace.saved.reviewSortPresets
            let iso = presets[9]
            workspace.customSortAction(iso, in: tab).perform()
            await tab.customSortTask?.value
            #expect(tab.visible.map(\.id) == [ids[2], ids[0], ids[1]])
            presets[0].primary = "{date}"
            presets[0].secondary = "{iso}"
            try workspace.saveCustomSorts(presets)
            workspace.customSortAction(presets[0], in: tab).perform()
            await tab.customSortTask?.value
            #expect(tab.visible.map(\.id) == [ids[2], ids[0], ids[1]])
            #expect(tab.focus == focus)
            #expect(tab.selection == [ids[1]])
            #expect(await session.cameraBatches.count == 1)
            #expect(await session.previews.isEmpty)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remoteCameraSortBatchesAndCancelsWithoutReadingEditorialFields() async throws {
        try await fixture(count: 27) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 12 }
            await session.holdCamera(true)
            workspace.customSortAction(workspace.saved.reviewSortPresets[6], in: tab).perform()
            let pending = try #require(tab.customSortTask)
            for _ in 0..<100 where await session.cameraBatches.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await session.cameraBatches.map(\.count) == [12])
            workspace.reviewCommandAction(.sortFilename, surfaceMode: .grid).perform()
            await session.holdCamera(false)
            await pending.value
            #expect(tab.sort == .filename)
            #expect(!tab.customSortPending)
            #expect(server.cameraReads.sorted.isEmpty)
            workspace.reviewCommandAction(.sortCaptureTime, surfaceMode: .grid).perform()
            await tab.dateTask?.value
            #expect(await session.cameraBatches.map(\.count) == [12, 12, 12, 3])
            #expect(server.fields.count == 12)
            #expect(tab.dates.count == 27)
            for photo in tab.captures {
                #expect(tab.dates[photo.id] == (photo.primary.created ?? photo.primary.modified))
            }
        }
    }

    @Test func stockISOUsesPairedJPEGAndACustomExpressionUsesPrimaryRAW() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let fixtures = CaptureInfoTests()
            let pair = root.appending(path: "A0.jpg")
            try fixtures.writeJPEG(pair, withCaptureClock: true, iso: 800)
            let preview = try Data(contentsOf: pair)
            var header = Data(repeating: 0, count: 0x94)
            header.replaceSubrange(0..<16, with: "FUJIFILMCCD-RAW ".utf8)
            header.replaceSubrange(0x54..<0x58, with: [0, 0, 0, 0x94])
            header.replaceSubrange(0x58..<0x5c, with: withUnsafeBytes(of: UInt32(preview.count).bigEndian) { Array($0) })
            let directory = UInt32(header.count + preview.count).bigEndian
            header.replaceSubrange(0x5c..<0x60, with: withUnsafeBytes(of: directory) { Array($0) })
            header.replaceSubrange(0x60..<0x64, with: [0, 0, 0, 12])
            // The RAF directory describes a 6000 × 4000 frame. Its JPEG is only 13 × 9.
            let size = Data([0, 0, 0, 1, 1, 0x11, 0, 4, 0x0f, 0xa0, 0x17, 0x70])
            try (header + preview + size).write(to: root.appending(path: "A0.raf"))
            try fixtures.writeJPEG(pair, withCaptureClock: false, iso: 100)
            try fixtures.writeJPEG(root.appending(path: "A1.jpg"), withCaptureClock: false, iso: 400)
            server.open([])
            try await eventually { !server.loading }
            let tab = server.tab
            try #require(tab.visible.map(\.filename) == ["A0.raf", "A1.jpg"])
            let camera = MetadataReadCache.CameraRequest(source: tab.visible[0].primary, includeImageFacts: true,
                                                         leaseID: ObjectIdentifier(tab.lease))
            let info = await server.cameraInfo(for: camera)
            #expect(info[.iso] == "800")
            #expect(info[.dimensions] == "4000 × 6000")
            #expect(info[.captureTime] == "23:02:57.0070 +05:45")
            var presets = workspace.saved.reviewSortPresets
            workspace.customSortAction(presets[9], in: tab).perform()
            await tab.customSortTask?.value
            #expect(tab.visible.first?.filename == "A0.raf")
            presets[0].primary = "{iso}"
            try workspace.saveCustomSorts(presets)
            workspace.customSortAction(presets[0], in: tab).perform()
            await tab.customSortTask?.value
            #expect(tab.visible.first?.filename == "A1.jpg")
            #expect(await session.previews.isEmpty)
        }
    }

    @Test func remoteCropSortUsesFieldPriorityWithoutCameraReads() async throws {
        try await fixture(count: 15) { root, workspace, session, server in
            func packet(_ attributes: String) -> Data {
                Data("""
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" \(attributes)/>
                    </rdf:RDF>
                    """.utf8)
            }
            let sidecar = packet(#"crs:HasCrop="True" crs:CropLeft="0.1" crs:CropTop="0" crs:CropRight="0.8" crs:CropBottom="1""#)
            try sidecar.write(to: root.appending(path: "A0.jpg.xmp"))
            try packet(#"crs:HasCrop="Invalid""#).write(to: root.appending(path: "A1.jpg.xmp"))
            let jpeg = root.appending(path: "A0.jpg")
            var bytes = try Data(contentsOf: jpeg)
            let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet(#"crs:HasCrop="False""#)
            let size = payload.count + 2
            bytes.insert(contentsOf: Data([0xff, 0xe1, UInt8(size >> 8), UInt8(size & 255)]) + payload, at: 2)
            try bytes.write(to: jpeg)
            server.open([])
            try await eventually { !server.loading && server.fields.count == 12 }
            let tab = server.tab
            let first = tab.visible[0].id, invalid = tab.visible[1].id
            for preset in workspace.saved.reviewSortPresets {
                #expect(workspace.customSortAction(preset, in: tab).isEnabled)
            }
            workspace.customSortAction(workspace.saved.reviewSortPresets[5], in: tab).perform()
            try await eventually { server.fields.count == 15 && !tab.customSortPending }
            #expect(server.fields[first]?.hasCrop == true)
            #expect(server.fields[invalid]?.hasCrop == nil)
            #expect(server.fields[invalid]?.problem == nil)
            #expect(tab.visible.first?.id == invalid)
            #expect(tab.visible.last?.id == first)
            workspace.setMetadataReadOrder(.jpegSidecarRAW)
            try await eventually { server.fields[first]?.hasCrop == false && !tab.customSortPending }
            #expect(tab.visible.last?.id != first)
            #expect(await session.cameraBatches.isEmpty)
        }
    }
}
