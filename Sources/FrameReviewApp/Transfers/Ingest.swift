import AppKit
import Darwin
import Foundation
import FrameReviewCore

struct IngestGPSSample: Equatable, Sendable {
    static let maximumPhotos = 5

    let photoCount: Int
    let sampledCount: Int
    let coordinatesFound: Int

    var likelyAllHaveGPS: Bool {
        sampledCount == Self.maximumPhotos && sampledCount < photoCount && coordinatesFound == sampledCount
    }
}

struct IngestHistoryRoute: Equatable, Sendable {
    let primary: URL?
    let backup: URL?
}

struct IngestSourceHistory: Sendable {
    let route: IngestHistoryRoute
    var entries: [String: IngestSourceHistoryEntry] = [:]
    var problem: String? = nil
}

struct IngestSourceEntry: Identifiable, Sendable {
    let id: UUID
    let lease: FolderLease
    fileprivate var identity: IngestSourceIdentity?
    var captures: [PhotoCapture] = []
    fileprivate var captureDates: [String: CaptureTemplateDate] = [:]
    var gpsReports: [String: CaptureGPSReport] = [:]
    var gpsSample: IngestGPSSample?
    var history: IngestSourceHistory?
    var scanning = false
    var readingLocation = false
    var problem: String?

    init(lease: FolderLease, id: UUID = UUID()) {
        self.lease = lease
        self.id = id
    }

    func preparedCaptureDay(for capture: PhotoCapture, on date: Date, timeZone: TimeZone) -> String? {
        captureDates[capture.id]?.day(on: date, timeZone: timeZone)
    }

    var historyCaptures: [IngestSourceCapture] {
        captures.compactMap { capture in
            guard !capture.hasAmbiguousCompanions else { return nil }
            return IngestSourceCapture(id: capture.id, sourceRoot: lease.url, members: capture.files.map(\.url))
        }
    }

    func incoming(for route: IngestHistoryRoute?) -> Self? {
        guard let route, !captures.isEmpty else { return self }
        guard let history, history.route == route, history.problem == nil else { return nil }
        var incoming = self
        incoming.captures = captures.filter { capture in
            guard let entry = history.entries[capture.id] else { return true }
            return entry.match != .completed
        }
        let ids = Set(incoming.captures.map(\.id))
        incoming.captureDates = captureDates.filter { ids.contains($0.key) }
        incoming.gpsReports = gpsReports.filter { ids.contains($0.key) }
        if gpsSample?.photoCount != incoming.captures.count { incoming.gpsSample = nil }
        return incoming
    }

    var row: IngestSourceRow {
        let status = problem ?? (!scanning && captures.isEmpty ? "No photos found." : nil)
        return .init(id: id, url: lease.url, scanning: scanning, problem: status)
    }
}

struct IngestSourceReads: OptionSet, Sendable {
    let rawValue: UInt8

    static let dates = Self(rawValue: 1)
    static let location = Self(rawValue: 2)
}

private struct IngestSourceIdentity: Equatable, Sendable {
    let directory: IngestDirectorySnapshot
    private let volumeUUID: String?

    init?(_ source: URL) {
        guard let directory = IngestDirectorySnapshot(source) else { return nil }
        self.directory = directory
        volumeUUID = directory.volumeUUID
    }
}

extension IngestDraft {
    var ingestHistoryRoute: IngestHistoryRoute? {
        guard ingestOptions.incremental else { return nil }
        return IngestHistoryRoute(primary: primary?.url, backup: backup?.url)
    }

    var checkingIngestHistory: Bool {
        guard let route = ingestHistoryRoute else { return false }
        return ingestSources.contains { !$0.captures.isEmpty && $0.problem == nil && $0.history?.route != route }
    }
}

struct IngestEjectVolume: Hashable, Sendable {
    let url: URL
    let uuid: String

    static func mounted(containing url: URL) -> Self? {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeUUIDStringKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsEjectable == true,
              values.volumeIsLocal == true, values.volumeIsRemovable == true || values.volumeIsInternal != true,
              let root = values.volume, let uuid = values.volumeUUIDString else { return nil }
        return Self(url: root, uuid: uuid)
    }
}

enum IngestStartField: Hashable {
    case sources, source(String), primaryDestination, backupDestination, destination(String)
    case slug, sequence, folderName, fileNames, metadata
}

struct IngestStartFeedback: Identifiable {
    let id = UUID()
    let field: IngestStartField
    let message: String
}

extension Workspace {
    var manualIngestDefaults: IngestOptions {
        saved.ingestOptions ?? .initialDefaults
    }

    /// Keep a window setting for the next ingest even if this one is cancelled.
    func rememberIngestSetting(_ setting: WritableKeyPath<IngestOptions, Bool>, _ value: Bool, in draft: IngestDraft) {
        guard canEditTransferDraft(draft), draft.ingestOptions[keyPath: setting] != value else { return }
        editIngestDraft(draft) { draft.ingestOptions[keyPath: setting] = value }
        var remembered = saved.ingestOptions ?? .initialDefaults
        remembered[keyPath: setting] = value
        saved.ingestOptions = remembered
        saveWorkspace()
    }

    private func suggestedCard(in draft: IngestDraft) -> URL? {
        guard draft.ingestSources.isEmpty, draft.ingestFolderChoices.isEmpty else { return nil }
        switch draft.cardSelection {
        case .soleCard:
            let cards = draft.ingestMountedVolumes.filter { $0.kind == .card }
            return cards.count == 1 ? cards.first?.url : nil
        case .trigger(let card):
            return draft.ingestMountedVolumes.first { $0.kind == .card && $0.id == card.standardizedFileURL.path }?.url
        case .pendingAccess, .manual:
            return nil
        }
    }

    /// Only suggest a source in an untouched draft. Unchecking a source keeps its folder choice.
    func updateIngestCardAccess(_ draft: IngestDraft, suggestSource: Bool) {
        draft.ingestCardsNeedAccess = draft.ingestMountedVolumes.contains { authorizedIngestVolume($0.url) == nil }
        guard suggestSource, canEditTransferDraft(draft), let card = suggestedCard(in: draft),
              let lease = authorizedIngestVolume(card) else { return }
        addIngestFolders([lease], to: draft)
    }

    /// Where macOS mounts cards. One grant of this folder reaches every card connected later, also after relaunch.
    static let cardsFolder = URL(filePath: "/Volumes", directoryHint: .isDirectory)

    /// A lease for the volume itself, or one opened through a grant of a folder that holds it, such as /Volumes.
    func authorizedIngestVolume(_ volume: URL) -> FolderLease? {
        guard let lease = try? access.authorization(for: volume) else { return nil }
        return FolderLease.reusing(lease, for: volume)
    }

    func beginIngestCardAccess(_ draft: IngestDraft, adding card: URL?) {
        let target = card ?? suggestedCard(in: draft)
        draft.cardSelection = target.map(IngestDraft.CardSelection.pendingAccess) ?? .manual
    }

    func finishIngestCardAccess(_ draft: IngestDraft, granted: Bool) {
        let selection = draft.cardSelection
        draft.cardSelection = .manual
        guard granted, canEditTransferDraft(draft) else { return }
        if case .pendingAccess(let card) = selection,
           draft.ingestMountedVolumes.contains(where: { $0.id == card.standardizedFileURL.path }),
           !draft.ingestSources.contains(where: { $0.lease.url.path == card.path }),
           let lease = authorizedIngestVolume(card) {
            addIngestFolders([lease], to: draft)
        }
        updateIngestCardAccess(draft, suggestSource: false)
    }

