import AppKit
import Foundation
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

struct InspectorLayoutTests {
    @Test
    func sharedEditorExcludesMarksAndReordersOnlyEditorialFields() {
        var layout = InspectorLayout()
        let marks: [InspectorField] = [.metadata(.label), .iptc(.photoMechanicTag), .iptc(.photoMechanicColorClass)]
        for field in marks {
            layout.setShown(true, field: field, section: .metadata)
            layout.moveField(field, before: .metadata(.headline), in: .metadata)
        }
        let editorial = layout.fields(in: .metadata, editorialOnly: true)
        #expect(editorial == [.metadata(.caption), .metadata(.headline), .metadata(.keywords)])
        #expect(Set(InspectorField.editorialFields).isDisjoint(with: marks))
        layout.moveFields(fromOffsets: [1], toOffset: 0, in: .metadata, editorialOnly: true)
        #expect(layout.fields(in: .metadata, editorialOnly: true) == [editorial[1], editorial[0], editorial[2]])
        #expect(layout.metadataFields == [editorial[1]] + marks + [editorial[0], editorial[2]])
    }

    @MainActor
    @Test func inspectorIPTCEditorsReserveTheSameSpaceForMissingAndLoadedValues() {
        let longText = Array(repeating: "A long photo description.", count: 50).joined(separator: " ")
        let records = (1...12).map { IPTCRecord(fields: [.licensorName: .text("Licensor \($0)")]) }

        func height(field: IPTCField, value: IPTCValue?) -> CGFloat {
            NSHostingView(rootView: IPTCFieldsEditor(value: { _ in value }, edit: { _, _ in },
                                                     visibleField: field, reservesInputSpace: true)
                .disabled(value == nil)
                .frame(width: 278)).fittingSize.height
        }

        let textHeight = height(field: .altText, value: nil)
        let recordsHeight = height(field: .licensors, value: nil)
        #expect(textHeight > 0)
        #expect(recordsHeight >= 100)
        #expect(height(field: .altText, value: .text(longText)) == textHeight)
        #expect(height(field: .licensors, value: .records(records)) == recordsHeight)
    }

    @MainActor @Test func expandedSectionsAcceptDropsAcrossTheirFullHeight() {
        let rows: [(InspectorSection, CGRect)] = [
            (.marks, CGRect(x: 0, y: 0, width: 240, height: 29)),
            (.metadata, CGRect(x: 0, y: 29, width: 240, height: 335)),
            (.photoInfo, CGRect(x: 0, y: 364, width: 240, height: 29)),
        ]
        let upperBody = PaneDragController.dropTarget(for: .marks, at: 94, in: rows)
        let midpoint = PaneDragController.dropTarget(for: .marks, at: 196.5, in: rows)
        let lowerBody = PaneDragController.dropTarget(for: .marks, at: 289, in: rows)
        let selfDrop = PaneDragController.dropTarget(for: .marks, at: 15, in: rows)
        #expect(upperBody?.item == .metadata && upperBody?.edge == .top)
        #expect(midpoint?.item == .metadata && midpoint?.edge == .top)
        #expect(lowerBody?.item == .metadata && lowerBody?.edge == .bottom)
        #expect(selfDrop == nil)
    }

    @MainActor @Test func sectionEdgeSnappingPrefersUpperSectionOnTiedGapDistance() {
        let rows: [(InspectorSection, CGRect)] = [
            (.marks, CGRect(x: 0, y: 0, width: 240, height: 29)),
            (.photoInfo, CGRect(x: 0, y: 49, width: 240, height: 29)),
        ]
        // Gap spans Y = 29..<49; midpoint Y = 39 is equidistant from both sections, preferring smaller minY.
        let tied = PaneDragController.dropTarget(for: .metadata, at: 39, in: rows, snapToSectionEdges: true)
        let lower = PaneDragController.dropTarget(for: .metadata, at: 45, in: rows, snapToSectionEdges: true)
        #expect(tied == PaneDragController.Target(item: .marks, edge: .bottom))
        #expect(lower == PaneDragController.Target(item: .photoInfo, edge: .top))
    }

