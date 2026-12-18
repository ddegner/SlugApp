import Foundation
import FrameReviewCore
import Observation

struct RenameTemplate: Codable, Equatable {
    var pattern: String
    var number: String

    init(pattern: String, number: String) {
        self.pattern = pattern
        self.number = number
    }

    init(prefix: String, number: String) {
        self.init(pattern: prefix + "{sequence}", number: number)
    }

    private enum LegacyKeys: CodingKey { case prefix }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let pattern = try values.decodeIfPresent(String.self, forKey: .pattern) {
            self.pattern = pattern
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            pattern = try legacy.decode(String.self, forKey: .prefix) + "{sequence}"
        }
        number = try values.decode(String.self, forKey: .number)
    }

    // Compile once per operation. Values inserted by the user are never parsed as variables.
    func recipe(on date: Date, in timeZone: TimeZone, slug: String) throws -> RenameRecipe {
        let naming = TransferNaming(slug: slug)
        var parts: [RenameRecipe.Part] = []
        var literal = ""
        func flush() {
            if !literal.isEmpty { parts.append(.literal(literal)) }
            literal = ""
        }
        try TransferNaming.parse(pattern, literal: { literal += $0 }) { variable in
            switch variable {
            case "sequence": flush(); parts.append(.sequence)
            case "original": flush(); parts.append(.original)
            default:
                guard let value = try naming.namingValue(variable, on: date, target: .folderOrPrefix, timeZone: timeZone)
                else { throw TransferNamingError.unknownVariable(variable) }
                literal += value
            }
        }
        flush()
        guard let sequence = FilenameSequence(parts.contains(.sequence) ? number : "1") else {
            throw TransferNamingError.invalidSequence
        }
        let recipe = RenameRecipe(parts: parts, sequence: sequence)
        _ = try recipe.filename(groupOffset: 0, extension: "", original: "x")
        return recipe
    }
}

/// Coordinates presentation and cancellable planning. Each workflow owns its
/// editable inputs and the only kind of review it can commit.
@MainActor @Observable
class TransferDraft: Identifiable {
    let id = UUID()
    let purpose: TransferPurpose
    var windowPresentationID: UUID? = UUID()
    var isStartingIngest: Bool { purpose == .ingest && windowPresentationID == nil }
    var source: FolderLease?
    var primary: FolderLease?
    var backup: FolderLease?
    // Keep every file on the same date even when a job crosses midnight.
    let namingDate = Date()
    let namingTimeZone = TimeZone.current
    var error: String?
    var committing = false
    private var previewRequest: UUID?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    var preparing: Bool { previewRequest != nil }
    var rename: Bool { purpose == .rename }
    var hasReview: Bool { false }
    var setupIssue: String? { nil }
    var qualifies: Bool { !preparing && !committing }

    fileprivate init(purpose: TransferPurpose) { self.purpose = purpose }

    func preparePreview(
        onFinish: @escaping @MainActor () -> Void = {},
        _ operation: @escaping @MainActor (UUID) async throws -> Void
    ) -> Task<Void, Never> {
        invalidatePlan()
        let request = UUID()
        previewRequest = request
        let task = Task {
            defer {
                if previewRequest == request {
                    previewTask = nil
                    previewRequest = nil
                    previewDidFinish()
                }
                onFinish()
            }
            do {
                try Task.checkCancellation()
                try await operation(request)
            } catch {
                if isCurrentPreview(request) { self.error = error.localizedDescription }
            }
        }
        previewTask = task
        return task
    }

    func isCurrentPreview(_ request: UUID) -> Bool {
        previewRequest == request && !Task.isCancelled
    }

    func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewRequest = nil
        previewDidFinish()
    }

    fileprivate func previewDidFinish() {}

    func invalidatePlan() {
        cancelPreview()
        error = nil
    }

    func cancelPendingWork() { cancelPreview() }
}

@Observable final class RenameDraft: TransferDraft {
    let renameCaptures: [PhotoCapture]
    var inlineRenameStem: String?
    var renameWindow = ReviewWindow.contactSheet
    var renamePattern: String
    var prefix: String {
        get { renamePattern.hasSuffix("{sequence}") ? String(renamePattern.dropLast("{sequence}".count)) : "" }
        set { renamePattern = newValue + "{sequence}" }
    }
    var renameNumber = "0001"
    var renameSlug = ""
    var review: ReviewedRename?
    var plan: FileJob? { review?.job }
    override var hasReview: Bool { review != nil }
    override var setupIssue: String? { renameIssue }
    override var qualifies: Bool { super.qualifies && !renameCaptures.isEmpty }

    init(prefix: String = "", renameCaptures: [PhotoCapture] = []) {
        self.renamePattern = prefix + "{sequence}"
        self.renameCaptures = renameCaptures
        super.init(purpose: .rename)
    }

    override func invalidatePlan() {
        super.invalidatePlan()
        review = nil
    }