    /// Ask once for /Volumes, then check the card that asked, if any.
    func allowAccessToAllCards(_ draft: IngestDraft, adding card: URL? = nil) {
        guard canEditTransferDraft(draft) else { return }
        beginIngestCardAccess(draft, adding: card)
        pickFolders(
            "Allow Access to All Cards", prompt: "Allow", startingAt: Self.cardsFolder, allowingNewFolders: false,
            message: "Click Allow to let the app read every card you connect. You won’t be asked again.",
            transferDraft: draft, onCancel: { [weak self, weak draft] in
                if let draft { self?.finishIngestCardAccess(draft, granted: false) }
            }
        ) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft), let url = urls.first else { return }
            let lease = access.authorize(url)
            if lease.url.resolvingSymlinksInPath().path != Self.cardsFolder.path {
                notice = "To allow access to all cards, choose the Volumes folder itself and click Allow."
            }
            finishIngestCardAccess(draft, granted: true)
        }
    }

    func chooseIngestFolders(_ draft: IngestDraft, startingAt volume: URL? = nil) {
        guard canEditTransferDraft(draft) else { return }
        if let volume, let lease = authorizedIngestVolume(volume) {
            addIngestFolders([lease], to: draft)
            return
        }
        if let volume, draft.ingestMountedVolumes.contains(where: { $0.url.path == volume.path }) {
            allowAccessToAllCards(draft, adding: volume)
            return
        }
        pickFolders("Add Folder", prompt: "Add", startingAt: volume, multiple: true,
                    transferDraft: draft) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft) else { return }
            addIngestFolders(urls.map { access.authorize($0) }, to: draft)
        }
    }

    func addIngestFolders(_ leases: [FolderLease], to draft: IngestDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing else { return }
        var overlapping: [String] = []
        for lease in leases {
            if ingestSourceOverlaps(lease, in: draft) {
                overlapping.append(lease.url.lastPathComponent)
                continue
            }
            let source = IngestSourceEntry(lease: lease)
            if let choice = draft.ingestFolderChoices.firstIndex(where: { $0.url.path == lease.url.path }) {
                draft.ingestFolderChoices[choice] = lease
                let following = Set(draft.ingestFolderChoices.dropFirst(choice + 1).map(\.url.path))
                let position = draft.ingestSources.firstIndex { following.contains($0.lease.url.path) }
                draft.ingestSources.insert(source, at: position ?? draft.ingestSources.endIndex)
            } else {
                draft.ingestFolderChoices.append(lease)
                draft.ingestSources.append(source)
            }
            rescanIngestSource(source.id, in: draft)
        }
        if !overlapping.isEmpty {
            draft.error = "These sources overlap one already added. " + overlapping.joined(separator: ", ")
        }
    }

    func rescanIngestSource(_ id: UUID, in draft: IngestDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing,
              let slot = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        let lease = draft.ingestSources[slot].lease
        draft.invalidatePlan()
        draft.cancelIngestSourceWork(id)
        var source = IngestSourceEntry(lease: lease, id: id)
        source.scanning = true
        draft.ingestSources[slot] = source
        refreshIngestGPSLocations(draft)
        checkIngestDestinations(draft)
        draft.ingestScans[id] = Task { [weak self, weak draft] in
            let scanned: Result<IngestSourceEntry, any Error>
            do {
                scanned = .success(try await Self.scanIngestSource(lease, id: id))
            } catch {
                scanned = .failure(error)
            }
            guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                  let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
            switch scanned {
            case let .success(inventory):
                draft.ingestSources[index] = inventory
                checkIngestDestinations(draft)
                prepareIngestSources(draft)
                await draft.ingestHistoryWork[id]?.task.value
                await draft.ingestSourceWork[id]?.task.value
            case let .failure(error):
                draft.ingestSources[index].scanning = false
                draft.ingestSources[index].problem = error.localizedDescription
                refreshIngestGPSLocations(draft)
            }
            if !Task.isCancelled { draft.ingestScans.removeValue(forKey: id) }
        }
    }

    private func checkIngestHistory(for source: IngestSourceEntry, route: IngestHistoryRoute, in draft: IngestDraft,
                                    refresh: Bool) {
        guard refresh || source.history?.route != route, draft.ingestHistoryWork[source.id]?.route != route,
              let operations else { return }
        draft.ingestHistoryWork.removeValue(forKey: source.id)?.task.cancel()
        let task = Task { [weak self, weak draft] in
            var history = IngestSourceHistory(route: route)
            do {
                history.entries = try await operations.ingestSourceHistory(
                    for: source.historyCaptures, primary: route.primary, backup: route.backup, incremental: true
                )
            } catch is CancellationError {
                return
            } catch {
                history.problem = error.localizedDescription
            }
            guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                  draft.ingestHistoryWork[source.id]?.route == route,
                  let index = draft.ingestSources.firstIndex(where: { $0.id == source.id }) else { return }
            draft.ingestHistoryWork.removeValue(forKey: source.id)
            draft.ingestSources[index].history = history
            checkIngestDestinations(draft)
            prepareIngestSources(draft)
            refreshIngestGPSLocations(draft)
        }
        draft.ingestHistoryWork[source.id] = (route, task)
    }

    /// The inventory is ready before the optional reads, which can follow edits to the draft.
    func prepareIngestSources(_ draft: IngestDraft, locationNeeded: Bool? = nil, duringPreview: Bool = false,
                              refreshFailedHistory: Bool = false) {
        guard dialog === draft, !draft.committing,
              !draft.preparing || duringPreview else { return }
        let requirements = ingestSourceReads(for: draft)
        let needsLocation = (locationNeeded ?? true) && requirements.contains(.location)
        let needsCaptureDate = requirements.contains(.dates)
        let route = draft.ingestHistoryRoute
        if route == nil {
            for work in draft.ingestHistoryWork.values { work.task.cancel() }
            draft.ingestHistoryWork.removeAll()
        }
        for index in draft.ingestSources.indices {
            let inventory = draft.ingestSources[index]
            guard !inventory.scanning, inventory.problem == nil, !inventory.captures.isEmpty else { continue }
            if let route {
                checkIngestHistory(for: inventory, route: route, in: draft,
                                   refresh: refreshFailedHistory && inventory.history?.problem != nil)
            }
            guard let source = inventory.incoming(for: route), !source.captures.isEmpty else {
                draft.ingestSourceWork.removeValue(forKey: inventory.id)?.task.cancel()
                draft.ingestSources[index].readingLocation = false
                continue
            }
            var needed: IngestSourceReads = []
            if needsCaptureDate, source.captureDates.count < source.captures.count {
                needed.insert(.dates)
            }
            if needsLocation, source.gpsReports.count < source.captures.count {
                needed.insert(.location)
            }
            let candidates = Set(source.captures.map(\.id))
            if let existing = draft.ingestSourceWork[source.id], existing.reads == needed,
               existing.candidates == candidates { continue }
            draft.ingestSourceWork.removeValue(forKey: source.id)?.task.cancel()
            draft.ingestSources[index].readingLocation = needed.contains(.location)
            guard !needed.isEmpty else { continue }

            let reads = needed
            let order = preferences.metadataReadOrder
            let task = Task { [weak self, weak draft] in
                let result: Result<IngestSourceEntry, any Error>
                do {
                    result = .success(try await Self.readIngestSource(source, reads: reads, readGPS: {
                        try CaptureGPSReport.read(for: $0, includesGPS: true, readOrder: order)
                    }, didSample: { [weak self, weak draft] sample in
                        guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                              let index = draft.ingestSources.firstIndex(where: { $0.id == source.id }) else { return }
                        draft.ingestSources[index].gpsReports.merge(sample.gpsReports) { _, new in new }
                        draft.ingestSources[index].gpsSample = sample.gpsSample
                    }))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                      let index = draft.ingestSources.firstIndex(where: { $0.id == source.id }) else { return }
                switch result {
                case let .success(prepared):
                    draft.ingestSources[index].captureDates.merge(prepared.captureDates) { _, new in new }
                    draft.ingestSources[index].gpsReports.merge(prepared.gpsReports) { _, new in new }
                    draft.ingestSources[index].gpsSample = prepared.gpsSample
                    draft.ingestSources[index].readingLocation = false
                case let .failure(error):
                    draft.ingestSources[index].readingLocation = false
                    draft.ingestSources[index].problem = error.localizedDescription
                }
                draft.ingestSourceWork.removeValue(forKey: source.id)
                if reads.contains(.location) { refreshIngestGPSLocations(draft) }
                if reads.contains(.dates), draft.ingestOptions.usesCaptureDate { checkIngestDestinations(draft) }
            }
            draft.ingestSourceWork[source.id] = (reads, candidates, task)
        }
    }

    nonisolated static func scanIngestSource(
        _ lease: FolderLease, id: UUID = UUID(), includesGPS: Bool = false,
        readGPS: @escaping @Sendable (PhotoCapture) throws -> CaptureGPSReport = CaptureGPSReport.read(for:),
        didSample: (@MainActor @Sendable (IngestSourceEntry) -> Void)? = nil
    ) async throws -> IngestSourceEntry {
        let root = lease.url
        guard let identity = await Task.detached(priority: .utility, operation: {
            IngestSourceIdentity(root)
        }).value else { throw IngestInputError.unavailableSource }
        try Task.checkCancellation()
        var source = IngestSourceEntry(lease: lease, id: id)
        source.identity = identity
        for try await result in PhotoLibrary.scan(root, recursive: true) where result.isComplete {
            source.captures = result.captures
        }
        if includesGPS, !source.captures.isEmpty {
            return try await readIngestSource(source, reads: .location, readGPS: readGPS, didSample: didSample)
        }
        guard await Task.detached(priority: .utility, operation: {
            IngestSourceIdentity(root) == identity
        }).value else { throw IngestInputError.changedSource(id) }
        try Task.checkCancellation()
        return source
    }

    nonisolated private static func readIngestSource(
        _ source: IngestSourceEntry, reads: IngestSourceReads,
        readGPS: @escaping @Sendable (PhotoCapture) throws -> CaptureGPSReport = CaptureGPSReport.read(for:),
        didSample: (@MainActor @Sendable (IngestSourceEntry) -> Void)?
    ) async throws -> IngestSourceEntry {
        let reader = Task.detached(priority: .utility) {
            var result = source
            let captures = source.captures
            if reads.contains(.location), result.gpsSample == nil {
                let count = min(IngestGPSSample.maximumPhotos, captures.count)
                var indices: Set<Int> = []
                while indices.count < count { indices.insert(Int.random(in: captures.indices)) }
                for index in indices {
                    try Task.checkCancellation()
                    let capture = captures[index]
                    result.gpsReports[capture.id] = try readGPS(capture)
                }
                let found = result.gpsReports.values.count { $0.coordinate != nil }
                result.gpsSample = .init(photoCount: captures.count, sampledCount: count, coordinatesFound: found)
                if let didSample, count < captures.count {
                    try checkIngestSources([source])
                    var sample = result
                    sample.scanning = true
                    await didSample(sample)
                }
            }
            if reads.contains(.dates) {
                for capture in captures where result.captureDates[capture.id] == nil {
                    try Task.checkCancellation()
                    result.captureDates[capture.id] = CaptureTemplateDate(capture)
                }
            }
            if reads.contains(.location) {
                for capture in captures where result.gpsReports[capture.id] == nil {
                    try Task.checkCancellation()
                    result.gpsReports[capture.id] = try readGPS(capture)
                }
            }
            try checkIngestSources([source])
            result.readingLocation = false
            return result
        }
        return try await withTaskCancellationHandler {
            try await reader.value
        } onCancel: {
            reader.cancel()
        }
    }

    func ingestVolumeDidUnmount(at volume: URL, in draft: IngestDraft) {
        guard dialog === draft, volume.isFileURL else { return }
        let path = volume.standardizedFileURL.pathComponents
        switch draft.cardSelection {
        case .trigger(let card), .pendingAccess(let card):
            if card.standardizedFileURL.pathComponents == path { draft.cardSelection = .manual }
        case .soleCard, .manual: break
        }
        let resolved = IngestDirectorySnapshot(volume)?.url.pathComponents ?? path
        let affected = draft.ingestSources.indices.filter { index in
            let source = draft.ingestSources[index]
            return source.lease.url.pathComponents.starts(with: path)
                || (source.identity?.directory.url.pathComponents.starts(with: resolved) ?? false)
        }
        invalidateIngestSources(affected, in: draft, problem: "Source disconnected. Read it again.")
        guard !draft.committing, !draft.isStartingIngest else { return }
        func disconnected(_ lease: FolderLease?) -> Bool {
            guard let url = lease?.url else { return false }
            return url.standardizedFileURL.pathComponents.starts(with: path)
                || url.resolvingSymlinksInPath().pathComponents.starts(with: resolved)
        }
        let lostPrimary = disconnected(draft.primary)
        let lostBackup = disconnected(draft.backup)
        guard lostPrimary || lostBackup else { return }
        // Keep the folders checked, but require fresh access before starting a copy.
        if lostPrimary { draft.primary = nil }
        if lostBackup { draft.backup = nil }
        draft.invalidatePlan()
        checkIngestDestinations(draft)
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    private func invalidateIngestSources(_ indices: [Int], in draft: IngestDraft, problem: String) {
        guard !indices.isEmpty else { return }
        draft.invalidatePlan()
        for index in indices {
            let source = draft.ingestSources[index]
            draft.cancelIngestSourceWork(source.id)
            var disconnected = IngestSourceEntry(lease: source.lease, id: source.id)
            disconnected.problem = problem
            draft.ingestSources[index] = disconnected
        }
        refreshIngestGPSLocations(draft)
        checkIngestDestinations(draft)
    }

    private func invalidateChangedIngestSource(_ id: UUID, in draft: IngestDraft) {
        guard let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        invalidateIngestSources([index], in: draft, problem: IngestInputError.changedSource(id).localizedDescription)
    }

    func removeIngestSource(_ id: UUID, in draft: IngestDraft) {
        guard canEditTransferDraft(draft) else { return }
        draft.cancelIngestSourceWork(id)
        draft.ingestSources.removeAll { $0.id == id }
        draft.invalidatePlan()
        checkIngestDestinations(draft)
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func selectIngestFolder(_ url: URL, in draft: IngestDraft) {
        guard canEditTransferDraft(draft),
              let lease = draft.ingestFolderChoices.first(where: { $0.url.path == url.path }) else { return }
        addIngestFolders([lease], to: draft)
    }

    func setIngestOptions(_ options: IngestOptions, in draft: IngestDraft) {
        guard options != draft.ingestOptions else { return }
        editIngestDraft(draft) { draft.ingestOptions = options }
    }

    private func ingestSourceReads(for draft: IngestDraft) -> IngestSourceReads {
        let preparation = ingestMetadataRules(for: draft).preparation
        var reads: IngestSourceReads = []
        if preferences.automaticLocationLookupEnabled && !preparation.gpsFields.isEmpty { reads.insert(.location) }
        if draft.ingestOptions.needsCaptureDate(for: preparation.referencedVariables) { reads.insert(.dates) }
        return reads
    }

    /// Only a different history route changes which photos will be included. Otherwise
    /// keep in-flight work unless the inputs to that particular operation changed.
    func editIngestDraft(_ draft: IngestDraft, _ edit: () -> Void) {
        let destinations = draft.ingestOptions.destinationOptions
        let route = draft.ingestHistoryRoute
        let reads = ingestSourceReads(for: draft)
        let previous = ingestMetadataRules(for: draft).preparation.locationFill
        edit()
        draft.invalidateMetadataPlan()
        let routeChanged = route != draft.ingestHistoryRoute
        if routeChanged || destinations != draft.ingestOptions.destinationOptions { checkIngestDestinations(draft) }
        if routeChanged || reads != ingestSourceReads(for: draft) { prepareIngestSources(draft) }
        if routeChanged { refreshIngestGPSLocations(draft) }
        else { updateIngestGPSLocations(draft, previous: previous) }
    }

    /// While the form is editable, project names and capacity without rendering metadata or hashing files.
    func checkIngestDestinations(_ draft: IngestDraft) {
        draft.cancelIngestDestinationCheck()
        guard dialog === draft, !draft.preparing, !draft.committing,
              !draft.isStartingIngest, let primary = draft.primary else { return }
        let backup = draft.backup
        let inventory = draft.ingestSources
        let sources = draft.incomingIngestSources
        let options = draft.ingestOptions.destinationOptions
        let historyIsReady = !draft.checkingIngestHistory
        draft.ingestDestinationCheck = Task { [weak self, weak draft] in
            let warning: IngestStartFeedback?
            do {
                try await Task.sleep(for: .milliseconds(300))
                let hasInventory = historyIsReady && !inventory.isEmpty && sources.count == inventory.count
                    && inventory.allSatisfy { !$0.scanning && $0.problem == nil }
                let hasNames = hasInventory && sources.contains(where: { !$0.captures.isEmpty })
                    && (!options.usesSlug || !options.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    && (!options.usesCaptureDate || sources.allSatisfy { $0.captureDates.count == $0.captures.count })
                let worker = Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    let groups = hasNames ? try await Self.makeIngestGroups(
                        sources, options: options, metadata: .init(patch: nil), date: Date(), writePolicy: .default, locations: nil
                    ).0 : []
                    let bytes = hasInventory
                        ? sources.reduce(Int64(0)) { sum, source in sum + source.captures.reduce(0) { $0 + $1.totalBytes } }
                        : nil
                    return try FileOperations.inspectIngestDestinations(
                        groups: groups, sources: inventory.map(\.lease.url), primary: primary.url, backup: backup?.url,
                        incremental: false, incomingBytes: bytes, renamesNewConflicts: options.incremental
                    )
                }
                let shortfall = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                warning = shortfall.map {
                    IngestStartFeedback(field: $0.role == .backup ? .backupDestination : .primaryDestination,
                                        message: "Needs \($0.missingBytes.formatted(.byteCount(style: .file))) more space.")
                }
            } catch is CancellationError {
                return
            } catch FileOperationError.overlappingDestinations {
                // Report a rejected primary/backup pair only when the user tries to start.
                warning = nil
            } catch let error as FileOperationError {
                let field = self?.ingestFieldForPlanningError(error, primary: primary, backup: backup) ?? .fileNames
                warning = IngestStartFeedback(field: field, message: error.localizedDescription)
            } catch {
                warning = nil
            }
            guard !Task.isCancelled, let self, let draft, self.dialog === draft, !draft.isStartingIngest,
                  draft.primary === primary, draft.backup === backup, draft.ingestOptions.destinationOptions == options else { return }
            draft.ingestDestinationWarning = warning
            draft.ingestDestinationCheck = nil
        }
    }

    @discardableResult
    func startIngest(_ draft: IngestDraft) -> Task<Void, Never>? {
        guard canEditTransferDraft(draft) else { return nil }
        let options = draft.ingestOptions
        if let feedback = ingestStartFeedback(for: draft, options: options) {
            draft.error = nil
            draft.ingestNotice = nil
            draft.ingestStartFeedback = feedback
            return nil
        }
        guard !hiddenIngestChanges(draft).requiresReview(draft.acceptedHiddenChanges) else {
            draft.ingestStartFeedback = .init(field: .metadata, message: "Review the hidden metadata changes before starting.")
            return nil
        }
        guard draft.qualifies else { return nil }
        guard let operations else {
            draft.error = operationsError ?? "The transfer journal is unavailable."
            return nil
        }
        let needsHistory = ingestHistoryNeedsReview(draft)
        let hasIncoming = draft.incomingIngestSources.contains { !$0.captures.isEmpty }
        guard let task = previewIngest(draft, operations: operations, startWhenReady: true) else { return nil }
        if !needsHistory, hasIncoming { acceptIngestStart(draft) }
        return task
    }

    private func acceptIngestStart(_ draft: IngestDraft) {
        guard !draft.isStartingIngest else { return }
        let window = transferWindow(for: draft)
        draft.windowPresentationID = nil
        transferWorkflow.window = nil
        if let window {
            window.close()
            if contactSheetWindow?.isVisible != true, previewWindow?.isVisible != true { showGrid() }
        }
    }

    private func ingestHistoryNeedsReview(_ draft: IngestDraft) -> Bool {
        draft.checkingIngestHistory || (draft.ingestOptions.incremental && draft.ingestSources.contains { $0.history?.problem != nil })
    }

    private func ingestStartFeedback(for draft: IngestDraft, options: IngestOptions) -> IngestStartFeedback? {
        guard !draft.ingestSources.isEmpty else {
            return .init(field: .sources, message: "Choose an ingest source.")
        }
        if let failed = draft.ingestSources.first(where: { $0.problem != nil }) {
            return .init(field: .source(failed.lease.url.path), message: failed.problem ?? "Read the ingest source again.")
        }
        if let scanning = draft.ingestSources.first(where: \.scanning) {
            return .init(field: .source(scanning.lease.url.path), message: "Wait for the ingest source to finish reading.")
        }
        guard draft.ingestSources.contains(where: { !$0.captures.isEmpty }) else {
            return .init(field: .sources, message: "Choose an ingest source that contains photos.")
        }
        func reconnect(_ path: String, field: IngestStartField) -> IngestStartFeedback {
            let name = saved.ingestDestinations.first { $0.id == path }?.name ?? URL(filePath: path).lastPathComponent
            return .init(field: field, message: "Reconnect \(name).")
        }
        guard draft.primary != nil else {
            if let path = options.primaryPath { return reconnect(path, field: .primaryDestination) }
            return .init(field: .primaryDestination, message: "Choose the ingest destination.")
        }
        if let path = options.backupPath, draft.backup == nil {
            return reconnect(path, field: .backupDestination)
        }
        if ingestHistoryNeedsReview(draft) { return nil }
        guard let firstCapture = draft.incomingIngestSources.lazy.compactMap({ $0.captures.first }).first else { return nil }
        return ingestOptionsFeedback(options, creatorDetails: draft.creatorDetails, metadataVariables: ingestMetadataVariables(for: draft), firstCapture: firstCapture)
    }

    private func ingestOptionsFeedback(
        _ options: IngestOptions, creatorDetails: CaptionTemplate?, metadataVariables: Set<String>, firstCapture: PhotoCapture
    ) -> IngestStartFeedback? {
        if options.needsSlug(for: metadataVariables), options.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .init(field: .slug, message: "Enter a slug.")
        }

        // Check the naming expressions before planning reads capture dates from the source.
        let date = Date.now
        let captureDay = "2000-01-01"
        do { _ = try options.folderComponents(on: date, captureDay: captureDay) }
        catch { return .init(field: .folderName, message: error.localizedDescription) }
        do {
            _ = try options.outputStem(original: firstCapture.storageStem, on: date, sequence: options.sequenceStart,
                                       captureDay: captureDay)
        }
        catch { return .init(field: .fileNames, message: error.localizedDescription) }
        if let error = options.metadata.validationError ?? creatorDetails?.validationError {
            return .init(field: .metadata, message: error.localizedDescription)
        }
        return nil
    }

    func previewIngest(
        _ draft: IngestDraft, operations: FileOperations, startWhenReady: Bool = false, on date: Date = Date()
    ) -> Task<Void, Never>? {
        guard let primary = draft.primary, dialog === draft else { return nil }
        let activationRevision = ingestTabActivationRevision
        let backup = draft.backup
        let initialSources = draft.ingestSources
        let options = draft.ingestOptions
        let rules = ingestMetadataRules(for: draft)
        let metadataVariables = rules.preparation.referencedVariables
        let metadataName = ingestTemplateName(options.template)
        let historyRoute = draft.ingestHistoryRoute
        let writePolicy = preferences.metadataWriteMode
        let locationOverrides = draft.ingestLocationOverrides.trimmed
        let mayGeocode = startWhenReady && wantsIngestLocationLookup(draft)
        prepareIngestSources(draft, locationNeeded: mayGeocode, refreshFailedHistory: true)
        let pendingHistory = initialSources.compactMap { draft.ingestHistoryWork[$0.id]?.task }
        if !mayGeocode { draft.cancelIngestGPSLookup() }
        return draft.preparePreview(onFinish: { [weak self, weak draft] in
            guard startWhenReady, let self, let draft, self.dialog === draft, draft.isStartingIngest else { return }
            if self.isStoppingTransferForQuit {
                self.cancelTransferDraft(draft)
            } else {
                // A delayed close callback from the original window belongs to its old presentation.
                draft.windowPresentationID = UUID()
                // A failed Start already displays its error. Editing the form restarts the live checks.
                if draft.error == nil { self.checkIngestDestinations(draft) }
                self.presentTransferWindow?(.ingest)
            }
        }) { [self, draft] request in
            defer { withExtendedLifetime([primary, backup].compactMap { $0 } + initialSources.map(\.lease)) {} }
            do {
                for history in pendingHistory {
                    await history.value
                    try Task.checkCancellation()
                }
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                _ = try Self.skippedIngestReceipts(draft.ingestSources, route: historyRoute)
                if let first = draft.incomingIngestSources.lazy.compactMap({ $0.captures.first }).first {
                    if let feedback = self.ingestOptionsFeedback(options, creatorDetails: draft.creatorDetails, metadataVariables: metadataVariables, firstCapture: first) {
                        if startWhenReady { draft.ingestStartFeedback = feedback }
                        else { draft.error = feedback.message }
                        return
                    }
                    if startWhenReady { self.acceptIngestStart(draft) }
                }
                self.prepareIngestSources(draft, locationNeeded: mayGeocode, duringPreview: true)
                let pendingReads = initialSources.compactMap { draft.ingestSourceWork[$0.id]?.task }
                for read in pendingReads {
                    await read.value
                    try Task.checkCancellation()
                }
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                let inventory = draft.ingestSources
                let incoming = draft.incomingIngestSources
                if let source = incoming.first(where: {
                    $0.scanning || $0.problem != nil || (mayGeocode && $0.gpsReports.count < $0.captures.count)
                }) {
                    throw IngestInputError.changedSource(source.id)
                }
                let locations: IngestPlaceResults?
                if mayGeocode && draft.reverseGeocodesGPS {
                    await draft.ingestGPSLookup?.value
                    try Task.checkCancellation()
                    if let resolved = draft.ingestGPSResult, resolved.isCurrent {
                        locations = resolved
                    } else {
                        locations = await self.resolveIngestLocations(incoming, onlineCity: rules.gpsFields.contains(.city))
                        try Task.checkCancellation()
                        draft.ingestGPSResult = locations
                        draft.ingestLocationExamples = locations?.examples(from: incoming, metadata: rules.preparation) ?? IngestLocationExamples()
                    }
                } else {
                    locations = nil
                }
                try Task.checkCancellation()
                let onCheckingCaptures: (@Sendable (Int, Int) -> Void)? = if startWhenReady {
                    { [weak self, weak draft] checked, total in
                        Task { @MainActor [weak self, weak draft] in
                            guard let self, let draft, self.dialog === draft, draft.isCurrentPreview(request),
                                  !draft.committing, checked >= (draft.ingestPreparationProgress?.completed ?? 0) else { return }
                            draft.ingestPreparationProgress = .init(completed: checked, total: total)
                        }
                    }
                } else {
                    nil
                }
                let (preview, locationSummary, sequenceNumbers) = try await self.planIngestWithLocations(
                    sources: inventory, options: options, metadata: rules.preparation, date: date, writePolicy: writePolicy,
                    primary: primary, backup: backup, operations: operations, locations: locations,
                    onCheckingCaptures: onCheckingCaptures
                )
                guard draft.isCurrentPreview(request), self.dialog === draft, draft.ingestOptions == options,
                      draft.ingestLocationOverrides.trimmed == locationOverrides,
                      draft.primary === primary, draft.backup === backup else { return }
                if preview.items.isEmpty {
                    draft.ingestNotice = "No new captures to ingest. \(preview.skippedCaptureCount.formatted()) already ingested."
                }
                if startWhenReady, preview.items.isEmpty {
                    self.recordJobLog(jobID: nil, workflow: .ingest, step: "No new captures",
                                      message: "\(preview.skippedCaptureCount.formatted()) already ingested. No files copied.",
                                      affectedPath: primary.url.path)
                    return
                }
                draft.review = ReviewedIngest(
                    preview: preview, sequences: sequenceNumbers, primary: primary, backup: backup,
                    options: options, writePolicy: writePolicy, readOrder: rules.preparation.readOrder, overrides: locationOverrides,
                    template: .init(name: metadataName, hasChanges: rules.preparation.hasWork),
                    metadataVariables: metadataVariables, locations: locationSummary
                )
                if startWhenReady {
                    await self.commitTransfer(draft, activatingIngestIfUnchanged: activationRevision)?.value
                    if self.dialog === draft { draft.review = nil }
                }
            } catch IngestInputError.changedSource(let id) {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                self.invalidateChangedIngestSource(id, in: draft)
                if startWhenReady {
                    let field = draft.ingestSources.first(where: { $0.id == id })
                        .map { IngestStartField.source($0.lease.url.path) } ?? .sources
                    draft.ingestStartFeedback = .init(field: field, message: "The source changed. Read it again.")
                }
            } catch let error as IngestSequenceError {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                if startWhenReady { draft.ingestStartFeedback = .init(field: .sequence, message: error.localizedDescription) }
                throw error
            } catch let error as XMPStoreError {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                if startWhenReady { draft.ingestStartFeedback = .init(field: .metadata, message: error.localizedDescription) }
                throw error
            } catch let error as FileOperationError {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                if startWhenReady, let field = self.ingestFieldForPlanningError(error, primary: primary, backup: backup) {
                    draft.ingestStartFeedback = .init(field: field, message: error.localizedDescription)
                }
                throw error
            }
        }
    }

    private func ingestFieldForPlanningError(
        _ error: FileOperationError, primary: FolderLease, backup: FolderLease?
    ) -> IngestStartField? {
        func destinationField(for url: URL) -> IngestStartField? {
            let path = url.resolvingSymlinksInPath().pathComponents
            if let backup, path.starts(with: backup.url.resolvingSymlinksInPath().pathComponents) { return .backupDestination }
            if path.starts(with: primary.url.resolvingSymlinksInPath().pathComponents) { return .primaryDestination }
            return nil
        }
        switch error {
        case .requiresAPFS(let url), .ingestDestinationWithinSource(let url, _):
            return destinationField(for: url) ?? .primaryDestination
        case .unavailable(let url, _), .io(let url, _), .unfinishedIngestFolder(let url): return destinationField(for: url)
        case .overlappingDestinations: return .backupDestination
        case .invalidRecipe: return .fileNames
        default: return nil
        }
    }

    var ingestCreatorDefaults: CaptionTemplate { saved.creatorDefaults ?? CaptionTemplate() }

    func ingestMetadataRules(for draft: IngestDraft) -> IngestMetadataRules {
        var rules = draft.metadataRules(defaults: ingestCreatorDefaults)
        rules.preparation.readOrder = preferences.metadataReadOrder
        return rules
    }

    func setCreatorDetails(_ details: CaptionTemplate, for draft: IngestDraft) {
        guard canEditTransferDraft(draft) else { return }
        let current = ingestMetadataRules(for: draft)
        var edits = draft.creatorDetails ?? CaptionTemplate()
        for field in current.creatorFields {
            var previous = CaptionTemplate()
            previous.copyIngestField(field, from: current.form)
            var next = CaptionTemplate()
            next.copyIngestField(field, from: details)
            let keep = details.ingestPreservedFields?.contains(field) == true
            if previous != next || (current.form.ingestPreservedFields?.contains(field) == true) != keep {
                edits.copyIngestField(field, from: details)
                edits.keepIncomingInIngest(keep, for: field)
                if !details.isTemplateFieldChecked(field) { edits.setApplied(false, for: field) }
            }
        }
        editIngestDraft(draft) { draft.creatorDetails = edits }
    }

    func ingestMetadataVariables(for draft: IngestDraft) -> Set<String> {
        ingestMetadataRules(for: draft).preparation.referencedVariables
    }

    func previewIngestSample(_ draft: IngestDraft) async throws -> IngestSample? {
        guard dialog === draft, !draft.preparing, !draft.committing, let operations, let primary = draft.primary,
              let source = draft.incomingIngestSources.first(where: { !$0.captures.isEmpty }),
              let capture = source.captures.first else { return nil }
        let backup = draft.backup
        let options = draft.ingestOptions
        let rules = ingestMetadataRules(for: draft)
        let date = Date()
        let locations = preferences.automaticLocationLookupEnabled && draft.reverseGeocodesGPS ? draft.ingestGPSResult : nil
        let writePolicy = preferences.metadataWriteMode
        var input = source
        input.captures = [capture]
        let group = try await Self.makeIngestGroups(
            [input], options: options, metadata: rules.preparation, date: date, writePolicy: writePolicy, locations: locations
        ).0.first
        try Task.checkCancellation()
        defer { withExtendedLifetime([source.lease, primary, backup].compactMap { $0 }) {} }
        guard let group, let sample = try await operations.previewIngestSample(
            group, primary: primary.url, backup: backup?.url, renamesNewConflicts: options.incremental, date: date
        ) else { return nil }
        return IngestSample(sourceName: sample.sourceName, relativeName: sample.relativeName, patch: sample.patch)
    }

    var ingestTemplateChoices: [CaptionTemplatePreset] {
        IngestMetadataPresets.templates + templateLibrary.namedPresets
    }

    func ingestTemplate(_ choice: IngestTemplateChoice?) -> CaptionTemplatePreset? {
        switch choice {
        case .current:
            CaptionTemplatePreset(id: UUID(), name: "Current Template", template: templateLibrary.current,
                                  ingestLayout: templateLibrary.current == IngestMetadataPresets.freelance.template
                                      ? IngestMetadataPresets.freelance.ingestLayout : nil)
        case .named(let id): ingestTemplateChoices.first { $0.id == id }
        case nil: nil
        }
    }

    func ingestTemplateName(_ choice: IngestTemplateChoice?) -> String? {
        ingestTemplate(choice)?.name
    }

    /// Replace operations, leaving the photographer’s field layout alone.
    @discardableResult
    func loadIngestTemplate(_ choice: IngestTemplateChoice, in draft: IngestDraft) -> Bool {
        guard let preset = ingestTemplate(choice) else { return false }
        var options = draft.ingestOptions
        options.load(preset, choice: choice)
        let locations = TemplateLocations.extract(from: &options.metadata)
        return setIngestTemplateState(
            .init(choice: choice, metadata: options.metadata, locations: locations), in: draft
        )
    }

    @discardableResult
    func setIngestTemplateState(_ state: IngestTemplateState, in draft: IngestDraft) -> Bool {
        guard canEditTransferDraft(draft) else { return false }
        editIngestDraft(draft) {
            var options = draft.ingestOptions
            options.template = state.choice
            options.metadata = state.metadata
            draft.acceptedHiddenChanges = nil
            draft.ingestOptions = options
            draft.ingestLocationOverrides = state.locations
            draft.creatorDetails = state.creatorDetails
            draft.ingestTemplateRevision += 1
        }
        return true
    }

    /// Save the fields as shown, including City, State and Country, as a named template.
    func saveIngestTemplate(named name: String, from draft: IngestDraft) throws {
        guard canEditTransferDraft(draft) else { return }
        let displayed = ingestMetadataRules(for: draft).form
        let template = draft.ingestLocationOverrides.storing(in: displayed)
        let preset = try saveNamedCaptionTemplate(template, named: name, ingestLayout: metadataLayout(for: .ingest))
        draft.ingestOptions.metadata = displayed
        draft.creatorDetails = nil
        draft.ingestOptions.template = .named(preset.id)
    }

    func deleteIngestTemplate(_ preset: CaptionTemplatePreset, from draft: IngestDraft) throws {
        guard canEditTransferDraft(draft) else { return }
        try deleteNamedCaptionTemplate(preset.id)
        if draft.ingestOptions.template == .named(preset.id) { draft.ingestOptions.template = nil }
    }

    func planIngest(
        sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date, writePolicy: MetadataWritePolicy = .default,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations
    ) async throws -> IngestPreview {
        var inventory = sources
        if options.incremental {
            let route = IngestHistoryRoute(primary: primary.url, backup: backup?.url)
            let entries = try await operations.ingestSourceHistory(for: sources.flatMap(\.historyCaptures),
                                                                   primary: route.primary, backup: route.backup, incremental: true)
            for index in inventory.indices {
                inventory[index].history = IngestSourceHistory(route: route, entries: entries)
            }
        }
        return try await planIngestWithLocations(sources: inventory, options: options, metadata: .init(patch: patch), date: date,
                                                 writePolicy: writePolicy, primary: primary, backup: backup,
                                                 operations: operations, locations: nil).0
    }

    nonisolated private static func skippedIngestReceipts(
        _ sources: [IngestSourceEntry], route: IngestHistoryRoute?
    ) throws -> [IngestSourceCaptureReceipt] {
        guard let route else { return [] }
        var skipped: [IngestSourceCaptureReceipt] = []
        for source in sources where !source.captures.isEmpty {
            guard let history = source.history, history.route == route else { throw IngestInputError.historyUnavailable(nil) }
            if let problem = history.problem { throw IngestInputError.historyUnavailable(problem) }
            for capture in source.captures {
                guard let entry = history.entries[capture.id] else { continue }
                switch entry.match {
                case .new, .incomplete: continue
                case .completed:
                    guard let receipt = entry.receipt else { throw IngestInputError.historyUnavailable(nil) }
                    skipped.append(receipt)
                }
            }
        }
        return skipped
    }

    private func planIngestWithLocations(
        sources: [IngestSourceEntry], options: IngestOptions, metadata: MetadataTemplatePreparation, date: Date, writePolicy: MetadataWritePolicy,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations, locations: IngestPlaceResults?,
        onCheckingCaptures: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> (IngestPreview, IngestLocationSummary, IngestSequenceNumbers) {
        let route = IngestHistoryRoute(primary: primary.url, backup: backup?.url)
        let skipped = try Self.skippedIngestReceipts(sources, route: options.incremental ? route : nil)
        var incoming = sources.compactMap { $0.incoming(for: options.incremental ? route : nil) }
        if !options.incremental {
            // Ordinary ingests record source history too, so the next Incremental Ingest can find them.
            let entries = try await operations.ingestSourceHistory(for: sources.flatMap(\.historyCaptures),
                                                                   primary: route.primary, backup: route.backup, incremental: false)
            for index in incoming.indices {
                incoming[index].history = IngestSourceHistory(route: route, entries: entries)
            }
        }
        try Task.checkCancellation()
        try await Self.recheckIngestSources(sources, captures: !skipped.isEmpty || locations != nil || metadata.needsPlace)
        let (groups, locationSummary, sequenceNumbers) = try await Self.makeIngestGroups(
            incoming, options: options, metadata: metadata, date: date, writePolicy: writePolicy, locations: locations
        )
        guard !groups.isEmpty || !skipped.isEmpty else { throw IngestInputError.noMatchingFiles }
        try Task.checkCancellation()
        let preview = try await operations.previewIngest(
            groups: groups, primary: primary.url, backup: backup?.url,
            sourceRoots: sources.map(\.lease.url), sourceHistorySkippedReceipts: skipped,
            renamesNewConflicts: options.incremental, date: date,
            onCheckingCaptures: onCheckingCaptures
        )
        try await Self.recheckIngestSources(sources)
        return (preview, locationSummary, sequenceNumbers)
    }

    @concurrent nonisolated private static func recheckIngestSources(
        _ sources: [IngestSourceEntry], captures: Bool = false
    ) async throws {
        try checkIngestSources(sources, captures: captures)
        try Task.checkCancellation()
    }

    func confirmPreparedIngest(
        _ preview: IngestPreview, sources: [IngestSourceEntry], finish: IngestFinishAction?,
        operations: FileOperations, context: ExportIngestContext? = nil, validate: @MainActor () throws -> Void
    ) async throws -> FileJob {
        try await Self.recheckIngestSources(sources, captures: preview.skippedCaptureCount > 0)
        try validate()
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            throw HandoffAdmissionError(reason: block)
        }
        return try await operations.confirmIngest(preview, after: finish, context: context)
    }

    nonisolated private static func checkIngestSources(_ sources: [IngestSourceEntry], captures: Bool = false) throws {
        for source in sources {
            try Task.checkCancellation()
            if let identity = source.identity, IngestSourceIdentity(source.lease.url) != identity {
                throw IngestInputError.changedSource(source.id)
            }
            if captures, try PhotoLibrary.firstChangedReviewedCapture(source.captures.filter { !$0.hasAmbiguousCompanions }) != nil {
                throw IngestInputError.changedSource(source.id)
            }
        }
    }

    private static let ingestOptionsChanged = "Ingest settings changed. Start Ingest again."

    func commitIngest(_ draft: IngestDraft, operations: FileOperations, activationRevision: UUID) -> Task<Void, Never>? {
        guard dialog === draft, let review = draft.review, !review.preview.items.isEmpty else { return nil }
        guard !hiddenIngestChanges(draft).requiresReview(draft.acceptedHiddenChanges) else {
            draft.invalidatePlan()
            draft.ingestStartFeedback = .init(field: .metadata, message: "Review the hidden metadata changes before starting.")
            return nil
        }
        guard review.matches(draft, policy: preferences.metadataWriteMode, order: preferences.metadataReadOrder) else {
            draft.invalidatePlan()
            draft.error = Self.ingestOptionsChanged
            return nil
        }
        let preview = review.preview
        let primary = review.primary
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            draft.error = block
            return nil
        }
        let sources = draft.ingestSources
        let backup = review.backup
        let locationSummary = review.locations
        draft.committing = true
        draft.error = nil
        let task = Task {
            defer {
                draft.committing = false
                transferWorkflow.commitTask = nil
            }
            do {
                let context = ExportIngestContext(slug: review.options.slug, templateName: review.template.name)
                let job = try await confirmPreparedIngest(preview, sources: sources, finish: .openFirst,
                                                         operations: operations, context: context) {
                    guard self.dialog === draft, draft.ingestPreview != nil else { throw CancellationError() }
                    guard review.matches(draft, policy: self.preferences.metadataWriteMode, order: self.preferences.metadataReadOrder) else {
                        draft.invalidatePlan()
                        throw HandoffAdmissionError(reason: Self.ingestOptionsChanged)
                    }
                }
                guard job.items.contains(where: { $0.role == .primary }) else {
                    throw FileOperationError.noFiles
                }
                try launchConfirmedIngest(job, sources: sources.map(\.lease), primary: primary, backup: backup,
                                          ejectWhenComplete: false, activationRevision: activationRevision)
                if preview.skippedCaptureCount > 0 {
                    let count = preview.skippedCaptureCount
                    let captures = count == 1 ? "capture" : "captures"
                    recordJobLog(jobID: job.id, workflow: .ingest, step: "Incremental",
                                 message: "Skipped \(count) previously verified \(captures).")
                }
                if let error = locationSummary.lookupError {
                    recordJobLog(jobID: job.id, workflow: .ingest, severity: .warning,
                                 step: "Offline location", message: error)
                }
                if let error = locationSummary.onlineLookupError {
                    recordJobLog(jobID: job.id, workflow: .ingest, severity: .warning,
                                 step: "Online location", message: error)
                }
                if let warning = locationSummary.templateWarning {
                    recordJobLog(jobID: job.id, workflow: .ingest, severity: .warning, step: "Template GPS", message: warning)
                }
                if locationSummary.unresolved > 0 {
                    let count = locationSummary.unresolved
                    let first = job.items.first { $0.role == .primary && $0.source.path == locationSummary.firstUnresolvedPath }
                    recordJobLog(jobID: job.id, workflow: .ingest, severity: .warning, step: "Location needed",
                                 message: "\(count) selected \(count == 1 ? "capture needs" : "captures need") location details entered manually.",
                                 affectedPath: first?.destination.path ?? locationSummary.firstUnresolvedPath,
                                 attention: .untilAcknowledged)
                }
                var next = review.sequences.recorded(in: review.options)
                next.metadata = review.overrides.storing(in: next.metadata)
                next.primaryPath = primary.url.path
                next.backupPath = backup?.url.path
                if next.usesIngestNumber(for: review.metadataVariables), next.ingestNumber < Int.max {
                    next.ingestNumber += 1
                }
                saved.ingestOptions = next
                for lease in [primary, backup].compactMap({ $0 }) {
                    rememberIngestDestination(lease)
                }
                saveWorkspace()
                finishTransferDraft(draft)
            } catch is CancellationError {
                return
            } catch IngestInputError.changedSource(let id) {
                invalidateChangedIngestSource(id, in: draft)
            } catch {
                draft.error = error.localizedDescription
            }
        }
        transferWorkflow.commitTask = task
        return task
    }
}

