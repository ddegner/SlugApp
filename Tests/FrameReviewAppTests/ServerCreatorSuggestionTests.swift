import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ServerCreatorSuggestionTests {
    @Test func staleSuggestionCannotReplaceAValueOrAnExplicitClear() throws {
        let workspace = testWorkspace()
        workspace.saved.creatorDefaults = CaptionTemplate(credit: "Studio", iptc: [.captionWriter: .set(.text("JS"))])
        let server = ServerReview(workspace: workspace)
        workspace.serverReview = server
        defer { server.stop() }
        let file = RemoteFile(name: "A.jpg", kind: .raster, revision: "v1", bytes: 28, modified: .distantPast)
        let row = RemotePhoto(id: "A", files: [file], ambiguous: false)
        server.writable = true
        server.display(RemoteFolder(path: [], children: [], photos: [row], revision: "one"))
        let id = try #require(server.tab.focused?.id)
        let credit = InspectorField.metadata(.credit)
        func suggestion() -> CreatorSuggestion? { CreatorSuggestion(credit, server: server, photoID: id) }

        #expect(suggestion() == nil)
        server.fields[id] = RemoteFields()
        let offered = try #require(suggestion())
        #expect(!server.dirty)
        server.writable = false
        #expect(suggestion() == nil)
        offered.apply(to: server, photoID: id, mode: .grid)
        #expect(!server.dirty)

        server.writable = true
        server.fields[id]?.values.credit = "Agency"
        #expect(suggestion() == nil)
        offered.apply(to: server, photoID: id, mode: .grid)
        #expect(!server.dirty)
        server.editFromDetails(credit, value: nil, keys: [id], mode: .grid)
        #expect(suggestion() == nil)
        offered.apply(to: server, photoID: id, mode: .grid)
        #expect(server.draft.edits[credit] == .clear)

        let writer = InspectorField.iptc(.captionWriter)
        let other = try #require(CreatorSuggestion(writer, server: server, photoID: id))
        other.apply(to: server, photoID: id, mode: .grid)
        #expect(server.draft.checkedEdits == [credit: .clear, writer: .set(.text("JS"))])
    }
}
