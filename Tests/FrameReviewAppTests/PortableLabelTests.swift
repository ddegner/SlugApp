import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct PortableLabelTests {
    @Test func taggedPhotoUsesTheSameLabelForDisplayAndVoiceOver() {
        let store = ReviewMarksStore()
        let entry = store.entry(for: "photo")
        store.setPortableTag(true, for: entry.captureID)
        #expect(entry.accessibilityValue(selected: nil) == "Tagged, Rating unread, No color label")

        store.setLocalMark(LocalMark(label: .amber), for: entry.captureID)
        #expect(entry.displayedLabel == "Yellow")
        #expect(entry.accessibilityValue(selected: true).hasSuffix("Yellow label"))
        store.setLabel(LocalLabel.none.reviewLabel, for: entry.captureID)
        #expect(entry.displayedLabel.isEmpty)
        #expect(entry.accessibilityValue(selected: false).hasSuffix("No color label"))

        store.setLabel(KnownLabel(portable: "None"), for: entry.captureID)
        #expect(LocalLabel.swatchColor(for: entry.displayedLabel) == .systemGray)
        #expect(entry.accessibilityValue(selected: false).hasSuffix("Custom label “None”"))

        #expect(LocalLabel.trash.title == "Black")
        #expect(LocalLabel.trash.portableValue == "Trash")
        for value in ["Trash", "Black"] {
            store.setLabel(KnownLabel(portable: value), for: entry.captureID)
            #expect(entry.displayedColor == .trash)
            #expect(LocalLabel.swatchColor(for: entry.displayedLabel) == .black)
            #expect(entry.accessibilityValue(selected: false).hasSuffix("Black label"))
        }

        let bindings = ShortcutPreset.builtIns[0].bindings
        #expect(CommandSearch.results(for: "black label", among: ShortcutCommand.allCases, bindings: bindings).contains { $0.command == .colorTrash })
        #expect(CommandSearch.results(for: "trash label", among: ShortcutCommand.allCases, bindings: bindings).contains { $0.command == .colorTrash })
        #expect(CommandSearch.results(for: "black filter", among: ShortcutCommand.allCases, bindings: bindings).contains { $0.command == .filterTrash })
    }

    @Test(arguments: ["Trash", "Black"])
    func captionEditsPreserveTheOriginalLabelAndApplyingBlackWritesTrash(_ value: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("Frame")
        _ = try await fixture.writeSidecar(XMPPatch(label: .set(value)), for: image)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        let photo = try #require(tab.captures.first)
        workspace.select(photo.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        #expect(workspace.marksStore.entry(for: photo.id).displayedColor == .trash)
        workspace.updateMetadata(photo) { $0.caption = "Caption only" }
        workspace.saveMetadata(photo)
        await workspace.metadataSaves.drainWrites()
        let saved = try await workspace.metadata.read(photo.sidecar)
        #expect(saved.metadata.label == value)
        #expect(saved.metadata.caption == "Caption only")
        try await #require(workspace.setLabel(.red, surfaceMode: .grid)).value
        try await #require(workspace.setLabel(.trash, surfaceMode: .grid)).value
        let labeled = try await workspace.metadata.read(photo.sidecar)
        #expect(labeled.metadata.label == "Trash")
        #expect(labeled.metadata.caption == "Caption only")
        #expect(workspace.marksStore.entry(for: photo.id).accessibilityValue(selected: true).hasSuffix("Black label"))
    }

    @Test func verifiedSettingAndClearingKeepThePickAndUnsavedCaption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("Frame", embeddedLabel: "Blue")
        let imageBytes = try Data(contentsOf: image)
        _ = try await fixture.writeSidecar(XMPPatch(caption: .set("Original caption")), for: image)
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.close(tab) }
        let selected = try #require(tab.captures.first)
        tab.choose(selected.id, extending: false, toggling: false)
        workspace.toggleReviewTag(surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let capture = try #require(tab.byID[selected.id])
        let initial = try await workspace.metadata.read(capture.sidecar)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        #expect(workspace.reviewLabels[capture.id]?.portable == "Blue")
        #expect(workspace.drafts[capture.id]?.snapshot == initial)

        workspace.updateMetadata(capture) { $0.caption = "Unsaved editorial caption" }
        let setting = try #require(workspace.setLabel(.orange))
        await setting.value
        let set = try await workspace.metadata.read(capture.sidecar)
        #expect(set.hasExplicitLabel)
        #expect(set.metadata.label == "Orange")
        #expect(set.metadata.caption == "Original caption")
        #expect(workspace.drafts[capture.id]?.value.caption == "Unsaved editorial caption")
        #expect(workspace.drafts[capture.id]?.snapshot.version == set.version)
        #expect(workspace.drafts[capture.id]?.isDirty == true)

        let clearing = try #require(workspace.setLabel(.none))
        await clearing.value
        let cleared = try await workspace.metadata.read(capture.sidecar)
        #expect(cleared.hasExplicitLabel)
        #expect(cleared.metadata.label == nil)
        #expect(workspace.reviewLabels[capture.id]?.portable == "")
        #expect(workspace.marksStore.entry(for: capture.id).isTagged)
        #expect(workspace.drafts[capture.id]?.snapshot.version == cleared.version)
        #expect(workspace.drafts[capture.id]?.value.caption == "Unsaved editorial caption")
        #expect(workspace.drafts[capture.id]?.isDirty == true)

        workspace.saveMetadata(capture)
        let save = try #require(workspace.metadataSaves.write(for: capture.id))
        await save.value
        let saved = try await workspace.metadata.read(capture.sidecar)
        #expect(saved.hasExplicitLabel)
        #expect(saved.metadata.label == nil)
        #expect(saved.metadata.caption == "Unsaved editorial caption")
        #expect(workspace.drafts[capture.id]?.isDirty == false)
        #expect(workspace.metadataErrors[capture.id] == nil)
        #expect(workspace.marksStore.entry(for: capture.id).isTagged)
        #expect(try Data(contentsOf: image) == imageBytes)
        if let flush = workspace.flushPendingSaves() {
            #expect(await flush.value)
        }
    }

    @Test func legacyLabelsStayLocalUntilAnExplicitEditAndPortableValuesWin() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.makeJPEG("A")
        let custom = try fixture.makeJPEG("B")
        let cleared = try fixture.makeJPEG("C", embeddedLabel: "Blue")
        _ = try fixture.makeJPEG("D", embeddedLabel: "Desk")
        let customText = "  Desk & café  "
        let customSnapshot = try await fixture.writeSidecar(
            XMPPatch(label: .set(customText), caption: .set("Original caption")), for: custom
        )
        let clearSnapshot = try await fixture.writeSidecar(XMPPatch(label: .clear), for: cleared)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let captures = tab.captures
        try #require(captures.map(\.filename) == ["A.jpg", "B.jpg", "C.jpg", "D.jpg"])
        for capture in captures {
            workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .violet, usesStemID: true), for: capture.id)
        }

        workspace.refresh()
        await tab.scanTask?.value
        #expect(!FileManager.default.fileExists(atPath: captures[0].sidecar.path))
        #expect(workspace.marksStore.localSnapshot[captures[0].id]?.label == .violet)
        workspace.preferences.metadataWriteMode = .sidecar
        tab.choose(captures[0].id, extending: false, toggling: false)
        try await #require(workspace.setLabel(.violet, surfaceMode: .grid)).value
        let new = try await workspace.metadata.read(captures[0].sidecar)
        #expect(new.hasExplicitLabel)
        #expect(new.metadata.label == "Purple")
        #expect(workspace.reviewLabels[captures[0].id]?.portable == "Purple")
        #expect(try await workspace.metadata.read(captures[1].sidecar) == customSnapshot)
        #expect(try await workspace.metadata.readReviewMetadata(for: captures[1]).portableLabel == customText)
        #expect(try await workspace.metadata.read(captures[2].sidecar) == clearSnapshot)
        #expect(try await workspace.metadata.readReviewMetadata(for: captures[2]).portableLabel == "")
        #expect(!FileManager.default.fileExists(atPath: captures[3].sidecar.path))
        #expect(try await workspace.metadata.readReviewMetadata(for: captures[3]).portableLabel == "Desk")
        #expect(workspace.marksStore.localSnapshot[captures[0].id] == LocalMark(picked: true, usesStemID: true))
        await workspace.writeTask?.value
    }

    @Test func viewportAndFullLabelFilterDistinguishCustomTextAndClear() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let custom = try fixture.makeJPEG("A")
        let cleared = try fixture.makeJPEG("B", embeddedLabel: "Red")
        let red = try fixture.makeJPEG("C")
        _ = try fixture.makeJPEG("D")
        _ = try await fixture.writeSidecar(XMPPatch(label: .set("Outside workflow")), for: custom)
        _ = try await fixture.writeSidecar(XMPPatch(label: .clear), for: cleared)
        _ = try await fixture.writeSidecar(XMPPatch(label: .set("Red")), for: red)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let captures = tab.captures
        try #require(captures.map(\.filename) == ["A.jpg", "B.jpg", "C.jpg", "D.jpg"])
        for capture in captures.prefix(2) {
            workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .red, usesStemID: true), for: capture.id)
        }

        await workspace.loadViewportReviewMarks(Array(captures.prefix(2)), in: tab)
        #expect(workspace.reviewLabels[captures[0].id]?.portable == "Outside workflow")
        #expect(workspace.reviewLabels[captures[1].id]?.portable == "")
        #expect(workspace.reviewLabels[captures[2].id] == nil)
        #expect(tab.visible == captures)

        tab.enabledColors = [.red]
        workspace.changeFilters()
        let readAll = try #require(tab.allRatingsTask)
        await readAll.value
        #expect(tab.visible == [captures[2]])
        #expect(workspace.reviewLabels[captures[2].id]?.portable == "Red")
        #expect(!tab.metadataLoading)

        tab.enabledColors = [.none]
        workspace.changeFilters()
        #expect(tab.visible == [captures[1], captures[3]])
        #expect(workspace.marksStore.localSnapshot[captures[0].id]?.picked == true)
        #expect(workspace.marksStore.localSnapshot[captures[1].id]?.picked == true)
        await workspace.focusedMetadataTask?.value
    }

    enum LabelSelection: CaseIterable {
        case focused, anotherFrame, multipleFrames
    }

    @Test(arguments: ReviewMode.allCases, LabelSelection.allCases)
    func clearingASelectedLabelAppliesTheFilterWhenInspectionEnds(mode: ReviewMode, selection: LabelSelection) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for name in ["A", "B", "C", "D"] {
            let image = try fixture.makeJPEG(name)
            _ = try await fixture.writeSidecar(XMPPatch(label: .set("Red")), for: image)
        }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.autoAdvance = false
        tab.enabledColors = [.red]
        workspace.changeFilters()
        await tab.allRatingsTask?.value
        try #require(tab.visible.count == 4)
        if mode == .survey {
            workspace.setPicked(true, for: tab.visible, in: tab, surfaceMode: .grid)
            await workspace.metadataSaves.drainWrites()
            workspace.showSurvey()
        }
        let first = tab.visible[0].id
        let current = tab.visible[1].id
        if mode == .compare { tab.reference = tab.visible[2].id }
        let next = tab.visible[mode == .compare ? 3 : 2].id
        switch selection {
        case .focused:
            tab.choose(current, extending: false, toggling: false)
        case .anotherFrame:
            tab.choose(first, extending: false, toggling: false)
            tab.focus = current
        case .multipleFrames:
            tab.choose(first, extending: false, toggling: false)
            tab.choose(current, extending: false, toggling: true)
        }

        let originalSelection = tab.selection
        let originalAnchor = tab.anchor
        let clear = try #require(workspace.setLabel(.none, surfaceMode: mode))
        await clear.value
        let individual = mode == .preview || mode == .compare
        if individual {
            #expect(tab.focus == current)
            #expect(tab.visible.count == 4)
            #expect(tab.selection == originalSelection)
            #expect(tab.anchor == originalAnchor)
            tab.advance(by: 1, surfaceMode: mode)
        }
        let hidesCurrent = individual || selection != .anotherFrame
        let hidesFirst = !individual && selection != .focused
        let retained: Set<String> = individual && selection != .focused ? [first] : []
        #expect(tab.focus == (hidesCurrent ? next : current))
        #expect(tab.visible.count == (hidesCurrent && hidesFirst ? 2 : 3))
        #expect((tab.position[current] == nil) == hidesCurrent)
        #expect((tab.position[first] == nil) == hidesFirst)
        #expect(tab.selection == retained)
        #expect(tab.anchor == (individual && selection == .anotherFrame ? first : nil))
        #expect(Set(workspace.currentSelection.map(\.id)) == retained)
        if mode == .survey { #expect(tab.survey.frames.count == 4) }
        await workspace.focusedMetadataTask?.value
    }

    private struct Fixture {
        let root: URL
        let photos: URL

        init() throws {
            root = testPrivateDirectory
                .appending(path: "frame-review-portable-label-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func makeJPEG(_ name: String, embeddedLabel: String? = nil) throws -> URL {
            let context = try #require(CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            let image = try #require(context.makeImage())
            let url = photos.appending(path: name + ".jpg")
            let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            if let embeddedLabel {
                let packet = Data("""
                    <x:xmpmeta xmlns:x="adobe:ns:meta/">
                      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="\(embeddedLabel)"/>
                      </rdf:RDF>
                    </x:xmpmeta>
                    """.utf8)
                let tags = try #require(CGImageMetadataCreateFromXMPData(packet as CFData))
                CGImageDestinationAddImageAndMetadata(encoder, image, tags, nil)
            } else {
                CGImageDestinationAddImage(encoder, image, nil)
            }
            try #require(CGImageDestinationFinalize(encoder))
            return url
        }

        func writeSidecar(_ patch: XMPPatch, for image: URL) async throws -> XMPSnapshot {
            let store = XMPStore()
            let url = image.deletingPathExtension().appendingPathExtension("xmp")
            let prior = try await store.read(url)
            return try await store.apply(patch, to: url, expected: prior.version)
        }

        @MainActor
        func open() async throws -> (Workspace, ReviewTab) {
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
            workspace.transferWorkflow.reservations = [:]
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
                tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
            }
            try #require(tab.canWrite)
            return (workspace, tab)
        }
    }
}