    @MainActor @Test func spanningSectionUnionTracksMembersAndRejectsDropsOutsideViewport() {
        let drag = PaneDragController<String>()
        var drops: [(source: String, destination: String, edge: VerticalEdge)] = []
        drag.setViewport(CGRect(x: 0, y: 0, width: 220, height: 300))
        drag.register(item: "open", isEnabled: true, spansListSection: true) { source, edge in
            drops.append((source, "open", edge))
        }
        drag.register(item: "favorites", isEnabled: true, spansListSection: true) { source, edge in
            drops.append((source, "favorites", edge))
        }
        drag.updateGeometry(CGRect(x: 0, y: 0, width: 220, height: 29), for: "open", spansListSection: true)
        drag.setMemberFrame(CGRect(x: 8, y: 30, width: 204, height: 24), for: "open", member: AnyHashable("row-1"))
        drag.setMemberFrame(CGRect(x: 8, y: 54, width: 204, height: 24), for: "open", member: AnyHashable("row-2"))
        drag.updateGeometry(CGRect(x: 0, y: 90, width: 220, height: 29), for: "favorites", spansListSection: true)
        drag.setMemberFrame(CGRect(x: 8, y: 120, width: 204, height: 24), for: "favorites", member: AnyHashable("fav-1"))

        #expect(drag.resolvedFrame(for: "open") == CGRect(x: 0, y: 0, width: 220, height: 78))

        let outside = UUID()
        drag.begin("favorites", session: outside, window: nil)
        drag.track("favorites", session: outside, at: CGPoint(x: 100, y: 65))
        #expect(drag.target == PaneDragController.Target(item: "open", edge: .bottom))
        drag.finish("favorites", session: outside, at: CGPoint(x: 100, y: 340))
        #expect(drops.isEmpty)

        drag.removeMemberFrame(for: "open", member: AnyHashable("row-2"))
        #expect(drag.resolvedFrame(for: "open") == CGRect(x: 0, y: 0, width: 220, height: 54))

        let inside = UUID()
        drag.begin("favorites", session: inside, window: nil)
        drag.finish("favorites", session: inside, at: CGPoint(x: 100, y: 40))
        #expect(drops.count == 1)
        #expect(drops[0].source == "favorites" && drops[0].destination == "open" && drops[0].edge == .bottom)
    }

    @MainActor @Test func offsetPaneUsesWindowCoordinatesForDropsAndLocalCoordinatesForTheIndicator() {
        let drag = PaneDragController<String>()
        drag.setViewport(CGRect(x: 700, y: 40, width: 220, height: 300))
        drag.register(item: "folders", isEnabled: true, spansListSection: true) { _, _ in }
        drag.updateGeometry(CGRect(x: 725, y: 52, width: 170, height: 30), for: "folders", spansListSection: true)
        let session = UUID()
        drag.begin("favorites", session: session, window: nil)
        defer { drag.cancel() }
        drag.track("favorites", session: session, at: CGPoint(x: 760, y: 60))
        #expect(drag.target == PaneDragController.Target(item: "folders", edge: .top))
        #expect(drag.indicatorFrame == CGRect(x: 25, y: 12, width: 170, height: 30))
        drag.track("favorites", session: session, at: CGPoint(x: 60, y: 20))
        #expect(drag.target == nil)
        #expect(drag.indicatorFrame == nil)
    }

    @MainActor @Test func paneDragScrollDeltaFollowsYDownViewportEdges() {
        let viewport = CGRect(x: 0, y: 0, width: 240, height: 200)
        #expect(PaneDragController<InspectorSection>.scrollDelta(at: CGPoint(x: 80, y: 8), in: viewport) < 0)
        #expect(PaneDragController<InspectorSection>.scrollDelta(at: CGPoint(x: 80, y: 192), in: viewport) > 0)
        #expect(PaneDragController<InspectorSection>.scrollDelta(at: CGPoint(x: 80, y: 100), in: viewport) == 0)
        #expect(PaneDragController<InspectorSection>.scrollDelta(at: CGPoint(x: 80, y: -40), in: viewport) == 0)
        #expect(PaneDragController<InspectorSection>.scrollDelta(at: CGPoint(x: 80, y: 240), in: viewport) == 0)
    }

    @Test func movesSectionsInDisplayOrderAndIgnoresInvalidMoves() {
        var layout = InspectorLayout()
        #expect(layout.order == [.marks, .metadata, .photoInfo, .histogram])

        layout.move([.histogram, .marks, .marks], before: .metadata)
        #expect(layout.order == [.marks, .histogram, .metadata, .photoInfo])

        layout.move([.marks, .histogram], before: .histogram)
        layout.move([], before: .metadata)
        layout.step(.marks, by: -1)
        layout.step(.photoInfo, by: 1)
        #expect(layout.order == [.marks, .histogram, .metadata, .photoInfo])

        layout.move([.histogram], before: nil)
        layout.step(.photoInfo, by: -1)
        #expect(layout.order == [.marks, .photoInfo, .metadata, .histogram])
    }

