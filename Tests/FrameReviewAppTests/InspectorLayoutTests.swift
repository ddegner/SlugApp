import AppKit
import Foundation
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

struct InspectorLayoutTests {
    @Test
    func sharedAndMixedMarksKeepUnratedAndUnreadDistinct() {
        #expect(InspectorSelectionMark([0, 0]) == .shared(0))
        #expect(InspectorSelectionMark([0, 2]) == .mixed)
        #expect(InspectorSelectionMark([0, nil]) == .loading)
        #expect(InspectorSelectionMark([nil, 1, 5]) == .mixed)
        #expect(InspectorSelectionMark(["", "Red"]).status("colors") == "Mixed colors")
        #expect(InspectorSelectionMark([true, false]).status("tags") == "Mixed tags")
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
            (.marks, CGRect(x: 0, y: 415, width: 240, height: 29)),
            (.metadata, CGRect(x: 0, y: 80, width: 240, height: 335)),
            (.photoInfo, CGRect(x: 0, y: 51, width: 240, height: 29)),
        ]
        let upperBody = PaneDragController.dropTarget(for: .marks, at: 350, in: rows)
        let lowerBody = PaneDragController.dropTarget(for: .marks, at: 155, in: rows)
        #expect(upperBody?.item == .metadata && upperBody?.edge == .top)
        #expect(lowerBody?.item == .metadata && lowerBody?.edge == .bottom)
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
}
