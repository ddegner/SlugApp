import AppKit
import FrameReviewCore

extension Workspace {
    func focusCoordinator(for role: ReviewWindow) -> ReviewFocusCoordinator {
        let coordinator = role == .contactSheet ? windowRouter.contactSheetFocus : windowRouter.previewFocus
        coordinator.focusPhoto = { [weak self] in self?.focusPhoto(in: role) }
        return coordinator
    }

    func focusPhoto(in role: ReviewWindow) {
        let window = role == .contactSheet ? contactSheetWindow : previewWindow
        guard let window else { return }
        if role == .contactSheet, let tab = activeTab, let content = window.contentView,
           let grid = GridSurface.find(in: content, for: tab) {
            window.makeFirstResponder(grid)
            windowRouter.contactSheetFocus.record(.grid)
        } else if role == .preview {
            windowRouter.previewFocus.record(.canvas)
            previewSession?.focus = .canvas
            previewSession?.restoreFocus()
        }
    }

    /// Inspect the native responder before a conditional pane removes its editable controls.
    func prepareFocusForHiding(_ panes: Set<ReviewResizablePane>, in role: ReviewWindow) {
        guard let window = role == .contactSheet ? contactSheetWindow : previewWindow else { return }
        let coordinator = focusCoordinator(for: role)
        let moves: Bool = switch coordinator.actualTarget(in: window) {
        case .metadata: panes.contains(.details)
        case .folders: panes.contains(.folders)
        case .filmstrip: panes.contains(.filmstripBottom) || panes.contains(.filmstripLeft)
        default: false
        }
        let hidesTemplate = panes.contains(.details) && batchEditor.window == role && batchEditor.tabNavigation.containsResponder(in: window)
        guard moves || hidesTemplate, window.makeFirstResponder(nil) else { return }
        coordinator.record(role == .contactSheet ? .grid : .canvas)
        focusPhoto(in: role)
    }

    func routeReviewKey(_ event: ReviewKeyEvent, surface: ReviewKeySurface,
                        mode: ReviewMode, verticalGridStep: Int? = nil,
                        composing: Bool = false, completing: Bool = false) -> Bool {
        let id = ReviewTrace.interaction == 0 ? ReviewTrace.nextID() : ReviewTrace.interaction
        ReviewTrace.record("event_received", id: id)
        return ReviewTrace.$interaction.withValue(id) {
            executeReviewKey(event, surface: surface, mode: mode, verticalGridStep: verticalGridStep,
                             composing: composing, completing: completing)
        }
    }

    private func executeReviewKey(_ event: ReviewKeyEvent, surface: ReviewKeySurface,
                                  mode: ReviewMode, verticalGridStep: Int?,
                                  composing: Bool, completing: Bool) -> Bool {
        if mode == .survey, let cancel = activeTab?.survey.cancelDrag {
            if event.chord.key == "escape" { cancel(); return true }
            if event.chord.modifiers.isEmpty { return true }
        }
        let role: ReviewWindow = mode == .grid ? .contactSheet : .preview
        let preset = shortcutLibrary.activePreset
        let context = ReviewKeyContext(
            surface: surface, canReview: activeTab?.canReviewPhotos == true,
            blocked: isQuitting || hasReviewModal, composing: composing, completing: completing,
            activityIsOpen: activityPresentation?.window == role,
            findIsOpen: activeTab?.showsFilenameFind == true,
            singleSelection: surface == .grid && event.chord.key == "return"
                && activeTab?.selectedCaptures(in: mode).count == 1,
            hasPendingMetadataApplication: event.chord.key == "return" && hasPendingMetadataEditor(in: mode),
            verticalGridStep: verticalGridStep,
            alternateExportShortcut: preset.alternateExportShortcut, bindings: preset.bindings)
        let result = ReviewKeyRouter.route(event, in: context)
        if mode == .preview {
            switch result {
            case .intent(.command(.previousFrame)), .intent(.command(.nextFrame)), .intent(.move):
                previewSession?.navigationKeys.press(event)
            default:
                previewSession?.navigationKeys.end()
            }
        }
        switch result {
        case .ignored:
            // Presets with modified navigation keys still allow spatial navigation in Survey.
            if mode == .survey, !context.blocked, !composing, !completing, context.canReview,
               surface == .canvas || surface == .filmstrip, event.chord.modifiers.isEmpty,
               ["leftArrow", "rightArrow"].contains(event.chord.key),
               !preset.bindings.values.contains(event.chord) {
                moveLightTableFocus(by: event.chord.key == "leftArrow" ? -1 : 1, key: event.chord.key)
                return true
            }
            return false
        case .consumed: return true
        case .intent(let intent):
            ReviewTrace.record("routed", id: ReviewTrace.interaction)
            switch intent {
            case .command(let command):
                let action = reviewCommandAction(command, surfaceMode: mode)
                guard action.isEnabled else { return false }
                if mode == .survey, command == .previousFrame || command == .nextFrame {
                    moveLightTableFocus(by: command == .previousFrame ? -1 : 1, key: event.chord.key)
                } else {
                    action.perform()
                }
            case .move(let delta, let extend, let browsingStrip):
                if browsingStrip, let tab = activeTab,
                   let capture = tab.navigationTarget(by: delta, surfaceMode: mode) {
                    tab.inspect(capture.id, in: mode)
                    loadFocusedMetadata()
                } else if !browsingStrip && mode == .survey {
                    moveLightTableFocus(by: delta, key: event.chord.key, extend: extend)
                } else if !browsingStrip, delta != 0 {
                    moveFocus(by: delta, extend: extend, surfaceMode: mode)
                }
            case .selectAll: selectAll(surfaceMode: mode)
            case .applyCheckedMetadata:
                reviewCommandAction(.saveMetadata, surfaceMode: mode).perform()
            case .openPreview: openPreviewFromContactSheet()
            case .closePreview:
                if mode == .survey, activeTab?.survey.isInspecting == true { restoreSurvey(); return true }
                let needsContactSheet = previewWindow != nil && contactSheetWindow?.isVisible != true
                closePreview()
                if needsContactSheet { showGrid() }
            case .closeFind:
                if let tab = activeTab { closeFilenameFind(in: tab) }
            case .dismissActivity: dismissActivityDetailsFromKeyboard(in: role)
            case .focusPhoto:
                guard let window = role == .contactSheet ? contactSheetWindow : previewWindow else { return false }
                focusCoordinator(for: role).returnToPhoto(in: window)
            }
            return true
        }
    }

    // Return may arrive before SwiftUI installs the new default button in the inspector.
    private func hasPendingMetadataEditor(in mode: ReviewMode) -> Bool {
        let detailsVisible = mode == .grid
            ? (contactSheetPanes?.visible.contains(.details) ?? preferences.showInspector)
            : previewSession?.panes.visible.contains(.details) == true
        guard detailsVisible else { return false }
        if let scope = selectionMetadataScope(in: mode) { return selectionMetadataSession(for: scope)?.isDirty == true }
        guard let capture = activeTab?.focused(in: mode) else { return false }
        return editorialPastes[capture.id] != nil
    }
}
