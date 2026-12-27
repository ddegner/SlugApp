import Testing
@testable import FrameReviewApp

struct ReviewKeyRouterTests {
    @Test func olderExportAliasesAlwaysOpenThePrimaryDestination() {
        for preset in ShortcutPreset.builtIns {
            let expected: ShortcutChord? = switch preset.id {
            case "capture-one": .init(key: "d", modifiers: [.command, .shift])
            case "lightroom-classic": nil
            default: .init(key: "x", modifiers: [.command, .control])
            }
            let alias = preset.alternateExportShortcut
            #expect(alias == expected)
            if let alias {
                for surface in [ReviewKeySurface.grid, .canvas, .filmstrip] {
                    let keys = ReviewKeyContext(surface: surface, alternateExportShortcut: alias, bindings: preset.bindings)
                    #expect(ReviewKeyRouter.route(.init(chord: alias), in: keys) == .intent(.command(.exportPrimaryDestination)))
                    #expect(ReviewKeyRouter.route(.init(chord: alias, repeating: true), in: keys) == .consumed)
                }
            }
            let custom = ShortcutPreset(id: "test", name: "Custom", basePresetID: preset.id, isBuiltIn: false,
                                        bindings: preset.bindings)
            #expect(custom.alternateExportShortcut == nil)
        }
    }

    private func context(_ surface: ReviewKeySurface) -> ReviewKeyContext {
        ReviewKeyContext(surface: surface, bindings: ShortcutPreset.builtIns[0].bindings)
    }

    @Test func spaceOnlyTogglesSelectionOnThumbnailGridsAndRespectsTheActiveBinding() {
        let space = ReviewKeyEvent(chord: .init(key: "space"))
        for surface in [ReviewKeySurface.grid, .lightTable] {
            var keys = context(surface)
            #expect(ReviewKeyRouter.route(space, in: keys) == .intent(.command(.toggleFocusedSelection)))
            #expect(ReviewKeyRouter.route(.init(chord: space.chord, repeating: true), in: keys) == .consumed)
            let replacement = ReviewKeyEvent(chord: .init(key: "k"))
            keys.bindings[.toggleFocusedSelection] = replacement.chord
            #expect(ReviewKeyRouter.route(space, in: keys) == .ignored)
            #expect(ReviewKeyRouter.route(replacement, in: keys) == .intent(.command(.toggleFocusedSelection)))
        }
        for surface in [ReviewKeySurface.canvas, .filmstrip, .folders, .find, .toolbar, .metadata] {
            #expect(ReviewKeyRouter.route(space, in: context(surface)) == .ignored)
        }
    }

    @Test(arguments: ["\r", "\u{3}"])
    func returnInspectsOnlyTheCurrentThumbnailAndLeavesOtherRespondersAlone(_ key: String) {
        let enter = ReviewKeyEvent(chord: .init(key: key))
        for surface in [ReviewKeySurface.grid, .lightTable, .canvas, .filmstrip, .metadata, .find, .folders, .toolbar] {
            var keys = context(surface)
            #expect(ReviewKeyRouter.route(enter, in: keys) == .ignored)
            keys.hasFocusedPhoto = true
            let grid = surface == .grid || surface == .lightTable
            #expect(ReviewKeyRouter.route(enter, in: keys) == (grid ? .intent(.inspectCurrentPhoto) : .ignored))
            #expect(ReviewKeyRouter.route(.init(chord: enter.chord, repeating: true), in: keys) == (grid ? .consumed : .ignored))
            keys.awaitingPasteFocus = true
            let photo = grid || surface == .canvas || surface == .filmstrip
            #expect(ReviewKeyRouter.route(enter, in: keys) == (photo ? .intent(.command(.saveMetadata)) : .ignored))
            #expect(ReviewKeyRouter.route(.init(chord: enter.chord, repeating: true), in: keys) == (photo ? .consumed : .ignored))
            keys.composing = true
            #expect(ReviewKeyRouter.route(enter, in: keys) == .ignored)
            keys.composing = false
            keys.blocked = true
            #expect(ReviewKeyRouter.route(enter, in: keys) == .ignored)
        }
    }

