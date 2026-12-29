import FrameReviewCore
import Foundation

struct CustomSortRequest: Equatable {
    let preset: ReviewCustomSortPreset
    let captureRevision: Int
    let fileSizeLocale: Locale?
    var needsRemoteFields = false
    let id = UUID()
}

struct CustomSortResult: Sendable {
    struct FileSizeCacheKey: Equatable, Sendable {
        let captureRevision: Int
        let locale: Locale
    }

    struct Entry: Sendable {
        let files: [PhotoFile]
        let writeGeneration: Int
        let mark: LocalMark?
        let row: ReviewCustomSort.Row
    }

    let preset: ReviewCustomSortPreset
    let entries: [String: Entry]
    let orderedIDs: [String]
    var completeFileSizeCacheKey: FileSizeCacheKey?
}

extension Workspace {
    func remoteSortProblem(_ sort: ReviewCustomSort) -> String? {
        guard serverReview?.hasSession != true, sort.needsCameraFacts || sort.needsCaptureDate || sort.needsCrop else { return nil }
        return "Connect to Slug Server to use this sort."
    }

    func reviewSortTitle(for tab: ReviewTab) -> String {
        guard tab.sort == .custom, let preset = selectedCustomSort(in: tab) else { return tab.sort.rawValue }
        return preset.name
    }

    func selectCustomSort(_ preset: ReviewCustomSortPreset, in tab: ReviewTab) {
        guard tab.id == activeID, tab.canReviewPhotos, !isQuitting, !hasReviewModal else { return }
        guard tab.sort != .custom || tab.customSortSlot != preset.slot else { return }
        tab.customSortSlot = preset.slot
        tab.sort = .custom
        changeFilters()
    }

    func saveCustomSorts(_ presets: [ReviewCustomSortPreset]) throws {
        guard presets.map(\.slot) == ReviewCustomSortPreset.defaults.map(\.slot) else {
            throw ReviewCustomSortError.invalidSlot
        }
        let normalized = try presets.map { preset in
            var normalized = preset
            normalized.name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try normalized.compiled()
            return normalized
        }
        guard normalized != saved.reviewSortPresets else { return }
        saved.customSortPresets = normalized
        saveWorkspace()
        for tab in tabs { synchronizeCustomSort(in: tab) }
        if let tab = serverReview?.tab, tab.sort == .custom { changeFilters() }
    }

    func cancelCustomSort(in tab: ReviewTab, clearResult: Bool = false) {
        tab.customSortTask?.cancel()
        tab.customSortTask = nil
        tab.customSortRequest = nil
        tab.customSortPending = false
        if clearResult { tab.customSortResult = nil }
    }

