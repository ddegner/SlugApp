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
        tab.refreshSurvey(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels,
                          knownLabelIDs: knownLabelIDs)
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
        if let id = activeTab?.survey.destination(delta, acrossGroups: acrossGroups, orientation: orientation) {
            chooseSurvey(id, modifiers: extend ? .shift : [])
        }
    }

    func showSurvey(onSecondDisplay: Bool = false) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if tab.mode != .survey {
            if deferSelectionMetadataDeparture(resume: { [weak self] in
                self?.showSurvey(onSecondDisplay: onSecondDisplay)
            }) { return }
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
        guard let tab = activeTab, tab.mode == .survey, tab.survey.position[id] != nil else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self, weak tab] in
            guard self?.activeTab === tab else { return }
            self?.chooseSurvey(id, modifiers: modifiers, inspectAt: point, afterSelection: afterSelection)
        }) { return }
        tab.chooseSurvey(id, modifiers: modifiers)
        if tab.scope == .selected { changeFilters() }
        if let point { inspectSurvey(at: point) }
        loadFocusedMetadata()
        afterSelection?()
    }

    func inspectSurvey(at point: CGPoint = PreviewAnchor.midpoint) {
        guard let tab = activeTab, tab.mode == .survey, tab.survey.focused != nil, let previewSession else { return }
        tab.survey.isInspecting = true
        previewSession.focusEye(at: point)
    }

    func restoreSurvey() {
        guard let tab = activeTab, tab.mode == .survey else { return }
        tab.survey.isInspecting = false
        previewSession?.fit()
    }

    var canUntagAll: Bool {
        guard let tab = activeTab, tab.canReviewPhotos, tab.canWrite, !tab.isLoading else { return false }
        return marksStore.hasTags(in: tab.captures)
    }

    func untagAll() {
        guard let tab = activeTab, canUntagAll else { return }
        let lease = tab.lease
        let mode = activeReviewMode
        let request = UUID()
        loadAllReviewMarks(tab)
        let task = Task {
            defer { metadataSaves.tagLookups[request] = nil }
            await tab.allRatingsTask?.value
            guard activeTab === tab, tab.lease === lease else { return }
            let tagged = tab.captures.filter { marksStore.entry(for: $0.id).isTagged }
            setPicked(false, for: tagged, in: tab, surfaceMode: mode, clearingFolder: true)
        }
        metadataSaves.tagLookups[request] = (Set(tab.captures.map(\.id)), task)
    }

    func removeSurveyPhoto(_ capture: PhotoCapture) {
        guard let tab = activeTab, tab.mode == .survey,
              let i = tab.survey.position[capture.id], tab.survey.frames[i] == capture else { return }
        setPicked(false, for: [capture], in: tab, surfaceMode: .survey)
    }
}