    @Test func exportLettersOnlyActOnPhotosAndNeverRepeat() {
        let keys: [(ShortcutChord, ShortcutCommand)] = [
            (.init(key: "e"), .exportPhotos), (.init(key: "e", modifiers: .shift), .exportPrimaryDestination),
        ]
        for (chord, command) in keys {
            for surface in [ReviewKeySurface.grid, .canvas, .filmstrip] {
                #expect(ReviewKeyRouter.route(.init(chord: chord), in: context(surface)) == .intent(.command(command)))
                #expect(ReviewKeyRouter.route(.init(chord: chord, repeating: true), in: context(surface)) == .consumed)
            }
            for surface in [ReviewKeySurface.metadata, .find, .folders, .toolbar] {
                #expect(ReviewKeyRouter.route(.init(chord: chord), in: context(surface)) == .ignored)
            }
        }
    }

    @Test func reviewViewKeysUseTheActiveSetOnPhotoSurfacesOnly() {
        for surface in [ReviewKeySurface.grid, .canvas, .filmstrip] {
            var keys = context(surface)
            for (key, command) in [("r", ShortcutCommand.showPreview), ("g", .showContactSheet),
                                   ("h", .compareHorizontally), ("v", .compareVertically)] {
                let chord = ShortcutChord(key: key)
                #expect(ReviewKeyRouter.route(.init(chord: chord), in: keys) == .intent(.command(command)))
                #expect(ReviewKeyRouter.route(.init(chord: chord, repeating: true), in: keys) == .consumed)
                var blocked = keys
                blocked.blocked = true
                #expect(ReviewKeyRouter.route(.init(chord: chord), in: blocked) == .ignored)
            }
            keys.bindings[.compareHorizontally] = .init(key: "b")
            #expect(ReviewKeyRouter.route(.init(chord: .init(key: "h")), in: keys) == .ignored)
            #expect(ReviewKeyRouter.route(.init(chord: .init(key: "b")), in: keys) == .intent(.command(.compareHorizontally)))
        }
    }

    @Test func folderAndTextOwnersKeepNavigationKeys() {
        for surface in [ReviewKeySurface.folders, .find, .toolbar, .metadata] {
            for key in ["leftArrow", "rightArrow", "upArrow", "downArrow", "r", "g", "h", "v", "1"] {
                #expect(ReviewKeyRouter.route(ReviewKeyEvent(chord: .init(key: key)), in: context(surface)) == .ignored)
            }
        }
    }

    @Test func escapeDeselectsOnlyInTheGridAfterClosingActivityAndFind() {
        let escape = ReviewKeyEvent(chord: .init(key: "escape"))
        var grid = context(.grid)
        grid.activityIsOpen = true
        grid.folderShelfIsOpen = true
        grid.findIsOpen = true
        #expect(ReviewKeyRouter.route(escape, in: grid) == .intent(.dismissActivity))
        grid.activityIsOpen = false
        #expect(ReviewKeyRouter.route(escape, in: grid) == .intent(.closeFolderShelf))
        grid.folderShelfIsOpen = false
        #expect(ReviewKeyRouter.route(escape, in: grid) == .intent(.closeFind))
        grid.findIsOpen = false
        #expect(ReviewKeyRouter.route(.init(chord: escape.chord, repeating: true), in: grid) == .consumed)
        #expect(ReviewKeyRouter.route(escape, in: grid) == .intent(.command(.deselectPhotos)))
        grid.blocked = true
        #expect(ReviewKeyRouter.route(escape, in: grid) == .ignored)
        for surface in [ReviewKeySurface.folders, .find, .toolbar] {
            #expect(ReviewKeyRouter.route(escape, in: context(surface)) == .ignored)
        }
        for surface in [ReviewKeySurface.canvas, .filmstrip, .lightTable] {
            #expect(ReviewKeyRouter.route(escape, in: context(surface)) == .intent(.closePreview))
        }
    }

