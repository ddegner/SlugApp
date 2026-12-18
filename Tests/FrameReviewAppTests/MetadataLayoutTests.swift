import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct MetadataLayoutTests {
    @Test func copyUsesUnsavedEditsInEveryDirectionAndDoesNotLinkTheLayouts() {
        let layouts = testWorkspace().metadataLayouts
        for source in MetadataLocation.allCases {
            for destination in MetadataLocation.allCases where destination != source {
                var visit = MetadataLayoutDraft(location: source, layouts: layouts)
                visit.update { $0.place(.iptc(.altText), in: .assignment, before: $0.assignment.first) }
                if source == .batch { visit.update { $0.place(.rating, in: .savedDefaults) } }
                let original = visit.current
                visit.location = destination
                let skipped = visit.copy(from: original)
                let shown = original.shown.filter(destination.supports)
                #expect(visit.current.shown == shown)
                #expect(skipped == original.shown.count - shown.count)
                if source == .creator || destination == .creator {
                    #expect(visit.current.savedDefaults.isEmpty)
                } else {
                    #expect(visit.current.assignment == original.assignment.filter(destination.supports))
                }
                visit.update { $0.place(.iptc(.altText), in: nil) }
                #expect(visit.layouts[source] == original)
                visit.undo()
                #expect(visit.current.shown == shown)
                visit.redo()
                #expect(!visit.current.shown.contains(.iptc(.altText)))
                visit.location = source
                #expect(visit.current == original)
                #expect(visit.canUndo && !visit.canRedo)
            }
        }
    }

    @Test func movingAndHidingSurviveRelaunchWithoutAffectingPhotoInfoOrTemplates() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = testWorkspace(supportDirectory: root)
        let info = InspectorLayout()
        first.preferences.inspectorLayout = info
        let original = first.metadataLayouts
        var visit = MetadataLayoutDraft(location: .details, layouts: original)
        visit.update { $0.place(.iptc(.city), in: .assignment, before: .common(.caption)) }
        visit.update { $0.place(.common(.headline), in: .savedDefaults) }
        visit.update { $0.place(.common(.keywords), in: nil) }
        #expect(visit.current.assignment == [.iptc(.city), .common(.caption)])
        #expect(visit.current.savedDefaults.last == .common(.headline))
        #expect(Set(visit.current.shown).count == visit.current.shown.count)
        visit.location = .batch
        visit.update { $0 = .init(assignment: [], savedDefaults: []) }
        #expect(first.metadataLayouts == original)
        first.saveMetadataLayouts(visit)
        let second = testWorkspace(supportDirectory: root)
        #expect(second.metadataLayouts == visit.layouts)
        #expect(second.preferences.inspectorLayout == info)
        #expect(second.metadataLayout(for: .batch).shown.isEmpty)
        #expect(second.templateLibrary.current == first.templateLibrary.current)
        #expect(second.metadataLayout(for: .creator).assignment == IngestMetadataPresets.defaultsFields)
    }

    @Test func layoutChangesPreserveDraftRulesAndRequireReviewForANewHiddenClear() {
        let workspace = testWorkspace()
        let draft = EditorialMetadataDraft()
        draft.edit(.metadata(.headline), value: .text("Desk"))
        draft.edit(.iptc(.altText), value: .text("First"))
        let shown = Set(workspace.metadataLayout(for: .batch).inspectorRows(editorialOnly: true))
        draft.setAll(false, within: shown)
        draft.setAll(true, within: shown)
        #expect(draft.checked == [.metadata(.headline)])
        draft.setChecked(true, for: .iptc(.altText))
        #expect(workspace.needsHiddenReview(draft))
        draft.acceptedHiddenChanges = workspace.hiddenChanges(for: draft)
        draft.edit(.metadata(.headline), value: .text("Another visible value"))
        #expect(!workspace.needsHiddenReview(draft))
        draft.edit(.iptc(.altText), value: nil, original: .mixed)
        #expect(workspace.needsHiddenReview(draft))
        #expect(workspace.hiddenChanges(for: draft).items.first?.action == "Will clear")
        draft.setChecked(false, for: .iptc(.altText))
        #expect(!workspace.needsHiddenReview(draft))
        #expect(draft.patch.iptc[.altText] == nil)
    }

    @Test func automaticExtendedCatalogUsesShortDefaultsButKeepsDeliberatelyMovedRows() throws {
        let workspace = testWorkspace()
        var sidebar = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(InspectorLayout())) as? [String: Any])
        var catalog = InspectorMetadataField.allCases.map(InspectorField.metadata)
            + IPTCField.allCases.filter { $0.group != .review }.map(InspectorField.iptc)
        func migrate() throws {
            sidebar["extendedMetadataOrder"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog))
            workspace.preferences.inspectorLayout = try JSONDecoder().decode(
                InspectorLayout.self, from: JSONSerialization.data(withJSONObject: sidebar)
            )
        }
        try migrate()
        for location in [MetadataLocation.details, .batch, .paste] {
            #expect(workspace.metadataLayout(for: location) == location.initial)
        }
        catalog.removeAll { $0 == .iptc(.altText) }
        catalog.insert(.iptc(.altText), at: 0)
        try migrate()
        #expect(workspace.metadataLayout(for: .details).savedDefaults.first == .iptc(.altText))
        #expect(!workspace.metadataLayout(for: .details).shown.contains(.iptc(.licensors)))
    }

    @Test func olderSidebarAndIngestLayoutsSeedIndependentEditors() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = MetadataTemplateLayout(assignment: [.iptc(.category)], savedDefaults: [.common(.caption)])
        var saved = SavedWorkspace()
        saved.ingestOptions = IngestOptions(metadataLayout: legacy)
        saved.creatorDefaultsOrder = [.common(.credit), .common(.creator)]
        try JSONEncoder().encode(saved).write(to: root.appending(path: "Workspace.json"))
        var sidebar = InspectorLayout()
        sidebar.setShown(true, field: .iptc(.altText), section: .metadata)
        let workspace = testWorkspace(supportDirectory: root)
        workspace.preferences.inspectorLayout = sidebar
        for location in [MetadataLocation.details, .batch, .paste] {
            #expect(workspace.metadataLayout(for: location).assignment.contains(.iptc(.altText)))
        }
        #expect(workspace.metadataLayout(for: .creator).assignment == saved.creatorDefaultsOrder)
        #expect(workspace.metadataLayout(for: .ingest) == legacy)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        defer { workspace.cancelTransferDraft(draft) }
        #expect(workspace.loadIngestTemplate(.named(IngestMetadataPresets.freelance.id), in: draft))
        #expect(workspace.metadataLayout(for: .ingest) == legacy)
        let rules = workspace.ingestMetadataRules(for: draft)
        var visit = MetadataLayoutDraft(location: .ingest, layouts: workspace.metadataLayouts)
        visit.copy(from: MetadataLocation.creator.initial)
        workspace.saveMetadataLayouts(visit)
        #expect(workspace.ingestMetadataRules(for: draft).preparation.patch == rules.preparation.patch)
        #expect(workspace.ingestMetadataRules(for: draft).gpsFields == rules.gpsFields)
    }
}
