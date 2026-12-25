import Foundation

struct ReviewKeyEvent: Equatable, Sendable {
    let chord: ShortcutChord
    var repeating = false
    var timestamp: TimeInterval?
}

enum ReviewKeySurface: Equatable, Sendable {
    case grid, lightTable, canvas, filmstrip, folders, find, toolbar, metadata

    var isThumbnailGrid: Bool { self == .grid || self == .lightTable }
}

struct ReviewKeyContext: Sendable {
    var surface: ReviewKeySurface
    var canReview = true
    var blocked = false
    var composing = false
    var completing = false
    var activityIsOpen = false
    var findIsOpen = false
    var awaitingPasteFocus = false
    var hasFocusedPhoto = false
    /// Signed native collection geometry, supplied for this particular up/down event.
    var verticalGridStep: Int?
    var alternateExportShortcut: ShortcutChord?
    var bindings: [ShortcutCommand: ShortcutChord]
}

enum ReviewKeyIntent: Equatable, Sendable {
    case command(ShortcutCommand)
    case move(delta: Int, extend: Bool, browsingStrip: Bool)
    case inspectCurrentPhoto, closePreview, closeFind, dismissActivity, focusPhoto
}

enum ReviewKeyResult: Equatable, Sendable {
    case ignored, consumed
    case intent(ReviewKeyIntent)
}

/// Shared policy only. Adapters normalize platform events; command execution and responder changes
/// remain with the owning window. No application, responder, timer, or mutable model is consulted.
enum ReviewKeyRouter {
    static func route(_ event: ReviewKeyEvent, in context: ReviewKeyContext) -> ReviewKeyResult {
        guard !context.blocked, !context.composing, !context.completing else { return .ignored }
        let chord = event.chord
        if context.surface == .metadata {
            if chord == ShortcutChord(key: "escape") {
                return event.repeating ? .consumed : .intent(.focusPhoto)
            }
            guard let command = match(chord, context: context), command.usesMetadataEditor else { return .ignored }
            return event.repeating ? .consumed : .intent(.command(command))
        }
        guard context.surface.isThumbnailGrid || context.surface == .canvas || context.surface == .filmstrip else {
            return .ignored
        }
        if chord == ShortcutChord(key: "escape") {
            if event.repeating { return .consumed }
            if context.activityIsOpen { return .intent(.dismissActivity) }
            if context.surface == .grid {
                if context.findIsOpen { return .intent(.closeFind) }
                return context.canReview ? .intent(.command(.deselectPhotos)) : .ignored
            }
            return .intent(.closePreview)
        }
        guard context.canReview else { return .ignored }
        if context.awaitingPasteFocus, chord == ShortcutChord(key: "return") {
            return event.repeating ? .consumed : .intent(.command(.saveMetadata))
        }
        if chord == ShortcutChord(key: "return"), context.surface.isThumbnailGrid {
            guard context.hasFocusedPhoto else { return .ignored }
            return event.repeating ? .consumed : .intent(.inspectCurrentPhoto)
        }
        if chord == context.alternateExportShortcut {
            return event.repeating ? .consumed : .intent(.command(.exportPrimaryDestination))
        }
        if chord == ShortcutCommand.copyToClipboard.nativeChord {
            return event.repeating ? .consumed : .intent(.command(.copyToClipboard))
        }
        if chord == ShortcutChord(key: "a", modifiers: .command) {
            return event.repeating || context.surface == .filmstrip ? .consumed : .intent(.command(.selectAllPhotos))
        }
        let direction: Int?
        switch (chord.key, chord.modifiers) {
        case ("downArrow", []), ("downArrow", .shift), ("rightArrow", .shift): direction = 1
        case ("upArrow", []), ("upArrow", .shift), ("leftArrow", .shift): direction = -1
        default: direction = nil
        }
        if let direction {
            let delta = context.surface == .grid && (chord.key == "upArrow" || chord.key == "downArrow")
                ? context.verticalGridStep ?? direction : direction
            return .intent(.move(delta: delta, extend: chord.modifiers == .shift && context.surface != .filmstrip,
                                 browsingStrip: context.surface == .filmstrip))
        }
        if context.surface == .filmstrip, context.bindings[.deselectPhotos] == chord { return .consumed }
        guard let command = match(chord, context: context), !command.usesNativeShortcut(chord) else {
            return .ignored
        }
        if command == .toggleFocusedSelection && !context.surface.isThumbnailGrid { return .ignored }
        if event.repeating && !command.allowsRepeat { return .consumed }
        if context.surface == .filmstrip, command == .nextFrame || command == .previousFrame {
            return .intent(.move(delta: command == .nextFrame ? 1 : -1, extend: false, browsingStrip: true))
        }
        return .intent(.command(command))
    }

    private static func match(_ chord: ShortcutChord, context: ReviewKeyContext) -> ShortcutCommand? {
        let scope: ShortcutScope = context.surface == .grid ? .contactSheet : .preview
        if let command = ShortcutCommand.allCases.first(where: {
            context.bindings[$0] == chord && ($0.shortcutScope(in: context.bindings).isAvailable(in: scope) || $0.scope == .metadata)
        }) { return command }
        if chord == ShortcutChord(key: "=", modifiers: .command),
           context.bindings[.zoomIn] == ShortcutChord(key: "+", modifiers: .command) { return .zoomIn }
        return nil
    }
}
