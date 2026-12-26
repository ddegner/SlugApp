import AppKit
import FrameReviewCore
import Observation
import SwiftUI


extension FocusedValues {
    @Entry var reviewWindowCommands: ReviewWindowCommandContext?
}

struct ReviewWindowCommandRegistration: Equatable {
    let tabID: UUID?
    let sessionID: ObjectIdentifier?
    let presentation: [ShortcutCommand: ReviewCommandState]

    init(tabID: UUID?, sessionID: ObjectIdentifier? = nil, presentation: [ShortcutCommand: ReviewCommandState]) {
        self.tabID = tabID
        self.sessionID = sessionID
        self.presentation = presentation
    }
}

@MainActor @Observable
final class ReviewWindowCommandContext {
    private(set) var presentation: [ShortcutCommand: ReviewCommandState] = [:]
    @ObservationIgnored private var actions: [ShortcutCommand: ReviewCommandAction] = [:]
    @ObservationIgnored var revealDetails: (() -> Void)?

    func update(actions: [ShortcutCommand: ReviewCommandAction], revealDetails: @escaping () -> Void) {
        self.actions = actions
        self.revealDetails = revealDetails
        presentation = actions.mapValues(\.presentation)
    }

    func action(_ command: ShortcutCommand) -> ReviewCommandAction? {
        _ = presentation
        return actions[command]
    }
}

extension ShortcutChord {
    @MainActor
    init?(keyPress: KeyPress) {
        // Preserve the existing keyboard-layout normalization without installing an event monitor.
        if let event = NSApp.currentEvent, event.type == .keyDown,
            let normalized = ShortcutChord(event: event)
        {
            self = normalized
            return
        }
        var modifiers: ShortcutModifiers = []
        if keyPress.modifiers.contains(.command) { modifiers.insert(.command) }
        if keyPress.modifiers.contains(.option) { modifiers.insert(.option) }
        if keyPress.modifiers.contains(.control) { modifiers.insert(.control) }
        if keyPress.modifiers.contains(.shift) { modifiers.insert(.shift) }
        self.init(key: String(keyPress.key.character), modifiers: modifiers)
        guard isValid else { return nil }
    }
}