    func synchronizeCustomSort(in tab: ReviewTab, forceRefresh: Bool = false, updatesVisible: Bool = true) {
        let preset = tab.sort == .custom ? selectedCustomSort(in: tab) : nil
        // Inactive tabs can rebuild visibility while they have no sort request.
        tab.customSortPreset = preset
        guard tab.id == activeID, tab.canReviewPhotos, !tab.captures.isEmpty, let preset else {
            if tab.customSortRequest != nil { cancelCustomSort(in: tab) }
            return
        }
        let isRemote = tab.isRemote
        guard !isRemote || serverReview?.tab === tab else { return }
        let fileSizeLocale = preset.hasSameOrdering(as: .fileSize) ? Locale.current : nil
        let captureRevision = tab.captureGeneration
        if !forceRefresh, let request = tab.customSortRequest, request.preset.hasSameOrdering(as: preset),
           request.captureRevision == captureRevision, request.fileSizeLocale == fileSizeLocale {
            // One sort after the final batch keeps the grid still while fields arrive.
            guard request.needsRemoteFields, serverReview?.fields.count == tab.captures.count else { return }
        }
        guard let sort = try? preset.compiled() else {
            cancelCustomSort(in: tab, clearResult: true)
            return
        }
        if isRemote, let problem = remoteSortProblem(sort) {
            // An edited preset can require a newer worker.
            cancelCustomSort(in: tab, clearResult: true)
            tab.customSortPreset = nil
            tab.sort = .filename
            notice = "\(problem) Sorting by filename."
            return
        }
        if isRemote && !sort.needsCameraFacts && !sort.needsCaptureDate { serverReview?.cameraReads.sorted.removeAll() }
        let needsFields = isRemote && (sort.needsEditorialMetadata || sort.needsMarks || sort.needsCrop)
        let request = CustomSortRequest(preset: preset, captureRevision: captureRevision, fileSizeLocale: fileSizeLocale,
                                        needsRemoteFields: needsFields && serverReview?.fields.count != tab.captures.count)
        if request.needsRemoteFields {
            cancelCustomSort(in: tab)
            tab.customSortRequest = request
            tab.customSortPending = true
            serverReview?.requestFields()
            return
        }
        let cached = tab.customSortResult
        let pending = metadataPending
        let fileSizeCacheKey: CustomSortResult.FileSizeCacheKey? = fileSizeLocale.flatMap { locale in
            guard !pending.contains(where: { tab.byID[$0] != nil }) else { return nil }
            return .init(captureRevision: captureRevision, locale: locale)
        }
        if !forceRefresh, let fileSizeCacheKey, cached?.completeFileSizeCacheKey == fileSizeCacheKey,
           tab.customSortRequest == nil, tab.customSortTask == nil, !tab.isRestoringReviewPosition {
            tab.customSortRequest = request
            if updatesVisible {
                updateVisible(in: tab)
            }
            return
        }
        tab.customSortTask?.cancel()
        tab.customSortRequest = request
        tab.customSortPending = true
        let lease = tab.lease
        let readOrder = preferences.metadataReadOrder
        let captures = tab.captures
        let marks = sort.needsMarks ? marksStore.sortSnapshot : [:]
        let remoteFields = needsFields ? serverReview?.fields ?? [:] : [:]
        let serverPath = isRemote ? serverReview?.path ?? [] : []
        let writeGenerations = metadataSaves.generations
        let previous = cached.flatMap { $0.preset.hasSameOrdering(as: preset) ? $0.entries : nil } ?? [:]
        if updatesVisible, let cached, cached.preset.slot == preset.slot, !cached.preset.hasSameOrdering(as: preset) {
            // An edited preset can start here without going through changeFilters().
            updateVisible(in: tab)
        }
        tab.customSortTask = Task { [weak self, weak tab] in
            defer {
                withExtendedLifetime(lease) {}
                if let tab, tab.customSortRequest == request {
                    tab.customSortTask = nil
                    tab.customSortPending = false
                }
            }
            let camera: [String: RemoteCameraFacts]
            if isRemote && (sort.needsCameraFacts || sort.needsCaptureDate) {
                guard let server = self?.serverReview, server.tab === tab,
                      let values = try? await server.sortCameraFacts(captures, sort: sort), !Task.isCancelled else { return }
                camera = values
            } else {
                camera = [:]
            }
            let worker = Task.detached(priority: .utility) {
                if isRemote {
                    return try Self.resolveRemoteSort(preset: preset, sort: sort.inServerFolder(serverPath), captures: captures,
                                                      marks: marks, fields: remoteFields, camera: camera)
                }
                return try await Self.resolveCustomSort(
                    preset: preset, sort: sort, captures: captures, marks: marks, writeGenerations: writeGenerations,
                    pending: pending, previous: previous, fileSizeCacheKey: fileSizeCacheKey, readOrder: readOrder
                )
            }
            do {
                var result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard let self, let tab, tab.lease === lease, tab.id == activeID, tab.sort == .custom,
                      tab.customSortRequest == request, tab.captureGeneration == request.captureRevision else { return }
                if result.completeFileSizeCacheKey != nil, metadataPending.contains(where: { tab.byID[$0] != nil }) {
                    result.completeFileSizeCacheKey = nil
                }
                let previousFocus = tab.focus
                tab.customSortResult = result
                tab.customSortPending = false
                updateVisible(in: tab)
                let restored = resolveReviewPosition(in: tab)
                if restored || tab.focus != previousFocus { loadFocusedMetadata() }
            } catch is CancellationError {
                return
            } catch {
                if let self, let tab, tab.customSortRequest == request, tab.id == activeID {
                    notice = "Couldn’t finish sorting. \(error.localizedDescription)"
                }
            }
        }
    }

    private func selectedCustomSort(in tab: ReviewTab) -> ReviewCustomSortPreset? {
        saved.reviewSortPresets.first { $0.slot == tab.customSortSlot }
    }

    /// Resolve remote keys entirely from the listing, displayed marks and worker replies.
    nonisolated private static func resolveRemoteSort(
        preset: ReviewCustomSortPreset, sort: ReviewCustomSort, captures: [PhotoCapture],
        marks: [String: ReviewMarksStore.SortMarks], fields: [String: RemoteFields], camera: [String: RemoteCameraFacts]
    ) throws -> CustomSortResult {
        let dates = sort.needsCaptureDate ? PhotoLibrary.captureDates(for: captures, camera: camera) : [:]
        let rows = try captures.map { capture -> ReviewCustomSort.Row in
            try Task.checkCancellation()
            let facts = sort.needsCameraFacts ? camera[capture.id].flatMap(sort.cameraFacts(from:)) : nil
            guard let field = fields[capture.id], field.problem == nil else {
                let keys = sort.keys(for: capture, camera: facts, captureDate: dates[capture.id],
                                     rating: nil, label: nil, tagged: nil)
                return .init(capture: capture, keys: keys)
            }
            let displayed = marks[capture.id]
            let values = field.values
            let keys = sort.keys(for: capture, metadata: values, camera: facts, captureDate: dates[capture.id],
                                 rating: displayed?.rating ?? values.rating ?? 0,
                                 label: displayed?.color ?? LocalLabel.effectiveClass(portable: values.label, local: .none),
                                 tagged: displayed?.tagged ?? field.tagged ?? false, hasCrop: field.hasCrop,
                                 portableLabel: displayed?.label ?? values.label)
            return .init(capture: capture, keys: keys)
        }
        return CustomSortResult(preset: preset, entries: [:], orderedIDs: sort.ordered(rows))
    }

