import Testing
@testable import FrameReviewApp

struct CommandSearchTests {
    @Test(arguments: [
        ("loupe", ShortcutCommand.showPreview),
        ("lightroom loupe view", .showPreview),
        ("IPTC Stationery Pad", .batchTemplate),
        ("Set as Compare Variant", .pinReference),
        ("Survey View", .survey),
        ("Compare Tagged Photos", .survey),
        ("Get Photos From Camera", .ingest),
        ("Actual Pixels", .actualSize),
        ("Recursive", .includeSubfolders),
    ]) func photoAppTermsFindTheirEquivalent(query: String, command: ShortcutCommand) {
        let result = search(query).first
        #expect(result?.command == command)
        #expect(result?.alias != nil)
    }

    @Test func picksDistinguishMarkingFromFiltering() {
        #expect(search("pick").prefix(2).map(\.command) == [.tag, .showTagged])
        #expect(search("show picked").first?.command == .showTagged)
        #expect(search("unflag").first?.command == .untag)
        #expect(search("reject").isEmpty)
        #expect(search("focus mask").isEmpty)
        #expect(search("edit with").isEmpty)
    }

    @Test func shortcutsMatchTheSuppliedSetAndNativeTitlesStayPrimary() {
        let standard = ShortcutPreset.builtIns[0]
        let lightroom = ShortcutPreset.builtIns[2]
        #expect(search("cmd+r", in: standard).first?.command == .showPreview)
        #expect(search("cmd+r", in: lightroom).isEmpty)
        #expect(search("cmd+right arrow", in: lightroom).first?.command == .nextFrame)
        #expect(search("command+option+1", in: standard).first?.command == .showContactSheet)
        #expect(search("E", in: lightroom).first?.command == .showPreview)
        #expect(search("⌘/", in: standard).first?.command == .recheckFolder)
        #expect(search("Preview").first?.command == .showPreview)
        #expect(search("Preview").first?.alias == nil)
        #expect(search("Preview").first?.synonyms == ["Loupe View", "Viewer"])
        #expect(search("Viewer").first?.synonyms == ["Viewer", "Loupe View"])
    }

    private func search(_ query: String, in preset: ShortcutPreset = ShortcutPreset.builtIns[0]) -> [CommandSearch.Result] {
        CommandSearch.results(for: query, among: ShortcutCommand.allCases, bindings: preset.bindings)
    }
}
