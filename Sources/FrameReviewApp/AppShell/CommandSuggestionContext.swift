struct CommandSuggestionContext {
    let mode: ReviewMode?
    var hasMultipleSelected = false
    var hasTags = false
    var showingTagged = false
    var filtersHideAll = false
    var needsCreatorDetails = false
    var suggestShortcutGuide = false
    var usage: [String: Int] = [:]

    func suggestions(atLaunch: Bool = false, isEnabled: (ShortcutCommand) -> Bool) -> [ShortcutCommand] {
        let showGuide = suggestShortcutGuide && isEnabled(.printKeyboardShortcuts)
        let limit = showGuide ? 3 : 4
        var results: [ShortcutCommand] = []
        var commands = candidates(atLaunch: atLaunch)
        if !atLaunch && !filtersHideAll {
            commands.sort { usage[$0.rawValue, default: 0] > usage[$1.rawValue, default: 0] }
        }
        for command in commands where !results.contains(command) && isEnabled(command) {
            results.append(command)
            if results.count == limit { break }
        }
        if showGuide {
            // Keep the setup pair together. In a working view, let the current task lead.
            let preceding = results.firstIndex(of: .setCreatorDetails) ?? results.firstIndex(of: .ingest)
            results.insert(.printKeyboardShortcuts, at: preceding.map { $0 + 1 } ?? results.endIndex)
        }
        return results
    }

    private func candidates(atLaunch: Bool) -> [ShortcutCommand] {
        let folderActions: [ShortcutCommand] = [.openFolder, .ingest]
        var candidates: [ShortcutCommand] = atLaunch && needsCreatorDetails ? [.setCreatorDetails] : []
        if atLaunch || mode == nil { candidates += folderActions }
        guard let mode else { return candidates + [.batchTemplate, .showShortcutHelp] }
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

        return candidates
    }
}

extension Workspace {
    private static let shortcutGuideRemainingKey = "commandPalette.shortcutGuideSuggestionsRemaining"

    private static let usageKey = "commandPalette.menuAndSearchCounts"

    // Count command names only. Never store queries, paths or photo metadata.
    private var commandUsage: [String: Int] {
        defaults.dictionary(forKey: Self.usageKey) as? [String: Int] ?? [:]
    }

    func recordCommandChoice(_ command: ShortcutCommand) {
        guard command != .findCommands, command != .printKeyboardShortcuts else { return }
        var counts = commandUsage
        let key = command.rawValue
        guard counts[key, default: 0] < 32 else { return }
        counts[key, default: 0] += 1
        defaults.set(counts, forKey: Self.usageKey)
    }

    func suggestBinding(for command: ShortcutCommand) -> Bool {
        commandUsage[command.rawValue, default: 0] >= 3
            && ShortcutCommand.configurableCommands.contains(command)
            && shortcutLibrary.binding(for: command) == nil && command.nativeChord == nil
    }

    func didOpenShortcutGuide() {
        defaults.set(0, forKey: Self.shortcutGuideRemainingKey)
    }

    /// Called once when the palette appears. Typing reuses the same suggestions.
    func commandSuggestions(in mode: ReviewMode, atLaunch: Bool = false) -> [ShortcutCommand] {
        var context = CommandSuggestionContext(mode: activeTab == nil ? nil : mode)
        context.usage = commandUsage
        context.needsCreatorDetails = atLaunch && !ingestCreatorDefaults.hasStoredValues
        let remaining = defaults.object(forKey: Self.shortcutGuideRemainingKey) as? Int ?? 2
        if remaining > 0 {
            context.suggestShortcutGuide = true
            defaults.set(remaining - 1, forKey: Self.shortcutGuideRemainingKey)
        }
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