    @Test func oldReviewPreferencesAndCustomizedInspectorRoundTrip() throws {
        let legacy = Data(#"{"autoAdvance":false,"thumbnailSize":202,"showInspector":false,"preferPairedJPEG":false}"#.utf8)
        var preferences = try JSONDecoder().decode(ReviewPreferences.self, from: legacy)
        #expect(!preferences.autoAdvance)
        #expect(preferences.thumbnailSize == 202)
        #expect(!preferences.showInspector)
        #expect(!preferences.preferPairedJPEG)
        #expect(preferences.inspectorLayout == nil)

        var layout = InspectorLayout()
        layout.move([.metadata], before: .marks)
        layout.move([.photoInfo], before: .metadata)
        layout.setExpanded(true, section: .histogram)
        layout.setExpanded(false, section: .metadata)
        layout.setShown(true, field: .metadata(.headline), section: .photoInfo)
        layout.setShown(true, field: .iptc(.licensors), section: .metadata)
        layout.setPinned(true, field: .metadata(.headline))
        preferences.inspectorLayout = layout

        let data = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(ReviewPreferences.self, from: data)
        #expect(restored == preferences)
        #expect(restored.inspectorLayout?.order == [.photoInfo, .metadata, .marks, .histogram])
    }

    @Test func fieldVisibilityIsIndependentAcrossBothSections() {
        var layout = InspectorLayout()
        let field = InspectorField.iptc(.licensors)
        let cameraFact = InspectorField.capture(.shutterSpeed)

        layout.setShown(true, field: field, section: .photoInfo)
        layout.setShown(true, field: field, section: .photoInfo)
        #expect(layout.fields(in: .photoInfo).filter { $0 == field }.count == 1)
        #expect(!layout.fields(in: .metadata).contains(field))

        layout.setShown(true, field: field, section: .metadata)
        layout.setShown(true, field: cameraFact, section: .metadata)
        layout.setShown(false, field: field, section: .photoInfo)
        #expect(!layout.fields(in: .photoInfo).contains(field))
        #expect(layout.fields(in: .metadata).contains(field))
        #expect(layout.fields(in: .photoInfo).contains(cameraFact))
        #expect(layout.fields(in: .metadata).contains(cameraFact))
        layout.setShown(false, field: cameraFact, section: .metadata)
        #expect(layout.fields(in: .photoInfo).contains(cameraFact))
        #expect(!layout.fields(in: .metadata).contains(cameraFact))
    }

    @Test func summarySupportsUpToThreeVisiblePhotoInfoFields() {
        var layout = InspectorLayout()
        let date = InspectorField.capture(.captureDate)
        let time = InspectorField.capture(.captureTime)
        let iso = InspectorField.capture(.iso)
        let headline = InspectorField.metadata(.headline)
        #expect(layout.summaryFields == [date, time])

        layout.setPinned(true, field: headline)
        #expect(!layout.canPin(headline))
        #expect(layout.summaryFields == [date, time])
        layout.setPinned(true, field: iso)
        layout.setPinned(true, field: iso)
        #expect(layout.canPin(iso))

        layout.setShown(true, field: headline, section: .photoInfo)
        layout.setPinned(true, field: headline)
        #expect(!layout.canPin(headline))
        #expect(layout.summaryFields == [date, time, iso])

        layout.setShown(false, field: date, section: .photoInfo)
        #expect(layout.canPin(headline))
        layout.setPinned(true, field: headline)
        layout.setShown(false, field: headline, section: .metadata)
        #expect(layout.summaryFields == [time, iso, headline])
        layout.setShown(false, field: headline, section: .photoInfo)
        #expect(layout.summaryFields == [time, iso])
    }

    @Test func photoInfoAndSummaryReadTheSuppliedDraftAndFormatTypedValues() throws {
        var layout = InspectorLayout()
        let headline = InspectorField.metadata(.headline)
        let city = InspectorField.iptc(.city)
        let blank = InspectorField.metadata(.credit)
        for field in layout.summaryFields { layout.setPinned(false, field: field) }
        for field in [headline, city, blank] {
            layout.setShown(true, field: field, section: .photoInfo)
            layout.setPinned(true, field: field)
        }

        let source = try #require(IPTCField.digitalSourceType.controlledValues.first)
        let baseline = XMPMetadata(headline: "Published caption", keywords: ["Cambridge", "", "MA"], credit: " ",
                                   iptc: [.city: .text("Boston"), .digitalSourceType: .text(source.uri),
                                          .licensors: .records([IPTCRecord(fields: [.licensorName: .text("First")]),
                                                                 IPTCRecord(fields: [.licensorName: .text("Second")])])])
        var draft = baseline
        draft.headline = "Updated  headline\nacross lines"
        draft.iptc[.city] = .text("Cambridge")

        #expect(headline.value(captureInfo: .empty, metadata: draft) == draft.headline)
        #expect(city.value(captureInfo: .empty, metadata: draft) == "Cambridge")
        #expect(layout.summary(captureInfo: .empty, metadata: baseline) == "Published caption · Boston")
        #expect(layout.summary(captureInfo: .empty, metadata: draft) == "Updated headline across lines · Cambridge")
        #expect(InspectorField.metadata(.keywords).value(captureInfo: .empty, metadata: draft) == "Cambridge, MA")
        #expect(InspectorField.iptc(.digitalSourceType).value(captureInfo: .empty, metadata: draft) == source.label)
        let licensorName = IPTCRecordField.licensorName.title
        #expect(InspectorField.iptc(.licensors).value(captureInfo: .empty, metadata: draft)
                == "\(licensorName): First\n\(licensorName): Second")
    }