    var renameTemplate: RenameTemplate {
        get { RenameTemplate(pattern: renamePattern, number: renameNumber) }
        set {
            renamePattern = newValue.pattern
            renameNumber = newValue.number
            invalidatePlan()
        }
    }

    func renameRecipe() throws -> RenameRecipe {
        if let inlineRenameStem { return RenameRecipe(prefix: "", exactStem: inlineRenameStem) }
        return try renameTemplate.recipe(on: namingDate, in: namingTimeZone, slug: renameSlug)
    }

    var renameIssue: String? {
        do {
            let recipe = try renameRecipe()
            if let first = renameCaptures.first {
                _ = try recipe.filename(groupOffset: 0, extension: first.primary.url.pathExtension, original: first.storageStem)
            }
            return nil
        } catch { return error.localizedDescription }
    }

}

@Observable final class CopyDraft: TransferDraft {
    var copyOptions = CopyPhotoOptions()
    var enteredCopyPath: String?
    let canCopyToSource: Bool
    private(set) var copyCaptures: [PhotoCapture]
    private let copyCapturePositions: [String: Int]
    var waitingForCopyMetadata = false
    @ObservationIgnored var copyMetadataWait: Task<Void, Never>?
    var review: ReviewedCopy?
    var copyPreview: PhotoCopyPreview? { review?.preview }
    override var hasReview: Bool { review != nil }
    override var setupIssue: String? { copyIssue }
    override var qualifies: Bool {
        super.qualifies && !copyCaptures.isEmpty && copyDestinationRoot != nil && enteredCopyPath == nil
    }

    init(copyCaptures: [PhotoCapture] = [], canCopyToSource: Bool = false) {
        self.copyCaptures = copyCaptures
        self.canCopyToSource = canCopyToSource
        copyCapturePositions = Dictionary(copyCaptures.enumerated().map { ($0.element.id, $0.offset) },
                                          uniquingKeysWith: { first, _ in first })
        super.init(purpose: .copyPhotos)
    }

    var copyDestinationRoot: FolderLease? {
        copyOptions.destination.usesFolderPicker ? primary : source
    }

    var copyParentPath: String {
        get { enteredCopyPath ?? copyDestinationRoot?.url.path ?? copyOptions.chosenFolderPath ?? "" }
        set {
            // TextField can send its final value again on blur after Return resolved the folder.
            guard newValue != copyParentPath else { return }
            enteredCopyPath = newValue
            invalidatePlan()
        }
    }

    var copyNeedsDestinationReconnect: Bool {
        copyOptions.destination == .chosenFolder && copyOptions.chosenFolderPath != nil && primary == nil
    }

    func advanceCopyMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = copyCapturePositions[id] else { return }
        let capture = copyCaptures[index]
        let updated = update(capture)
        if updated != capture { copyCaptures[index] = updated }
    }

    override func cancelPreview() {
        super.cancelPreview()
        if !committing { waitingForCopyMetadata = false }
    }

    override func invalidatePlan() {
        super.invalidatePlan()
        review = nil
    }
}

@Observable final class IngestDraft: TransferDraft {
    var ingestOptions = IngestOptions()
    var ingestSources: [IngestSourceEntry] = [] {
        didSet { cachedIncoming = nil }
    }
    @ObservationIgnored private var cachedIncoming: (route: IngestHistoryRoute?, sources: [IngestSourceEntry], gps: IngestGPSAvailability)?

    /// Reuse the filtered inventory and GPS status across keystrokes. Scans, history,
    /// and metadata reads all publish through ingestSources and invalidate this together.
    private var incoming: (route: IngestHistoryRoute?, sources: [IngestSourceEntry], gps: IngestGPSAvailability) {
        let inventory = ingestSources
        let route = ingestHistoryRoute
        if let cachedIncoming, cachedIncoming.route == route { return cachedIncoming }
        let sources = route == nil ? inventory : inventory.compactMap { $0.incoming(for: route) }
        let gps: IngestGPSAvailability
        if inventory.isEmpty { gps = .noSources }
        else if sources.contains(where: { $0.gpsReports.values.contains { $0.coordinate != nil } }) { gps = .available }
        else if checkingIngestHistory || sources.contains(where: { $0.scanning || $0.readingLocation }) { gps = .checking }
        else if sources.contains(where: { $0.gpsReports.count < $0.captures.count }) { gps = .unchecked }
        else { gps = .unavailable }
        cachedIncoming = (route, sources, gps)
        return (route, sources, gps)
    }

