struct CommandSuggestionContext {
    let mode: ReviewMode?
    var hasMultipleSelected = false
    var hasTags = false
    var showingTagged = false
    var filtersHideAll = false
    var needsCreatorDetails = false

    func suggestions(atLaunch: Bool = false, isEnabled: (ShortcutCommand) -> Bool) -> [ShortcutCommand] {
        let folderActions: [ShortcutCommand] = [.openFolder, .ingest]
        var candidates: [ShortcutCommand] = atLaunch && needsCreatorDetails ? [.setCreatorDetails, .printKeyboardShortcuts] : []
        guard let mode else {
            candidates += folderActions
            if atLaunch && !needsCreatorDetails { candidates.append(.printKeyboardShortcuts) }
            candidates += [.batchTemplate, .showShortcutHelp]
            return Array(candidates.filter(isEnabled).prefix(4))
        }
        if atLaunch { candidates += folderActions }
        // Light Table already shows the tagged photos, independently of the grid's filters.
        if mode != .survey {
            if filtersHideAll { candidates += [.clearFilters, .findByFilename] }
            if hasTags {
                candidates.append(.survey)
                if !showingTagged { candidates.append(.showTagged) }
            }
        }

        switch mode {
        case .grid where hasMultipleSelected:
            candidates += [.batchTemplate, .exportPhotos, .copyPhotos, .showPreview]
        case .grid:
            candidates += [.showPreview, .survey, .focusCaption, .exportPhotos]
        case .preview:
            candidates += [.zoomToEye, .toggleFit, .compareHorizontally, .focusCaption]
        case .compare:
            candidates += [.linkZoom, .pinReference, .singlePhoto, .showContactSheet]
        case .survey:
            candidates += [.singlePhoto, .focusCaption, .exportPhotos, .showContactSheet]
        }
        if mode != .grid { candidates.append(.showContactSheet) }
        candidates += [.findByFilename, .batchTemplate] + folderActions

        var results: [ShortcutCommand] = []
        for command in candidates where !results.contains(command) && isEnabled(command) {
            results.append(command)
            if results.count == 4 { break }
        }
        return results
    }
}

extension Workspace {
    /// Capture the working context once per presentation so typing never scans a folder.
    func commandSuggestions(in mode: ReviewMode, atLaunch: Bool = false) -> [ShortcutCommand] {
        var context = CommandSuggestionContext(mode: activeTab == nil ? nil : mode)
        context.needsCreatorDetails = atLaunch && !ingestCreatorDefaults.hasStoredValues
        if let tab = activeTab, mode != .survey {
            context.filtersHideAll = !tab.captures.isEmpty && tab.visible.isEmpty && tab.filterSummary != nil
            context.showingTagged = tab.scope == .picks
            context.hasTags = marksStore.hasTags(in: tab.captures)
            if mode == .grid {
                context.hasMultipleSelected = tab.visibleSelectionIDs.count > 1
            }
        }
        return context.suggestions(atLaunch: atLaunch) { reviewCommandAction($0, surfaceMode: mode).isEnabled }
    }
}
