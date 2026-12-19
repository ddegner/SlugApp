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

    func handle(_ key: KeyPress, workspace: Workspace, filmstrip: Bool) -> KeyPress.Result {
        guard let window = workspace.previewWindow, window === NSApp.keyWindow,
            workspace.permitsReviewShortcuts(in: window, surfaceMode: .preview),
            let chord = ShortcutChord(keyPress: key)
        else { return .ignored }
        if workspace.focusCoordinator(for: .preview).actualTarget(in: window) == .folders { return .ignored }
        return handle(
            chord, repeating: key.phase == .repeat, workspace: workspace, filmstrip: filmstrip)
            ? .handled : .ignored
    }

    func handle(
        _ chord: ShortcutChord, repeating: Bool = false, workspace: Workspace, filmstrip: Bool
    ) -> Bool {
        let mode: ReviewMode = workspace.activeTab?.previewMode ?? .preview
        let event = ReviewKeyEvent(chord: chord, repeating: repeating, timestamp: NSApp?.currentEvent?.timestamp)
        return workspace.routeReviewKey(event, surface: filmstrip ? .filmstrip : .canvas, mode: mode)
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
