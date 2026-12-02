import AppKit
import Darwin
import DiskArbitration
import Foundation
import FrameReviewCore
import IOKit.storage

struct IngestGPSSample: Equatable, Sendable {
    static let maximumPhotos = 5

    let photoCount: Int
    let sampledCount: Int
    let coordinatesFound: Int

    var likelyAllHaveGPS: Bool {
        sampledCount == Self.maximumPhotos && sampledCount < photoCount && coordinatesFound == sampledCount
    }
}

struct IngestSourceEntry: Identifiable, Sendable {
    let id: UUID
    let lease: FolderLease
    fileprivate var identity: IngestSourceIdentity?
    var captures: [PhotoCapture] = []
    var gpsReports: [String: CaptureGPSReport] = [:]
    var gpsSample: IngestGPSSample?
    var scanning = false
    var problem: String?

    init(lease: FolderLease, id: UUID = UUID()) {
        self.lease = lease
        self.id = id
    }

    var row: IngestSourceRow {
        let status = problem ?? (!scanning && captures.isEmpty ? "No photos found." : nil)
        return .init(id: id, url: lease.url, scanning: scanning, problem: status)
    }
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

enum IngestMountedVolumeKind: Sendable {
    case card, drive

    var symbol: String { self == .card ? "sdcard" : "externaldrive" }
    var label: String { self == .card ? "Memory card" : "Drive" }

    fileprivate init(url: URL, session: DASession?) {
        guard let session, let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else {
            self = .drive
            return
        }
        let description = DADiskCopyDescription(disk) as? [String: Any]
        let deviceProtocol = description?[kDADiskDescriptionDeviceProtocolKey as String] as? String
        self = deviceProtocol == kIOPropertyPhysicalInterconnectTypeSecureDigital || Self.hasCardCharacteristics(disk)
            ? .card : .drive
    }

    private static func hasCardCharacteristics(_ disk: DADisk) -> Bool {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        // Some readers expose card information in their storage driver rather than the volume description.
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let properties = IORegistryEntrySearchCFProperty(
            media, kIOServicePlane, kIOPropertyCardCharacteristicsKey as CFString, nil, options
        ) as? [String: Any]
        return properties?.isEmpty == false
    }
}

enum IngestStartField: Hashable {
    case sources, source(String), primaryDestination, backupDestination
    case jobName, folderName, fileNames, metadata
}

struct IngestStartFeedback: Identifiable {
    let id = UUID()
    let field: IngestStartField
    let message: String
}

extension Workspace {
    var manualIngestDefaults: IngestOptions {
        (saved.ingestOptions ?? .initialManualDefaults).forManualIngest
    }

