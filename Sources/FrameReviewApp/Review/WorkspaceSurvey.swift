import AppKit
import FrameReviewCore

extension Workspace {
    func reviewMode(for window: ReviewWindow) -> ReviewMode {
        window == .contactSheet ? .grid : activeTab?.previewMode ?? .preview
    }

    /// The key review window determines which part of the shared selection is actionable.
    var activeReviewMode: ReviewMode {
        guard let tab = activeTab else { return .grid }
        if let key = windowRouter.keyWindow, let role = windowRouter.role(of: key) {
            return reviewMode(for: role)
        }
        return surveyHasFocus ? tab.previewMode : .grid
    }

    func refreshSurvey(in tab: ReviewTab) {
        guard tab.mode == .survey else { return }
        tab.refreshSurvey(marks: marksStore.displaySnapshot, ratings: tab.sort == .rating ? ratings : [:],
                          labels: tab.sort == .colorClass ? reviewLabels : [:])
        if tab.survey.frames.isEmpty, previewSession?.magnification != .fit { previewSession?.fit() }
    }

    func setLightTableOrientation(_ orientation: LightTableOrientation) {
        guard preferences.lightTableOrientation != orientation else { return }
        activeTab?.survey.cancelDrag?()
        activeTab?.survey.tiles = []
        preferences.lightTableOrientation = orientation
        savePreferences()
    }

    func moveLightTableFocus(by delta: Int, key: String, extend: Bool = false) {
        let orientation = preferences.lightTableOrientation
        let acrossGroups = switch (orientation, key) {
        case (.rows, "upArrow"), (.rows, "downArrow"),
             (.columns, "leftArrow"), (.columns, "rightArrow"): true
        default: false
        }
        guard let tab = activeTab, let id = tab.survey.destination(delta, acrossGroups: acrossGroups, orientation: orientation) else { return }
        if extend { chooseSurvey(id, modifiers: .shift) }
        else { browsePhoto(id, in: tab, mode: .survey) }
    }

    func showSurvey(onSecondDisplay: Bool = false) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in
            self?.showSurvey(onSecondDisplay: onSecondDisplay)
        }) { return }
        if tab.mode != .survey {
            previewSession?.fit()
            previewSession?.candidateLoader.suspend()
            previewSession?.referenceLoader.suspend()
            lastPresentedPreviewTarget = nil
            tab.mode = .survey
            refreshSurvey(in: tab)
            loadAllReviewMarks(tab)
        }
        let primary = contactSheetWindow?.screen ?? NSScreen.main
        let other = onSecondDisplay ? PreviewWindowFramePlacement.surveyFrame(
            awayFrom: primary?.frame, screens: NSScreen.screens.map(\.frame)) : nil
        surveyPresentation.request(otherDisplay: other)
        surveyHasFocus = other == nil
        if let previewWindow {
            if previewWindow.isMiniaturized { previewWindow.deminiaturize(nil) }
            previewWindow.makeKeyAndOrderFront(nil)
            placeSurveyWindow(previewWindow)
        } else {
            presentReviewWindow?(.preview)
        }
        if other == nil { focusPhoto(in: .preview) }
        loadFocusedMetadata()
    }

    func placeSurveyWindow(_ window: NSWindow) {
        guard activeTab?.mode == .survey, window.isVisible else { return }
        surveyPresentation.present(window, workspace: self)
    }

    func chooseSurvey(_ id: String, modifiers: NSEvent.ModifierFlags = [], inspectAt point: CGPoint? = nil,
                      afterSelection: (@MainActor () -> Void)? = nil) {
        guard let tab = activeTab, tab.mode == .survey, tab.survey.position[id] != nil,
              let capture = tab.byID[id] else { return }
        if deferPhotoCommand(retaining: [capture], in: tab, when: point != nil || afterSelection != nil || selectionLeavesEdit(
            in: tab, mode: .survey, selecting: tab.selectionAfterChoosing(id, in: .survey, extending: modifiers.contains(.shift),
                                                                        toggling: modifiers.contains(.command)), focus: capture
        ), resume: { [weak self] photos in
            self?.chooseSurvey(photos[0].id, modifiers: modifiers, inspectAt: point, afterSelection: afterSelection)
        }) { return }
        if let point {
            tab.inspect(id, in: .survey)
            inspectSurvey(at: point)
        } else {
            tab.chooseSurvey(id, modifiers: modifiers)
            if tab.scope == .selected { changeFilters() }
        }
        loadFocusedMetadata()
        afterSelection?()
    }

    func inspectSurvey(at point: CGPoint = PreviewAnchor.midpoint) {
        guard let tab = activeTab, tab.mode == .survey, let current = tab.survey.focused, let previewSession else { return }
        if deferPhotoCommand(retaining: [current], in: tab, when: !tab.survey.isInspecting, resume: { [weak self, weak tab] photos in
            guard tab?.survey.focused == photos[0] else { return }
            self?.inspectSurvey(at: point)
        }) { return }
        tab.survey.isInspecting = true
        loadFocusedMetadata()
        previewSession.focusEye(at: point)
    }

    func restoreSurvey() {
        guard let tab = activeTab, tab.mode == .survey else { return }
        if deferSelectionMetadataDeparture(when: tab.survey.isInspecting, resume: { [weak self] in self?.restoreSurvey() }) { return }
        tab.survey.isInspecting = false
        loadFocusedMetadata()
        previewSession?.fit()
    }

    var canUntagAll: Bool {
        guard let tab = activeTab, tab.canReviewPhotos, tab.canWrite, !tab.isLoading else { return false }
        return !tab.captures.isEmpty
    }

    func untagAll() {
        reviewCommandAction(.untagAll, surfaceMode: activeReviewMode).perform()
    }

    func removeSurveyAction(_ capture: PhotoCapture, in mode: ReviewMode = .survey) -> ReviewCommandAction {
        guard let tab = activeTab, tab.mode == .survey, !hasReviewModal, !isQuitting, !transferReconnectIsKey,
              let i = tab.survey.position[capture.id], tab.survey.frames[i] == capture else { return .unavailable }
        return markCommand(.untag, targets: [capture], tab: tab, mode: mode)
    }
}
