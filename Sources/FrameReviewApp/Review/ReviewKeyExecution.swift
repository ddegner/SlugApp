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
        guard moves, window.makeFirstResponder(nil) else { return }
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
        let role: ReviewWindow = mode == .grid ? .contactSheet : .preview
        let preset = shortcutLibrary.activePreset
        let context = ReviewKeyContext(
            surface: surface, canReview: activeTab?.canReviewPhotos == true,
            blocked: isQuitting || hasReviewModal, composing: composing, completing: completing,
            activityIsOpen: activityPresentation?.window == role,
            findIsOpen: activeTab?.showsFilenameFind == true,
            singleSelection: currentSelection.count == 1, verticalGridStep: verticalGridStep,
            alternateExportShortcut: preset.alternateExportShortcut, bindings: preset.bindings)
        switch ReviewKeyRouter.route(event, in: context) {
        case .ignored: return false
        case .consumed: return true
        case .intent(let intent):
            ReviewTrace.record("routed", id: ReviewTrace.interaction)
            switch intent {
            case .command(let command):
                let action = reviewCommandAction(command, surfaceMode: mode)
                guard action.isEnabled else { return false }
                action.perform()
            case .move(let delta, let extend, let choosesSingle):
                if choosesSingle, let tab = activeTab,
                   let capture = tab.navigationTarget(by: delta, surfaceMode: mode, allowsCurrent: true) {
                    select(capture.id, modifiers: [], surfaceMode: mode)
                } else if !choosesSingle, delta != 0 {
                    moveFocus(by: delta, extend: extend, surfaceMode: mode)
                }
            case .selectAll: selectAll()
            case .openPreview: openPreviewFromContactSheet()
            case .closePreview:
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
}