    func openIngestForMountedCard(at url: URL) {
        guard preferences.opensIngestForMemoryCards, dialog == nil else { return }
        Task { [weak self] in
            let isMemoryCard = await Task.detached(priority: .utility) {
                guard let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsRemovableKey]),
                      values.volumeIsLocal == true else { return false }
                if IngestMountedVolumeKind(url: url, session: DASessionCreate(nil)) == .card { return true }
                // Some USB card readers report generic removable storage. Camera cards normally include DCIM.
                guard values.volumeIsRemovable == true else { return false }
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.appending(path: "DCIM").path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }.value
            guard let self, isMemoryCard, preferences.opensIngestForMemoryCards, dialog == nil else { return }
            beginIngest()
        }
    }

    func refreshIngestMountedVolumes(_ draft: TransferDraft) {
        Task { [weak self, weak draft] in
            let volumes = await Task.detached(priority: .utility) {
                let keys: [URLResourceKey] = [
                    .volumeNameKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRemovableKey
                ]
                let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? []
                let session = DASessionCreate(nil)
                return mounted.compactMap { url -> IngestMountedVolume? in
                    guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == true else { return nil }
                    let kind = IngestMountedVolumeKind(url: url, session: session)
                    guard kind == .card || values.volumeIsRemovable == true || values.volumeIsInternal == false
                            || (values.volumeIsInternal == nil && values.volumeIsEjectable == true) else { return nil }
                    return IngestMountedVolume(url: url, name: values.volumeName ?? url.lastPathComponent, kind: kind)
                }.sorted {
                    if $0.kind != $1.kind { return $0.kind == .card }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            }.value
            guard let self, let draft, dialog === draft else { return }
            draft.ingestMountedVolumes = volumes
        }
    }

    func chooseIngestFolders(_ draft: TransferDraft, startingAt volume: URL? = nil) {
        guard draft.purpose == .ingest, canEditTransferDraft(draft) else { return }
        if let volume, let lease = try? access.authorization(for: volume),
           lease.url.resolvingSymlinksInPath().path == volume.resolvingSymlinksInPath().path {
            addIngestFolders([lease], to: draft)
            return
        }
        pickFolders("Add Folder", prompt: "Add", startingAt: volume, multiple: true,
                    transferDraft: draft) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft) else { return }
            addIngestFolders(urls.map { access.authorize($0) }, to: draft)
        }
    }

    func addIngestFolders(_ leases: [FolderLease], to draft: TransferDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing else { return }
        var overlapping: [String] = []
        for lease in leases {
            if ingestSourceOverlaps(lease, in: draft) {
                overlapping.append(lease.url.lastPathComponent)
                continue
            }
            draft.ingestGPSOverride = nil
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

    func rescanIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing,
              let slot = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        let lease = draft.ingestSources[slot].lease
        draft.invalidatePlan()
        draft.ingestSources[slot].captures = []
        draft.ingestSources[slot].gpsReports = [:]
        draft.ingestSources[slot].gpsSample = nil
        draft.ingestSources[slot].scanning = true
        draft.ingestSources[slot].problem = nil
        refreshIngestGPSLocations(draft)
        draft.ingestScans[id]?.cancel()
        draft.ingestScans[id] = Task { [weak self, weak draft] in
            let scanned: Result<IngestSourceEntry, any Error>
            do {
                let source = try await Self.scanIngestSource(
                    lease, id: id, includesGPS: true,
                    didSample: { [weak self, weak draft] sample in
                        guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                              let index = draft.ingestSources.firstIndex(where: { $0.id == id }),
                              draft.ingestSources[index].scanning else { return }
                        draft.ingestSources[index] = sample
                    }
                )
                scanned = .success(source)
            } catch {
                scanned = .failure(error)
            }
            guard !Task.isCancelled, let self, let draft, self.dialog === draft,
                  let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
            switch scanned {
            case let .success(source):
                draft.ingestSources[index] = source
            case let .failure(error):
                draft.ingestSources[index].captures = []
                draft.ingestSources[index].gpsReports = [:]
                draft.ingestSources[index].gpsSample = nil
                draft.ingestSources[index].problem = error.localizedDescription
            }
            draft.ingestSources[index].scanning = false
            draft.ingestScans.removeValue(forKey: id)
            self.refreshIngestGPSLocations(draft)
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
            let listed = source
            let reader = Task.detached(priority: .utility) {
                var scanned = listed
                let captures = listed.captures
                let count = min(IngestGPSSample.maximumPhotos, captures.count)
                var sampleIndices: Set<Int> = []
                while sampleIndices.count < count {
                    sampleIndices.insert(Int.random(in: captures.indices))
                }
                for index in sampleIndices {
                    try Task.checkCancellation()
                    let capture = captures[index]
                    scanned.gpsReports[capture.id] = try readGPS(capture)
                }
                let found = scanned.gpsReports.values.count { $0.coordinate != nil }
                scanned.gpsSample = .init(photoCount: captures.count, sampledCount: count, coordinatesFound: found)
                if let didSample, count < captures.count {
                    guard IngestSourceIdentity(root) == identity else { throw IngestInputError.changedSource(id) }
                    try Task.checkCancellation()
                    var sample = scanned
                    sample.scanning = true
                    await didSample(sample)
                }
                for capture in captures where scanned.gpsReports[capture.id] == nil {
                    try Task.checkCancellation()
                    scanned.gpsReports[capture.id] = try readGPS(capture)
                }
                return scanned
            }
            source = try await withTaskCancellationHandler {
                try await reader.value
            } onCancel: { reader.cancel() }
        }
        guard await Task.detached(priority: .utility, operation: {
            IngestSourceIdentity(root) == identity
        }).value else { throw IngestInputError.changedSource(id) }
        try Task.checkCancellation()
        return source
    }

    func ingestVolumeDidUnmount(at volume: URL, in draft: TransferDraft) {
        guard dialog === draft, volume.isFileURL else { return }
        let path = volume.standardizedFileURL.pathComponents
        let resolved = IngestDirectorySnapshot(volume)?.url.pathComponents ?? path
        let affected = draft.ingestSources.indices.filter { index in
            let source = draft.ingestSources[index]
            return source.lease.url.pathComponents.starts(with: path)
                || (source.identity?.directory.url.pathComponents.starts(with: resolved) ?? false)
        }
        invalidateIngestSources(affected, in: draft, problem: "Source disconnected. Read it again.")
    }

    private func invalidateIngestSources(_ indices: [Int], in draft: TransferDraft, problem: String) {
        guard !indices.isEmpty else { return }
        draft.invalidatePlan()
        for index in indices {
            draft.ingestScans.removeValue(forKey: draft.ingestSources[index].id)?.cancel()
            draft.ingestSources[index].captures = []
            draft.ingestSources[index].gpsReports = [:]
            draft.ingestSources[index].gpsSample = nil
            draft.ingestSources[index].scanning = false
            draft.ingestSources[index].problem = problem
        }
        refreshIngestGPSLocations(draft)
    }

    private func invalidateChangedIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        invalidateIngestSources([index], in: draft, problem: IngestInputError.changedSource(id).localizedDescription)
    }

    func removeIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard canEditTransferDraft(draft) else { return }
        draft.ingestScans.removeValue(forKey: id)?.cancel()
        draft.ingestSources.removeAll { $0.id == id }
        draft.ingestGPSOverride = nil
        draft.invalidatePlan()
        refreshIngestGPSLocations(draft)
    }

    func selectIngestFolder(_ url: URL, in draft: TransferDraft) {
        guard canEditTransferDraft(draft),
              let lease = draft.ingestFolderChoices.first(where: { $0.url.path == url.path }) else { return }
        addIngestFolders([lease], to: draft)
    }

    func setIngestOptions(_ options: IngestOptions, in draft: TransferDraft) {
        draft.ingestOptions = options
        draft.invalidatePlan()
    }

    func restoreIngestDestinations(in draft: TransferDraft) {
        func authorized(_ path: String?) -> FolderLease? {
            guard let path else { return nil }
            if let grant = saved.lastIngestDestinations?.first(where: { $0.path == path })
                ?? saved.defaultIngestDestination.flatMap({ $0.path == path ? $0 : nil }),
               let restored = try? access.restoredPinnedDestination(grant) {
                return restored.lease
            }
            return try? access.restoredDestination(at: path)
        }
        draft.primary = authorized(draft.ingestOptions.primaryPath)
        draft.backup = authorized(draft.ingestOptions.backupPath)
    }

    func loadIngestPreset(_ preset: IngestPreset, in draft: TransferDraft) {
        setIngestOptions(preset.options.forManualIngest, in: draft)
        restoreIngestDestinations(in: draft)
    }

    func removeIngestDestination(backup: Bool, from draft: TransferDraft) {
        guard draft.purpose == .ingest, canEditTransferDraft(draft),
              draft.backup != nil || draft.ingestOptions.backupPath != nil else { return }
        if !backup {
            draft.primary = draft.backup
            draft.ingestOptions.primaryPath = draft.backup?.url.path ?? draft.ingestOptions.backupPath
        }
        draft.backup = nil
        draft.ingestOptions.backupPath = nil
        draft.invalidatePlan()
    }

    func saveIngestPreset(_ name: String, from draft: TransferDraft) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if draft.ingestOptions.metadata == .job, let invalid = draft.ingestOptions.jobTemplate.validationError {
            draft.error = invalid.localizedDescription
            return
        }
        var presets = saved.ingestPresets ?? []
        if let index = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            presets[index].name = name
            let previous = presets[index].options
            presets[index].options = draft.ingestOptions.keepingLegacyTransferSettings(from: previous)
        } else {
            presets.append(IngestPreset(name: name, options: draft.ingestOptions))
        }
        saved.ingestPresets = presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        saveWorkspace()
    }

    @discardableResult
    func startIngest(_ draft: TransferDraft) -> Task<Void, Never>? {
        guard draft.purpose == .ingest, canEditTransferDraft(draft) else { return nil }
        let options = draft.ingestOptions.forManualIngest
        if let feedback = ingestStartFeedback(for: draft, options: options) {
            draft.error = nil
            draft.ingestNotice = nil
            draft.ingestStartFeedback = feedback
            return nil
        }
        guard draft.qualifies else { return nil }
        guard let operations else {
            draft.error = operationsError ?? "The transfer journal is unavailable."
            return nil
        }
        guard metadataPending.isEmpty else {
            draft.error = "Wait for the current metadata saves to finish, then start the transfer."
            return nil
        }
        draft.ingestOptions = options
        return previewIngest(draft, operations: operations, startWhenReady: true)
    }

    private func ingestStartFeedback(for draft: TransferDraft, options: IngestOptions) -> IngestStartFeedback? {
        guard !draft.ingestSources.isEmpty else {
            return .init(field: .sources, message: "Choose an ingest source.")
        }
        if let failed = draft.ingestSources.first(where: { $0.problem != nil }) {
            return .init(field: .source(failed.lease.url.path), message: failed.problem ?? "Read the ingest source again.")
        }
        if let scanning = draft.ingestSources.first(where: { $0.scanning && $0.gpsSample == nil }) {
            return .init(field: .source(scanning.lease.url.path), message: "Wait for the ingest source to finish reading.")
        }
        guard let firstCapture = draft.ingestSources.lazy.compactMap({ $0.captures.first }).first else {
            return .init(field: .sources, message: "Choose an ingest source that contains photos.")
        }
        guard draft.primary != nil else {
            return .init(field: .primaryDestination,
                         message: options.primaryPath == nil ? "Choose the ingest destination." : "Reconnect the ingest destination.")
        }
        if options.backupPath != nil, draft.backup == nil {
            return .init(field: .backupDestination, message: "Reconnect the ingest backup destination.")
        }
        if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}"),
           options.jobName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .init(field: .jobName, message: "Enter a job name.")
        }

        // Check the naming expressions before planning reads capture dates from the source.
        let date = Date.now
        let captureDay = "2000-01-01"
        let folder: [String]
        do { folder = try options.jobFolderComponents(on: date, captureDay: captureDay) }
        catch { return .init(field: .folderName, message: error.localizedDescription) }
        do {
            _ = try options.outputStem(original: firstCapture.storageStem, on: date, offset: 0,
                                       captureDay: captureDay, jobFolder: folder)
        }
        catch { return .init(field: .fileNames, message: error.localizedDescription) }
        if options.metadata == .job, let error = options.jobTemplate.validationError {
            return .init(field: .metadata, message: error.localizedDescription)
        }
        return nil
    }

    func previewIngest(
        _ draft: TransferDraft, operations: FileOperations, startWhenReady: Bool = false
    ) -> Task<Void, Never>? {
        guard let primary = draft.primary, dialog === draft else { return nil }
        let activationRevision = ingestTabActivationRevision
        let backup = draft.backup
        let initialSources = draft.ingestSources
        let options = draft.ingestOptions
        let writePolicy = preferences.metadataWriteMode
        let locationOverrides = draft.ingestLocationOverrides.trimmed
        let mayGeocode = preferences.automaticLocationLookupEnabled && startWhenReady && draft.ingestGPSOverride != false
        let needsGPSReports = mayGeocode || locationOverrides.hasValues
        let pendingScans = needsGPSReports ? initialSources.compactMap { draft.ingestScans[$0.id] } : []
        let pendingLookup = mayGeocode ? draft.ingestGPSLookup : nil
        let metadata: (name: String?, patch: XMPPatch?, geocodesPhotoMechanicLocations: Bool)
        do {
            metadata = try ingestCaptionTemplate(for: options, allowsInactiveSavedTemplate: true,
                                                 allowsInactiveJobTemplate: startWhenReady)
        } catch {
            draft.ingestNotice = nil
            draft.error = error.localizedDescription
            if startWhenReady {
                draft.ingestStartFeedback = .init(field: .metadata, message: error.localizedDescription)
            }
            return nil
        }
        let date = Date()
        if !mayGeocode { draft.cancelIngestGPSLookup() }
        return draft.preparePreview { request in
            defer { withExtendedLifetime([primary, backup].compactMap { $0 } + initialSources.map(\.lease)) {} }
            do {
                for scan in pendingScans {
                    await scan.value
                    try Task.checkCancellation()
                }
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                let sources = pendingScans.isEmpty ? initialSources : draft.ingestSources
                if needsGPSReports, let source = sources.first(where: { $0.scanning || $0.problem != nil }) {
                    throw IngestInputError.changedSource(source.id)
                }
                let locations: IngestPlaceResults?
                if mayGeocode && draft.reverseGeocodesGPS {
                    await pendingLookup?.value
                    try Task.checkCancellation()
                    if let resolved = draft.ingestGPSResult, resolved.isCurrent {
                        locations = resolved
                    } else {
                        locations = await self.resolveIngestLocations(sources)
                        try Task.checkCancellation()
                        draft.ingestGPSResult = locations
                        draft.ingestLocationExamples = locations?.examples(from: sources) ?? IngestLocationExamples()
                    }
                } else {
                    locations = nil
                }
                try Task.checkCancellation()
                let (preview, locationSummary) = try await self.planIngestWithLocations(
                    sources: sources, options: options, patch: metadata.patch, date: date, writePolicy: writePolicy,
                    primary: primary, backup: backup, operations: operations, locations: locations,
                    geocodesPhotoMechanicLocations: metadata.geocodesPhotoMechanicLocations,
                    locationOverrides: locationOverrides
                )
                guard draft.isCurrentPreview(request), self.dialog === draft, draft.ingestOptions == options,
                      draft.ingestLocationOverrides.trimmed == locationOverrides,
                      draft.primary === primary, draft.backup === backup else { return }
                draft.ingestLocationSummary = locationSummary
                if startWhenReady, preview.items.isEmpty {
                    draft.ingestNotice = "All selected captures are already verified at the destination."
                    return
                }
                draft.ingestPreview = preview
                draft.previewCaptionTemplateName = metadata.name
                draft.previewCaptionTemplateHasChanges = metadata.patch != nil
                if startWhenReady {
                    await self.commitTransfer(draft, activatingIngestIfUnchanged: activationRevision)?.value
                    if self.dialog === draft {
                        draft.ingestPreview = nil
                        draft.previewCaptionTemplateName = nil
                        draft.previewCaptionTemplateHasChanges = false
                    }
                }
            } catch IngestInputError.changedSource(let id) {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                self.invalidateChangedIngestSource(id, in: draft)
                if startWhenReady {
                    let field = draft.ingestSources.first(where: { $0.id == id })
                        .map { IngestStartField.source($0.lease.url.path) } ?? .sources
                    draft.ingestStartFeedback = .init(field: field, message: "The source changed. Read it again.")
                }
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
            let path = url.standardizedFileURL.path
            if path == backup?.url.standardizedFileURL.path { return .backupDestination }
            if path == primary.url.standardizedFileURL.path { return .primaryDestination }
            return nil
        }
        switch error {
        case .requiresAPFS(let url), .ingestDestinationWithinSource(let url, _):
            return destinationField(for: url) ?? .primaryDestination
        case .unavailable(let url, _): return destinationField(for: url)
        case .overlappingDestinations: return .backupDestination
        case .invalidRecipe: return .fileNames
        default: return nil
        }
    }

    func ingestCaptionTemplate(
        for options: IngestOptions, allowsInactiveSavedTemplate: Bool = false, allowsInactiveJobTemplate: Bool = false
    ) throws -> (name: String?, patch: XMPPatch?, geocodesPhotoMechanicLocations: Bool) {
        let defaults = saved.defaultIngestMetadata?.xmpPatch ?? XMPPatch()
        let template: CaptionTemplate
        let name: String?
        switch options.metadata {
        case .none:
            return (nil, defaults == XMPPatch() ? nil : defaults, false)
        case .saved:
            if let preset = IngestMetadataPresets.templates.first(where: { $0.id == options.captionTemplateID }) {
                template = preset.template
                name = preset.name
            } else {
                template = try saved.resolveCaptionTemplate(id: options.captionTemplateID)
                name = saved.captionTemplateName(id: options.captionTemplateID)
            }
        case .job:
            template = options.jobTemplate
            name = nil
        }
        if let invalid = template.validationError { throw invalid }
        let patch = template.xmpPatch.addingIngestDefaults(defaults)
        let geocodesPhotoMechanicLocations = template.geocodesPhotoMechanicLocations == true
        if patch == XMPPatch() {
            guard (allowsInactiveSavedTemplate && options.metadata == .saved)
                    || (allowsInactiveJobTemplate && options.metadata == .job) else { throw IngestInputError.emptyTemplate }
            return (name, nil, geocodesPhotoMechanicLocations)
        }
        return (name, patch, geocodesPhotoMechanicLocations)
    }

    func planIngest(
        sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date, writePolicy: MetadataWritePolicy = .default,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations
    ) async throws -> IngestPreview {
        try await planIngestWithLocations(sources: sources, options: options, patch: patch, date: date,
                                          writePolicy: writePolicy, primary: primary, backup: backup,
                                          operations: operations, locations: nil).0
    }

    private func planIngestWithLocations(
        sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date, writePolicy: MetadataWritePolicy,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations, locations: IngestPlaceResults?,
        geocodesPhotoMechanicLocations: Bool = false, locationOverrides: IngestLocationOverrides = .init()
    ) async throws -> (IngestPreview, IngestLocationSummary) {
        let worker = Task.detached(priority: .utility) {
            try Self.checkIngestSources(sources)
            if locations != nil || locationOverrides.hasValues {
                for source in sources {
                    let unambiguous = source.captures.filter { !$0.hasAmbiguousCompanions }
                    if try PhotoLibrary.firstChangedReviewedCapture(unambiguous) != nil {
                        throw IngestInputError.changedSource(source.id)
                    }
                }
            }
            return try Self.makeIngestGroups(sources, options: options, patch: patch, date: date,
                                             writePolicy: writePolicy, locations: locations,
                                             geocodesPhotoMechanicLocations: geocodesPhotoMechanicLocations,
                                             locationOverrides: locationOverrides)
        }
        let (groups, locationSummary) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        let preview = try await operations.previewIngest(
            groups: groups, primary: primary.url, backup: backup?.url, incremental: options.incremental
        )
        try await recheckIngestSources(sources)
        return (preview, locationSummary)
    }

    private func recheckIngestSources(_ sources: [IngestSourceEntry]) async throws {
        try await Task.detached(priority: .utility) { try Self.checkIngestSources(sources) }.value
        try Task.checkCancellation()
    }

    func confirmPreparedIngest(
        _ preview: IngestPreview, sources: [IngestSourceEntry], finish: IngestFinishAction?,
        operations: FileOperations, validate: @MainActor () throws -> Void
    ) async throws -> FileJob {
        try await recheckIngestSources(sources)
        try validate()
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            throw HandoffAdmissionError(reason: block)
        }
        return try await operations.confirmIngest(preview, after: finish)
    }

    nonisolated private static func checkIngestSources(_ sources: [IngestSourceEntry]) throws {
        for source in sources {
            try Task.checkCancellation()
            if let identity = source.identity, IngestSourceIdentity(source.lease.url) != identity {
                throw IngestInputError.changedSource(source.id)
            }
        }
    }

    func commitIngest(_ draft: TransferDraft, operations: FileOperations, activationRevision: UUID) -> Task<Void, Never>? {
        guard dialog === draft, let preview = draft.ingestPreview, !preview.items.isEmpty,
              let primary = draft.primary else { return nil }
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            draft.error = block
            return nil
        }
        let options = draft.ingestOptions
        let sources = draft.ingestSources
        let backup = draft.backup
        let locationSummary = draft.ingestLocationSummary
        draft.committing = true
        draft.error = nil
        let task = Task {
            defer {
                draft.committing = false
                transferCommitTask = nil
            }
            do {
                let job = try await confirmPreparedIngest(preview, sources: sources, finish: options.finishAction,
                                                         operations: operations) {
                    guard self.dialog === draft, draft.ingestPreview != nil else { throw CancellationError() }
                }
                guard job.items.contains(where: { $0.role == .primary }) else {
                    throw FileOperationError.noFiles
                }
                try launchConfirmedIngest(job, sources: sources.map(\.lease), primary: primary, backup: backup,
                                          ejectWhenComplete: options.ejectWhenComplete, activationRevision: activationRevision)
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
                if locationSummary.unresolved > 0 {
                    let count = locationSummary.unresolved
                    let first = job.items.first { $0.role == .primary && $0.source.path == locationSummary.firstUnresolvedPath }
                    recordJobLog(jobID: job.id, workflow: .ingest, severity: .warning, step: "Location needed",
                                 message: "\(count) selected \(count == 1 ? "capture needs" : "captures need") location details entered manually.",
                                 affectedPath: first?.destination.path ?? locationSummary.firstUnresolvedPath)
                }
                var next = options
                next.primaryPath = primary.url.path
                next.backupPath = backup?.url.path
                if next.usesJobSequence, next.jobSequence < Int.max {
                    next.jobSequence += 1
                }
                saved.ingestOptions = next
                saved.lastIngestDestinations = [primary, backup].compactMap { lease in
                    guard let lease, let bookmark = try? lease.bookmarkData() else { return nil }
                    return FolderReference(path: lease.url.path, bookmark: bookmark)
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
        transferCommitTask = task
        return task
    }
}

extension IngestOptions {
    var finishAction: IngestFinishAction? {
        switch (completion, openInBackground) {
        case (.firstVerified, false): .openFirst
        case (.firstVerified, true): .openFirstInBackground
        case (.finished, false): .openAtCompletion
        case (.finished, true): .openAtCompletionInBackground
        case (.closed, _): nil
        }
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

    func activateFirstIngestFolder(_ folder: URL, ifUnchanged revision: UUID) {
        guard ingestTabActivationRevision == revision,
              let tab = tabs.first(where: { $0.lease.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path })
        else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in
            self?.activateFirstIngestFolder(folder, ifUnchanged: revision)
        }) { return }
        activate(tab)
        if activeID == tab.id { showGrid() }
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

    private func ingestSourceOverlaps(_ lease: FolderLease, in draft: TransferDraft) -> Bool {
        let path = lease.url.resolvingSymlinksInPath().pathComponents
        return draft.ingestSources.contains {
            let existing = $0.lease.url.resolvingSymlinksInPath().pathComponents
            return path.starts(with: existing) || existing.starts(with: path)
        }
    }

    nonisolated private static func makeIngestGroups(
        _ sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date,
        writePolicy: MetadataWritePolicy, locations: IngestPlaceResults?, geocodesPhotoMechanicLocations: Bool,
        locationOverrides: IngestLocationOverrides
    ) throws -> ([IngestGroup], IngestLocationSummary) {
        let timeZone = TimeZone.current
        let needsCaptureDate = options.usesCaptureDate
        let jobDirectory = options.jobFolderUsesCaptureDate ? nil : try options.jobFolderComponents(on: date, timeZone: timeZone)
        var sourceNames = Set<String>()
        var groups: [IngestGroup] = []
        var locationSummary = IngestLocationSummary(lookupError: locations?.error,
                                                    onlineLookupError: locations?.onlineLookupError)
        for source in sources {
            let root = source.lease.url.resolvingSymlinksInPath()
            var sourceFolder: String?
            if options.separateSources || options.layout == .sourceFolder {
                let name = root.lastPathComponent.isEmpty || root.lastPathComponent == "/" ? "Source" : root.lastPathComponent
                var candidate = name
                var suffix = 2
                while !sourceNames.insert(candidate.lowercased().precomposedStringWithCanonicalMapping).inserted {
                    candidate = "\(name)_\(suffix)"
                    suffix += 1
                }
                sourceFolder = candidate
            }
            for capture in source.captures {
                try Task.checkCancellation()
                let selected = options.fileFilter.files(in: capture)
                let images = selected.filter { $0.kind.isImage }
                guard !images.isEmpty else { continue }
                if options.lockFilter != .all {
                    let locked = try images.contains { try ingestImageIsLocked($0.url) }
                    guard options.lockFilter.includes(locked) else { continue }
                }
                guard !capture.hasAmbiguousCompanions else { throw IngestInputError.ambiguous(capture.filename) }
                let captureDay = needsCaptureDate ? ingestCaptureDay(capture, ingestDate: date, timeZone: timeZone) : nil
                let jobFolder = try jobDirectory ?? options.jobFolderComponents(on: date, timeZone: timeZone, captureDay: captureDay)
                var destination = jobFolder
                if let sourceFolder { destination.append(sourceFolder) }
                if options.layout == .preserveHierarchy {
                    let capturePath = capture.directory.resolvingSymlinksInPath().pathComponents
                    guard capturePath.starts(with: root.pathComponents) else { throw IngestInputError.outsideSource(capture.filename) }
                    destination += capturePath.dropFirst(root.pathComponents.count)
                }
                let report = source.gpsReports[capture.id]
                let basePatch: XMPPatch?
                if let locations {
                    let resolution = locations.resolution(for: report)
                    if geocodesPhotoMechanicLocations {
                        basePatch = IngestLocationMetadata.photoMechanicPatch(
                            patch, report: report, place: resolution.place, onlineAttribution: resolution.attribution,
                            capture: capture.primary.url, summary: &locationSummary
                        )
                    } else {
                        basePatch = IngestLocationMetadata.patch(
                            patch, report: report, place: resolution.place, onlineAttribution: resolution.attribution,
                            capture: capture.primary.url, summary: &locationSummary
                        )
                    }
                } else {
                    basePatch = patch
                }
                let capturePatch = IngestLocationMetadata.applying(locationOverrides, to: basePatch, report: report)
                var files = selected.filter { capturePatch == nil || $0.kind != .xmp }.map(\.url)
                if capturePatch == nil, !files.contains(capture.sidecar), FileManager.default.fileExists(atPath: capture.sidecar.path) {
                    files.append(capture.sidecar)
                }
                groups.append(IngestGroup(
                    files: files, relativeDirectory: destination,
                    outputStem: try options.outputStem(original: capture.storageStem, on: date, offset: groups.count,
                                                       timeZone: timeZone, captureDay: captureDay, jobFolder: jobFolder),
                    metadata: capturePatch.map {
                        PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: $0, writePolicy: writePolicy)
                    },
                    expectedNoSidecar: capturePatch == nil && !files.contains(capture.sidecar) ? capture.sidecar : nil,
                    sourceRoot: root, reviewedCapture: capturePatch == nil && locations == nil ? nil : capture
                ))
            }
        }
        guard !groups.isEmpty else { throw IngestInputError.noMatchingFiles }
        if !locationOverrides.city.isEmpty {
            locationSummary.unresolved = 0
            locationSummary.firstUnresolvedPath = nil
        }
        return (groups, locationSummary)
    }

    nonisolated private static func ingestCaptureDay(_ capture: PhotoCapture, ingestDate: Date, timeZone: TimeZone) -> String {
        let primary = capture.primary
        if let clock = PhotoLibrary.originalCaptureText(for: primary.url) { return String(clock.prefix(10)) }
        if let paired = capture.raster, paired.url != primary.url,
           let clock = PhotoLibrary.originalCaptureText(for: paired.url) { return String(clock.prefix(10)) }
        let created = try? primary.url.resourceValues(forKeys: [.creationDateKey]).creationDate
        return IngestOptions.day(created ?? primary.modified ?? ingestDate, in: timeZone)
    }

    nonisolated private static func ingestImageIsLocked(_ url: URL) throws -> Bool {
        var state = stat()
        guard lstat(url.path, &state) == 0 else { throw FileOperationError.changed(url) }
        return state.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 || state.st_mode & mode_t(S_IWUSR) == 0
    }
}

private enum IngestInputError: LocalizedError {
    case ambiguous(String)
    case outsideSource(String)
    case unavailableSource
    case changedSource(UUID)
    case emptyTemplate
    case noMatchingFiles

    var errorDescription: String? {
        switch self {
        case .ambiguous(let filename): "\(filename) has overlapping companion names. Resolve them before ingesting."
        case .outsideSource(let filename): "\(filename) is outside its reviewed source."
        case .unavailableSource: "Source unavailable. Read it again."
        case .changedSource: "Source changed. Read it again."
        case .emptyTemplate: "Enter metadata or choose Defaults Only."
        case .noMatchingFiles: "No photos are available to ingest."
        }
    }
}
