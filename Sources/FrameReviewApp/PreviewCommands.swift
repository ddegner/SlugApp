import AppKit
import FrameReviewCore
import Observation
import SwiftUI

extension FocusedValues {
    @Entry var previewCommands: PreviewCommandContext?
}

struct PreviewCommandRegistration: Equatable {
    let tabID: UUID?
    let sessionID: ObjectIdentifier
    let presentation: [ShortcutCommand: [Bool]]
}

@MainActor @Observable
final class PreviewCommandContext {
    private(set) var presentation: [ShortcutCommand: [Bool]] = [:]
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
        return handle(
            chord, repeating: key.phase == .repeat, workspace: workspace, filmstrip: filmstrip)
            ? .handled : .ignored
    }

    func handle(
        _ chord: ShortcutChord, repeating: Bool = false, workspace: Workspace, filmstrip: Bool
    ) -> Bool {
        guard !workspace.isQuitting, !workspace.hasReviewModal, let tab = workspace.activeTab else {
            return false
        }
        let mode: ReviewMode = tab.mode == .compare ? .compare : .preview
        if chord == ShortcutChord(key: "escape") {
            if !repeating {
                if workspace.activityDetailsWindow == .preview {
                    workspace.dismissActivityDetailsFromKeyboard(in: .preview)
                } else {
                    workspace.closePreview()
                }
            }
            return true
        }
        guard tab.canReviewPhotos else { return false }
        if chord == ShortcutChord(key: "a", modifiers: .command) {
            if !filmstrip && !repeating { workspace.selectAll() }
            return true
        }
        let direction: Int?
        switch (chord.key, chord.modifiers) {
        case ("downArrow", []), ("downArrow", .shift), ("rightArrow", .shift): direction = 1
        case ("upArrow", []), ("upArrow", .shift), ("leftArrow", .shift): direction = -1
        default: direction = nil
        }
        if let direction {
            if filmstrip {
                if let target = tab.navigationTarget(by: direction, surfaceMode: mode, allowsCurrent: true) {
                    workspace.select(target.id, modifiers: [], surfaceMode: mode)
                }
            } else {
                workspace.moveFocus(by: direction, extend: chord.modifiers == .shift, surfaceMode: mode)
            }
            return true
        }
        let command =
            workspace.shortcutLibrary.command(for: chord, scope: .preview)
            ?? (chord == ShortcutChord(key: "=", modifiers: .command)
                && workspace.shortcutLibrary.binding(for: .zoomIn)
                    == ShortcutChord(key: "+", modifiers: .command)
                ? .zoomIn : nil)
        guard let command, !command.usesNativeShortcut(chord) else { return false }
        if repeating && !command.allowsRepeat { return true }
        if filmstrip, command == .nextFrame || command == .previousFrame {
            if let target = tab.navigationTarget(
                by: command == .nextFrame ? 1 : -1, surfaceMode: mode, allowsCurrent: true)
            {
                workspace.select(target.id, modifiers: [], surfaceMode: mode)
            }
            return true
        }
        let action = workspace.reviewCommandAction(command, surfaceMode: mode)
        guard action.isEnabled else { return false }
        action.perform()
        return true
    }
}

extension ShortcutChord {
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