    @Test(arguments: [InspectorSection.photoInfo, .metadata])
    func fieldChooserOffsetMovesPreserveOrderNoOpsPinsAndPersistence(section: InspectorSection) throws {
        var layout = InspectorLayout()
        if section == .metadata {
            layout.setShown(true, field: .metadata(.creator), section: .metadata)
        }
        let original = layout.fields(in: section)
        try #require(original.count >= 4)

        // No-op moves and out-of-range offsets leave order untouched.
        layout.moveFields(fromOffsets: IndexSet(integer: 1), toOffset: 1, in: section)
        layout.moveFields(fromOffsets: IndexSet(integer: 1), toOffset: 2, in: section)
        layout.moveFields(fromOffsets: IndexSet(integer: 99), toOffset: 0, in: section)
        #expect(layout.fields(in: section) == original)

        // Move first to end, then last back to start.
        layout.moveFields(fromOffsets: IndexSet(integer: 0), toOffset: original.count + 5, in: section)
        #expect(layout.fields(in: section).last == original[0])
        layout.moveFields(fromOffsets: IndexSet(integer: original.count - 1), toOffset: -2, in: section)
        #expect(layout.fields(in: section) == original)

        // Move index 2 before index 0 and verify persistence round-trip & Summary pin preservation.
        layout.moveFields(fromOffsets: IndexSet(integer: 2), toOffset: 0, in: section)
        let reordered = layout.fields(in: section)
        #expect(reordered[0] == original[2])
        if section == .photoInfo {
            #expect(layout.summaryFields == [.capture(.captureDate), .capture(.captureTime)])
            layout.setShown(false, field: .capture(.captureDate), section: .photoInfo)
            #expect(layout.summaryFields == [.capture(.captureTime)])
        }

        var preferences = ReviewPreferences()
        preferences.inspectorLayout = layout
        let restored = try JSONDecoder().decode(ReviewPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(restored.inspectorLayout?.fields(in: section) == layout.fields(in: section))
    }

    @MainActor @Test func photoInfoChooserRendersNativeReorderableListAtCompactRowDensity() async throws {
        let section = InspectorSection.photoInfo
        _ = NSApplication.shared
        var layout = InspectorLayout()
        let binding = Binding(get: { layout }, set: { layout = $0 })
        let host = NSHostingController(rootView: InspectorFieldChooser(layout: binding))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 720, height: 640))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.orderBack(nil)
        defer { window.close() }

        func findTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap(findTable(in:)).first
        }

        var table: NSTableView?
        for _ in 0..<25 {
            host.view.layoutSubtreeIfNeeded()
            if let found = findTable(in: host.view), found.numberOfRows == layout.fields(in: section).count {
                table = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let foundTable = try #require(table)
        #expect(foundTable.numberOfRows == layout.fields(in: section).count)
        #expect(foundTable.enclosingScrollView != nil)
        let firstRowHeight = foundTable.rect(ofRow: 0).height
        #expect(firstRowHeight >= 24 && firstRowHeight <= 32)
    }
}