    nonisolated private static func resolveCustomSort(
        preset: ReviewCustomSortPreset, sort: ReviewCustomSort, captures: [PhotoCapture], marks: [String: ReviewMarksStore.SortMarks],
        writeGenerations: [String: Int], pending: Set<String>, previous: [String: CustomSortResult.Entry],
        fileSizeCacheKey: CustomSortResult.FileSizeCacheKey?, readOrder: MetadataReadOrder
    ) async throws -> CustomSortResult {
        let metadata = XMPStore(qos: .utility)
        var entries = [String: CustomSortResult.Entry](minimumCapacity: captures.count)
        var rows: [ReviewCustomSort.Row] = []
        rows.reserveCapacity(captures.count)
        for start in stride(from: 0, to: captures.count, by: 24) {
            try Task.checkCancellation()
            let group = captures[start..<min(start + 24, captures.count)]
            var missing: [PhotoCapture] = []
            for capture in group {
                let id = capture.id
                let displayed = marks[id]
                if pending.contains(id) {
                    // Include the photo without racing the writer or caching provisional values.
                    if !sort.needsMarks, let cached = previous[id], cached.files == capture.files {
                        rows.append(cached.row)
                    } else {
                        let keys = sort.keys(for: capture, rating: displayed?.rating,
                                             label: displayed?.color, tagged: displayed?.tagged,
                                             portableLabel: displayed?.label)
                        rows.append(.init(capture: capture, keys: keys))
                    }
                } else if let cached = previous[id], cached.files == capture.files,
                          cached.writeGeneration == (writeGenerations[id] ?? 0), cached.mark == displayed?.local {
                    entries[id] = cached
                    rows.append(cached.row)
                } else {
                    missing.append(capture)
                }
            }
            guard !missing.isEmpty else { continue }
            let dates = sort.needsCaptureDate
                ? await PhotoLibrary.captureDatesConcurrently(for: missing, usesFileCreationFallback: true) : [:]
            let reviewMarks = sort.needsMarks && !sort.needsEditorialMetadata
                ? try await metadata.readReviewMarks(for: missing, readOrder: readOrder) : []
            for (index, capture) in missing.enumerated() {
                try Task.checkCancellation()
                let info = sort.needsEditorialMetadata ? try? await metadata.readReviewMetadata(for: capture, readOrder: readOrder) : nil
                let readMarks = info?.marks ?? (reviewMarks.indices.contains(index) ? reviewMarks[index] : nil)
                let camera = await sort.readCameraFacts(for: capture)
                let crop = sort.needsCrop ? XMPStore.readCrop(for: capture, readOrder: readOrder) : nil
                let displayed = marks[capture.id]
                // Only a readable absence permits a zero, an untagged value or a local color.
                let rating = readMarks?.unreadable.contains(.rating) == false ? (readMarks?.rating ?? 0) : displayed?.rating
                let tagged = readMarks?.unreadable.contains(.tag) == false
                    ? (readMarks?.tagged ?? displayed?.local?.picked ?? false) : displayed?.tagged
                let label = readMarks?.knownLabel
                let color = label.map {
                    LocalLabel.effectiveClass(portable: $0.portable, local: displayed?.local?.label ?? .none)
                } ?? displayed?.color
                let keys = sort.keys(
                    for: capture, metadata: info?.values, camera: camera, captureDate: dates[capture.id],
                    rating: rating, label: color, tagged: tagged,
                    hasCrop: crop, portableLabel: label == nil ? displayed?.label : label?.portable
                )
                let row = ReviewCustomSort.Row(capture: capture, keys: keys)
                if (!sort.needsEditorialMetadata || info != nil)
                    && (!sort.needsMarks || readMarks?.unreadable.isEmpty == true) {
                    entries[capture.id] = CustomSortResult.Entry(
                        files: capture.files, writeGeneration: writeGenerations[capture.id] ?? 0, mark: displayed?.local, row: row
                    )
                }
                rows.append(row)
            }
        }
        try Task.checkCancellation()
        let orderLocale = fileSizeCacheKey.map { _ in Locale.current }
        let orderedIDs = sort.ordered(rows)
        // Even a numeric sort uses localized filename ties.
        let completeFileSizeCacheKey = fileSizeCacheKey.flatMap { key in
            rows.count == captures.count && key.locale == orderLocale && key.locale == .current ? key : nil
        }
        return CustomSortResult(preset: preset, entries: entries, orderedIDs: orderedIDs,
                                completeFileSizeCacheKey: completeFileSizeCacheKey)
    }
}