    var incomingIngestSources: [IngestSourceEntry] { incoming.sources }
    var ingestGPSAvailability: IngestGPSAvailability { incoming.gps }
    var ingestFolderChoices: [FolderLease] = []
    var ingestMountedVolumes: [IngestMountedVolume] = []
    /// A listed card the app can't read yet. One grant of /Volumes covers every card.
    var ingestCardsNeedAccess = false
    var ingestSample: IngestSample?
    var ingestPreparationProgress: JobStatus.Count?
    var ingestNotice: String?
    var ingestStartFeedback: IngestStartFeedback?
    var ingestDestinationWarning: IngestStartFeedback?
    @ObservationIgnored var ingestDestinationCheck: Task<Void, Never>?
    var ingestLocationOverrides = TemplateLocations()
    // This belongs to one job. IngestOptions is remembered for the next job.
    var creatorDetails: CaptionTemplate?
    @ObservationIgnored private var cachedRules: (assignment: CaptionTemplate, defaults: CaptionTemplate,
        details: CaptionTemplate?, creatorFields: [MetadataTemplateField], layout: MetadataTemplateLayout,
        locations: TemplateLocations, rules: IngestMetadataRules)?

    /// Form, preview, save and transfer use the same checked fields.
    func metadataRules(defaults: CaptionTemplate, creatorFields: [MetadataTemplateField] = []) -> IngestMetadataRules {
        let assignment = ingestOptions.metadata
        let layout = ingestOptions.metadataLayout
        let locations = ingestLocationOverrides
        if let cachedRules, cachedRules.assignment == assignment, cachedRules.defaults == defaults,
           cachedRules.details == creatorDetails, cachedRules.creatorFields == creatorFields,
           cachedRules.layout == layout, cachedRules.locations == locations { return cachedRules.rules }
        let rules = IngestMetadataRules(assignment: assignment, defaults: defaults, locations: locations,
                                        details: creatorDetails, creatorFields: creatorFields, layout: layout)
        cachedRules = (assignment, defaults, creatorDetails, creatorFields, layout, locations, rules)
        return rules
    }

    var ingestLocationExamples = IngestLocationExamples()
    /// A path is only valid until unmount. Never transfer a suggestion or a pending choice to its replacement.
    enum CardSelection: Equatable {
        case soleCard, trigger(URL), pendingAccess(URL), manual
    }

    var cardSelection: CardSelection = .soleCard
    /// Changes when a template load or undo replaces the metadata fields, so they redraw.
    var ingestTemplateRevision = 0
    var reverseGeocodesGPS: Bool {
        ingestGPSAvailability == .available || !ingestLocationOverrides.requestedGPS.isEmpty
    }
    var ingestGPSResult: IngestPlaceResults?
    @ObservationIgnored var ingestGPSLookup: Task<Void, Never>?
    @ObservationIgnored var ingestScans: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var ingestHistoryWork: [UUID: (route: IngestHistoryRoute, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var ingestSourceWork: [UUID: (reads: IngestSourceReads, candidates: Set<String>, task: Task<Void, Never>)] = [:]
    var review: ReviewedIngest?
    var ingestPreview: IngestPreview? { review?.preview }
    override var hasReview: Bool { review != nil }

    init() { super.init(purpose: .ingest) }

    override var qualifies: Bool {
        guard super.qualifies, !ingestSources.isEmpty else { return false }
        let needsNewMetadata = !ingestOptions.incremental || (!checkingIngestHistory
            && incomingIngestSources.contains { !$0.captures.isEmpty }
            && !ingestSources.contains { $0.history?.problem != nil })
        return primary != nil
            && (ingestOptions.backupPath == nil || backup != nil)
            && (!needsNewMetadata || (ingestOptions.metadata.validationError == nil && creatorDetails?.validationError == nil))
            && ingestSources.allSatisfy { !$0.scanning && $0.problem == nil }
            && ingestSources.contains { !$0.captures.isEmpty }
    }

    fileprivate override func previewDidFinish() {
        ingestPreparationProgress = nil
    }

    override func invalidatePlan() {
        cancelIngestDestinationCheck()
        invalidateMetadataPlan()
    }

    func invalidateMetadataPlan() {
        super.invalidatePlan()
        review = nil
        ingestSample = nil
        ingestNotice = nil
        ingestStartFeedback = nil
    }

    override func cancelPendingWork() {
        super.cancelPendingWork()
        for task in ingestScans.values { task.cancel() }
        ingestScans.removeAll()
        for work in ingestHistoryWork.values { work.task.cancel() }
        ingestHistoryWork.removeAll()
        for work in ingestSourceWork.values { work.task.cancel() }
        ingestSourceWork.removeAll()
        cancelIngestDestinationCheck()
        cancelIngestGPSLookup()
    }

    func cancelIngestDestinationCheck() {
        ingestDestinationCheck?.cancel()
        ingestDestinationCheck = nil
        ingestDestinationWarning = nil
    }

    func cancelIngestSourceWork(_ id: UUID) {
        ingestScans.removeValue(forKey: id)?.cancel()
        ingestHistoryWork.removeValue(forKey: id)?.task.cancel()
        ingestSourceWork.removeValue(forKey: id)?.task.cancel()
    }

    func cancelIngestGPSLookup() {
        ingestGPSLookup?.cancel()
        ingestGPSLookup = nil
    }
}