extension Workspace {
    func openVerifiedIngestFolder(
        _ action: IngestFinishAction?, folder: URL, atCompletion: Bool, root: FolderLease?
    ) {
        let background: Bool
        switch (action, atCompletion) {
        case (.openFirst, false), (.openAtCompletion, true): background = false
        case (.openFirstInBackground, false), (.openAtCompletionInBackground, true): background = true
        default: return
        }
        openIngestFolder(folder, inBackground: background, root: root)
    }

    func openIngestFolder(_ folder: URL, inBackground background: Bool, root: FolderLease?) {
        let path = folder.resolvingSymlinksInPath().path
        if let existing = tabs.first(where: { $0.lease.url.resolvingSymlinksInPath().path == path }) {
            if !background {
                activate(existing)
                showGrid()
            }
            return
        }
        let parent = root ?? (try? access.authorization(for: folder))
        let lease = FolderLease.reusing(parent, for: folder)
        access.remember(lease, asRecent: true)
        addTab(lease, activateTab: !background)
        if !background { showGrid() }
    }

    func ejectCompletedIngestVolumes(_ volumes: Set<IngestEjectVolume>) {
        guard !volumes.isEmpty else { return }
        Task {
            let failures = await Task.detached(priority: .utility) {
                volumes.compactMap { volume -> String? in
                    guard IngestEjectVolume.mounted(containing: volume.url) == volume else { return nil }
                    do {
                        try NSWorkspace.shared.unmountAndEjectDevice(at: volume.url)
                        return nil
                    } catch {
                        return "\(volume.url.lastPathComponent). \(error.localizedDescription)"
                    }
                }
            }.value
            if !failures.isEmpty { notice = "Files were verified. Some source volumes could not be ejected.\n\n" + failures.joined(separator: "\n") }
        }
    }