    @Test func metadataEscapeReturnsToPhotoAndYieldsToCompositionCompletionAndDialogs() {
        let event = ReviewKeyEvent(chord: .init(key: "escape"))
        var context = context(.metadata)
        #expect(ReviewKeyRouter.route(event, in: context) == .intent(.focusPhoto))
        context.composing = true
        #expect(ReviewKeyRouter.route(event, in: context) == .ignored)
        context.composing = false; context.completing = true
        #expect(ReviewKeyRouter.route(event, in: context) == .ignored)
        context.completing = false; context.blocked = true
        #expect(ReviewKeyRouter.route(event, in: context) == .ignored)
    }

    @Test func allDeliveredRepeatsProduceNavigationIntents() {
        let results = (0..<20).map { index in
            ReviewKeyRouter.route(ReviewKeyEvent(chord: .init(key: "rightArrow"), repeating: index > 0),
                                  in: context(.canvas))
        }
        #expect(results == Array(repeating: .intent(.command(.nextFrame)), count: 20))
        #expect(ReviewKeyRouter.route(ReviewKeyEvent(chord: .init(key: "t"), repeating: true),
                                     in: context(.canvas)) == .consumed)
    }

    @Test func nativeGridGeometryAndFilmstripSelectionStayExplicit() {
        var grid = context(.grid)
        grid.verticalGridStep = -7
        #expect(ReviewKeyRouter.route(ReviewKeyEvent(chord: .init(key: "upArrow", modifiers: .shift)), in: grid)
                == .intent(.move(delta: -7, extend: true, browsingStrip: false)))
        #expect(ReviewKeyRouter.route(ReviewKeyEvent(chord: .init(key: "rightArrow")), in: context(.filmstrip))
                == .intent(.move(delta: 1, extend: false, browsingStrip: true)))
        for surface in [ReviewKeySurface.canvas, .filmstrip] {
            let keys = context(surface)
            #expect(ReviewKeyRouter.route(.init(chord: .init(key: "a", modifiers: .command)), in: keys) == .consumed)
            #expect(ReviewKeyRouter.route(.init(chord: .init(key: "d", modifiers: .command)), in: keys) == .consumed)
            #expect(ReviewKeyRouter.route(.init(chord: .init(key: "rightArrow", modifiers: .shift)), in: keys)
                == .intent(.move(delta: 1, extend: false, browsingStrip: surface == .filmstrip)))
        }
    }

    @Test func shortcutMatchingSharesScopesAndPrefersExplicitAssignmentsToZoomAlias() {
        let chord = ShortcutChord(key: "=", modifiers: .command)
        for surface in [ReviewKeySurface.grid, .canvas] {
            var keys = context(surface)
            let scope: ShortcutScope = surface == .grid ? .contactSheet : .preview
            #expect(ShortcutCommand.matching(chord, in: scope, bindings: keys.bindings) == .zoomIn)
            keys.bindings[.rate3] = chord
            #expect(ShortcutCommand.matching(chord, in: scope, bindings: keys.bindings) == .rate3)
            #expect(ReviewKeyRouter.route(.init(chord: chord), in: keys) == .intent(.command(.rate3)))
            #expect(ShortcutCommand.matching(chord, in: .metadata, bindings: keys.bindings) == nil)
        }
    }

    @Test func zoomFallbackDoesNotOverrideCustomBinding() {
        var value = context(.canvas)
        let event = ReviewKeyEvent(chord: .init(key: "=", modifiers: .command))
        #expect(ReviewKeyRouter.route(event, in: value) == .intent(.command(.zoomIn)))
        value.bindings[.zoomIn] = .init(key: "f3")
        #expect(ReviewKeyRouter.route(event, in: value) == .ignored)
    }
}
