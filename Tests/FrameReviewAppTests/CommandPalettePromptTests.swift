import AppKit
import FrameReviewCore
import PDFKit
import Testing
@testable import FrameReviewApp

struct CommandPalettePromptTests {
    @Test func welcomeRunsOnceAndEachViewCyclesIndependently() throws {
        let suite = "CommandPaletteTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(CommandPalettePrompt.next(in: nil, defaults: defaults) == CommandPalettePrompt.welcome)
        let reopened = try #require(UserDefaults(suiteName: suite))
        let views: [ReviewMode?] = [nil, .grid, .preview, .compare, .survey]
        for view in views {
            let prompts = CommandPalettePrompt.prompts(in: view)
            #expect(CommandPalettePrompt.next(in: view, defaults: reopened) == prompts.first)
        }
        for view in views {
            let prompts = CommandPalettePrompt.prompts(in: view)
            for expected in prompts.dropFirst() {
                #expect(CommandPalettePrompt.next(in: view, defaults: reopened) == expected)
            }
            #expect(CommandPalettePrompt.next(in: view, defaults: reopened) == prompts.first)
        }
    }

    @Test @MainActor func tipsFitAndUseTheSameTitleAndKeyAsTheResultRow() throws {
        let workspace = testWorkspace()
        let views: [ReviewMode?] = [nil, .grid, .preview, .compare, .survey]
        let prompts = [CommandPalettePrompt.welcome] + views.flatMap(CommandPalettePrompt.prompts)
        let font = NSFont.preferredFont(forTextStyle: .title2)
        for preset in ShortcutPreset.builtIns {
            try workspace.shortcutLibrary.selectPreset(preset.id)
            for prompt in prompts {
                let text = prompt.text(in: workspace)
                let width = (text as NSString).size(withAttributes: [.font: font]).width
                #expect(width <= 400, "\(text) needs \(width) points")
                guard case let .command(command, _, _) = prompt else { continue }
                #expect(command != .printKeyboardShortcuts)
                let title = command.searchVocabulary.title
                let key = preset.bindings[command].map { " (\($0.displayLabel))" } ?? ""
                #expect(text.contains(title + key))
                let matches = CommandSearch.results(for: title, among: ShortcutCommand.allCases, bindings: preset.bindings)
                #expect(matches.first?.command == command, "\(title) in \(preset.name)")
            }
        }
    }

    @Test @MainActor func sameTipReflectsChangedAndClearedShortcuts() throws {
        let workspace = testWorkspace()
        let library = workspace.shortcutLibrary
        let prompt = CommandPalettePrompt.command(.compareVertically, lead: "Two landscapes?")
        #expect(CommandPalettePrompt.prompts(in: .compare).contains(prompt))
        #expect(prompt.text(in: workspace) == "Two landscapes? Compare Vertically (V)")
        try library.changeActiveBinding(ShortcutChord(key: "b", modifiers: [.option, .command]),
                                        for: .compareVertically, in: library.activePresetID)
        #expect(prompt.text(in: workspace) == "Two landscapes? Compare Vertically (⌥⌘B)")
        try library.setBinding(nil, for: .compareVertically, in: library.activePresetID)
        #expect(prompt.text(in: workspace) == "Two landscapes? Compare Vertically")
    }

    @Test @MainActor func shortcutGuideIsTheOnePagePhotoReviewCard() throws {
        let workspace = testWorkspace()
        try workspace.shortcutLibrary.selectPreset("lightroom-classic")
        for mode in ReviewMode.allCases {
            #expect(workspace.reviewCommandAction(.printKeyboardShortcuts, surfaceMode: mode).isEnabled)
        }
        let url = try #require(AppMetadata.shortcutGuideURL)
        let guide = try #require(PDFDocument(url: url))
        #expect(guide.pageCount == 1)
        #expect(guide.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 612, height: 792))
        let text = try #require(guide.string).filter { !$0.isWhitespace }
        #expect(text.hasPrefix("⌘KFindanycommand"))
        #expect(text.contains("⇧ZZoomtoeye"))
        #expect(text.contains("⌘RRenameselection"))
        #expect(text.contains("⇧⌘ECopyphotostoafolder"))
        #expect(text.hasSuffix("⌘EExport"))
    }
}