    private func ingestSourceOverlaps(_ lease: FolderLease, in draft: IngestDraft) -> Bool {
        let path = lease.url.resolvingSymlinksInPath().pathComponents
        return draft.ingestSources.contains {
            let existing = $0.lease.url.resolvingSymlinksInPath().pathComponents
            return path.starts(with: existing) || existing.starts(with: path)
        }
    }

    @concurrent nonisolated private static func makeIngestGroups(
        _ sources: [IngestSourceEntry], options: IngestOptions, metadata: MetadataTemplatePreparation, date: Date,
        writePolicy: MetadataWritePolicy, locations: IngestPlaceResults?
    ) async throws -> ([IngestGroup], IngestLocationSummary, IngestSequenceNumbers) {
        try Task.checkCancellation()
        let run = MetadataTemplateRun(date: date, slug: options.slug,
                                      ingestSequence: IngestOptions.formatSequence(options.ingestNumber, digits: options.ingestNumberDigits))
        let timeZone = run.timeZone
        let metadataVariables = metadata.referencedVariables
        let needsCaptureDate = options.needsCaptureDate(for: metadataVariables)
        let usesSequence = options.usesSequence(for: metadataVariables)
        var numbers = IngestSequenceNumbers(options)
        guard sources.contains(where: { !$0.captures.isEmpty }) else { return ([], IngestLocationSummary(), numbers) }
        let fixedFolder = options.folderUsesCaptureDate ? nil : try options.folderComponents(on: date, timeZone: timeZone)
        var groups: [IngestGroup] = []
        let gpsLocations = metadata.gpsFields.isEmpty ? nil : locations
        var locationSummary = IngestLocationSummary(lookupError: gpsLocations?.error,
                                                    onlineLookupError: metadata.gpsFields.contains(.city) ? gpsLocations?.onlineLookupError : nil)
        var warnings = TemplateLocationWarnings()
        for source in sources {
            let root = source.lease.url.resolvingSymlinksInPath()
            for capture in source.captures {
                try Task.checkCancellation()
                guard capture.files.contains(where: { $0.kind.isImage }) else { continue }
                guard !capture.hasAmbiguousCompanions else { throw IngestInputError.ambiguous(capture.filename) }
                let captureDate: CaptureTemplateDate?
                if needsCaptureDate || metadata.needsCaptureDate {
                    guard capture.primary.isCurrent(), capture.raster?.isCurrent() != false else {
                        throw IngestInputError.changedSource(source.id)
                    }
                    captureDate = source.captureDates[capture.id] ?? CaptureTemplateDate(capture)
                } else {
                    captureDate = nil
                }
                let captureDay = captureDate?.day(on: date, timeZone: timeZone)
                let folder = try fixedFolder ?? options.folderComponents(on: date, timeZone: timeZone, captureDay: captureDay)
                let sequence = usesSequence ? try numbers.take(on: captureDay) : options.sequenceStart
                let outputStem = try options.outputStem(original: capture.storageStem, on: date, sequence: sequence,
                                                        timeZone: timeZone, captureDay: captureDay)
                let prepared = try metadata.prepare(
                    capture, run: run, sequence: IngestOptions.formatSequence(sequence, digits: options.sequenceDigits), date: captureDate,
                    report: source.gpsReports[capture.id], locations: gpsLocations, summary: &locationSummary
                )
                let capturePatch = prepared.patch
                warnings.record(prepared.unresolved)
                var files = capture.files.filter { capturePatch == nil || $0.kind != .xmp }.map(\.url)
                if capturePatch == nil, !files.contains(capture.sidecar), FileManager.default.fileExists(atPath: capture.sidecar.path) {
                    files.append(capture.sidecar)
                }
                groups.append(IngestGroup(
                    files: files, relativeDirectory: folder, outputStem: outputStem,
                    metadata: capturePatch.map {
                        PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: $0,
                                          writePolicy: writePolicy, readOrder: metadata.readOrder)
                    },
                    expectedNoSidecar: capturePatch == nil && !files.contains(capture.sidecar) ? capture.sidecar : nil,
                    sourceRoot: root, reviewedCapture: capturePatch == nil && gpsLocations == nil ? nil : capture,
                    sourceReceipt: source.history?.entries[capture.id]?.receipt,
                    incompleteJobs: source.history?.entries[capture.id]?.incompleteJobs ?? []
                ))
            }
        }
        locationSummary.templateWarning = warnings.message(lookupAllowed: true, results: nil)
        return (groups, locationSummary, numbers)
    }
}

private enum IngestInputError: LocalizedError {
    case ambiguous(String)
    case unavailableSource
    case changedSource(UUID)
    case noMatchingFiles
    case historyUnavailable(String?)

    var errorDescription: String? {
        switch self {
        case .ambiguous(let filename): "\(filename) has overlapping companion names. Resolve them before ingesting."
        case .unavailableSource: "Source unavailable. Read it again."
        case .changedSource: "Source changed. Read it again."
        case .noMatchingFiles: "No photos are available to ingest."
        case .historyUnavailable(let problem): problem ?? "Ingest history is unavailable. Read the source again."
        }
    }
}
