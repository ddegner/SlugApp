import AppKit
import FrameReviewCore
import Observation

@MainActor
struct PrintSelection {
    let id = UUID()
    let inputs: PhotoFileSelection
    let prefersPairedJPEG: Bool
    let remote: ServerImageRequest?
    var isRemote: Bool { remote != nil }
    private let filenames: [String]
    var lease: FolderLease { inputs.lease }

    init(lease: FolderLease, captures: [PhotoCapture], prefersPairedJPEG: Bool) {
        inputs = PhotoFileSelection(captures, lease: lease)
        self.prefersPairedJPEG = prefersPairedJPEG
        remote = lease.url.scheme == "slug" ? ServerImageRequest(inputs, prefersPairedJPEG: prefersPairedJPEG) : nil
        filenames = captures.map(\.filename)
    }

    // Keep the approved order and printed labels through verified edits and renames.
    func photo(at index: Int) -> PrintPhoto {
        PrintPhoto(file: reviewSource(inputs.captures[index], pairedJPEG: prefersPairedJPEG), filename: filenames[index])
    }

    var photos: [PrintPhoto] { filenames.indices.map { photo(at: $0) } }
}

@MainActor @Observable
final class PrintLayoutModel {
    static let windowID = "photo-print-layout"
    typealias PageType = PhotoPrintLayout.PageType

    enum Activity {
        case panel, rendering, sending

        var message: String {
            switch self {
            case .panel: "Print settings"
            case .rendering: "Preparing photos…"
            case .sending: "Sending to macOS…"
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let media: MediaPipeline
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var cropAnchors: [PageType: [Int: CGPoint]] = [:]
    @ObservationIgnored private var retryPrintInfo: NSPrintInfo?
    private(set) var preferences: PrintLayoutPreferences
    private(set) var selection: PrintSelection?
    private(set) var sources: [PhotoPrintLayout.Source] = []
    private(set) var serverPreviews: ServerPrintPreviews?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    private(set) var printers: [PrintPrinter] = []
    private(set) var plan = PhotoPrintLayout.Plan()
    private(set) var estimates: [PhotoPrintLayout.Orientation: CGFloat] = [:]
    private(set) var activity: Activity?
    fileprivate(set) var errorMessage: String?
    var page = 0

    init(defaults: UserDefaults, media: MediaPipeline) {
        self.defaults = defaults
        self.media = media
        preferences = .load(from: defaults)
    }

    var type: PageType { preferences.lastPageType }
    var settings: PrintPageSettings { preferences.pages[type] ?? PrintPageSettings(type: type) }
    var printer: PrintPrinter? { printers.first { $0.id == settings.printer?.id } }
    var printerMissing: Bool { settings.printer != nil && printer == nil }
    var rolls: [PrintRoll] {
        guard type == .strip else { return [] }
        if let roll = printer?.roll { return [roll] }
        if settings.printer == nil { return PrintRoll.widths.map { PrintRoll(widthMM: $0) } }
        return []
    }
    var roll: PrintRoll? {
        if type == .strip, let roll = printer?.roll { return roll }
        return rolls.first { $0.id == settings.paperID }
    }
    var papers: [PrintPaper] {
        var papers = printer?.papers ?? PrintPaper.standardSheets
        if let paper = printer?.defaultPaper, !papers.contains(where: { $0.id == paper.id }) { papers.insert(paper, at: 0) }
        if let paper = settings.customPaper, !papers.contains(where: { $0.id == paper.id }) { papers.append(paper) }
        return papers.isEmpty ? PrintPaper.standardSheets : papers
    }
    var paper: PrintPaper {
        papers.first { $0.id == settings.paperID } ?? printer?.defaultPaper ?? PrintPaper.localDefault
    }
    var isReading: Bool { selection != nil && sources.isEmpty && errorMessage == nil }
    var canPrint: Bool { activity == nil && !printerMissing && plan.canPrint }

    func begin(_ selection: PrintSelection) {
        guard activity == nil else { return }
        preparing?.cancel()
        serverPreviews = nil
        self.selection = selection
        errorMessage = nil
        cropAnchors.removeAll()
        retryPrintInfo = nil
        sources = []
        page = 0
        refreshPrinters()
        initialize(type)
        resolve()
    }

    func close() {
        guard activity == nil else { return }
        preparing?.cancel()
        serverPreviews = nil
        selection = nil
        sources = []
        cropAnchors.removeAll()
        retryPrintInfo = nil
        resolve()
    }

    func finishForQuit() async {
        let work = preparing
        close()
        await work?.value
    }

    func prepare(_ selection: PrintSelection, in workspace: Workspace) async {
        guard self.selection?.id == selection.id else { return }
        preparing?.cancel()
        let work = Task { await read(selection, in: workspace) }
        preparing = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if preparing == work { preparing = nil }
    }

    private func read(_ selection: PrintSelection, in workspace: Workspace) async {
        errorMessage = nil
        do {
            let previews = selection.isRemote ? ServerPrintPreviews() : nil
            let prepared = try await workspace.withPrintSources(selection, preparing: true) { photos in
                if let previews, let server = workspace.serverReview {
                    return try await previews.inspect(photos, on: server, selection: selection, media: media)
                }
                return await inspect(photos)
            }
            guard !Task.isCancelled, self.selection?.id == selection.id else { return }
            serverPreviews = previews
            sources = prepared
            resolve()
        } catch {
            guard !Task.isCancelled, self.selection?.id == selection.id else { return }
            errorMessage = selection.isRemote && error is CancellationError
                ? "Reopen Print Layout from the connected server folder."
                : error.localizedDescription
        }
    }

    private func inspect(_ photos: [PrintPhoto]) async -> [PhotoPrintLayout.Source] {
        let media = self.media
        return await withTaskGroup(of: (Int, PhotoPrintLayout.Source).self) { group in
            var sources = photos.map { PhotoPrintLayout.Source(pixels: nil, filename: $0.filename) }
            var next = 0
            while next < min(4, photos.count) {
                let i = next
                group.addTask { (i, await photos[i].inspect(using: media)) }
                next += 1
            }
            for await (i, source) in group {
                if Task.isCancelled { group.cancelAll(); break }
                sources[i] = source
                if next < photos.count {
                    let i = next
                    group.addTask { (i, await photos[i].inspect(using: media)) }
                    next += 1
                }
            }
            return sources
        }
    }

    private func refreshPrinters() {
        printers = PrintPrinter.installed()
    }

    func selectType(_ type: PageType) {
        guard self.type != type else { return }
        preferences.lastPageType = type
        initialize(type)
        preferences.save(in: defaults)
        resetPaperPreview()
    }

    private func initialize(_ type: PageType) {
        guard preferences.pages[type] == nil else { return }
        var settings = PrintPageSettings(type: type)
        if type == .strip, let firstRoll = printers.first(where: { $0.roll != nil }) {
            settings.printer = firstRoll.reference
        }
        preferences.pages[type] = settings
        preferences.save(in: defaults)
    }

    func choosePrinter(_ id: String?) {
        let previousPaper = paper
        let newPrinter = printers.first { $0.id == id }
        change {
            $0.printer = newPrinter?.reference
            $0.customPaper = nil
            let matching = (newPrinter?.papers ?? PrintPaper.standardSheets).first { $0.id == previousPaper.id }
            $0.paperID = matching?.id
        }
        resetPaperPreview()
    }

    func choosePaper(_ id: String) {
        change { $0.paperID = id }
        resetPaperPreview()
    }

    func change(_ update: (inout PrintPageSettings) -> Void) {
        var updated = settings
        update(&updated)
        guard updated != settings else { return }
        preferences.pages[type] = updated
        preferences.save(in: defaults)
        resolve()
    }

    private func resetPaperPreview() {
        retryPrintInfo = nil
        page = 0
        resolve()
    }

    func crop(_ index: Int, anchor: CGPoint) {
        cropAnchors[type, default: [:]][index] = anchor
        resolve()
    }

    private var geometry: PhotoPrintLayout.Paper {
        if let roll { return roll.geometry }
        return paper.geometry(landscape: settings.landscape)
    }

    private func makePlan(_ geometry: PhotoPrintLayout.Paper, orientation: PhotoPrintLayout.Orientation? = nil) -> PhotoPrintLayout.Plan {
        var options = settings.layout
        if let orientation { options.orientation = orientation }
        return PhotoPrintLayout.resolve(.init(type: type, paper: geometry, options: options,
                                              sources: sources, cropAnchors: cropAnchors[type] ?? [:]))
    }

    private func resolve() {
        plan = makePlan(geometry)
        page = min(page, max(0, plan.pages.count - 1))
        if roll != nil {
            estimates = Dictionary(uniqueKeysWithValues: PhotoPrintLayout.Orientation.allCases.compactMap { orientation in
                let candidate = orientation == settings.layout.orientation ? plan : makePlan(geometry, orientation: orientation)
                guard let length = candidate.rollLength else { return nil }
                return (orientation, length)
            })
        } else {
            estimates = [:]
        }
    }

    struct PrintRequest {
        let window: NSWindow
        let selection: PrintSelection
        let plan: PhotoPrintLayout.Plan
        let sources: [PhotoPrintLayout.Source]
        let info: NSPrintInfo
        let isRoll: Bool
    }

    func beginPrinting() -> PrintRequest? {
        guard canPrint, let selection, let window, let first = plan.pages.first else { return nil }
        let printRoll = roll
        let info = retryPrintInfo ?? NSPrintInfo(dictionary: [:])
        retryPrintInfo = nil
        if let name = printer?.name, let native = NSPrinter(name: name) { info.printer = native }
        if let printRoll {
            info.setRollPaper(size: first.size, roll: printRoll)
        } else {
            if let nativeName = paper.nativeName { info.paperName = NSPrinter.PaperName(rawValue: nativeName) }
            info.orientation = settings.landscape ? .landscape : .portrait
            if !PrintNative.sizesMatch(info.paperSize, first.size) { info.paperSize = first.size }
        }
        PrintNative.configure(info, pageCount: plan.pages.count)
        errorMessage = nil
        activity = .panel
        return PrintRequest(window: window, selection: selection, plan: plan, sources: sources, info: info, isRoll: printRoll != nil)
    }

    func printPhotos(
        _ request: PrintRequest, in workspace: Workspace,
        chooseSettings: @MainActor (NSPrintInfo, NSWindow, Bool) async -> Bool = PrintNative.chooseSettings,
        progress: (_ count: Int, _ total: Int, _ pdf: URL?) -> Void
    ) async throws {
        defer { activity = nil }
        let approved = request.plan
        let info = request.info
        let selection = request.selection
        defer { withExtendedLifetime(selection.lease) {} }
        guard !Task.isCancelled, await chooseSettings(info, request.window, request.isRoll) else {
            throw CancellationError()
        }
        try validateAcceptedSettings(info, approved: approved)
        let deliveryRoll = roll
        let artwork = selection.isRemote ? PrintNative.requestedArtwork(approved, info: info) : approved

        activity = .rendering
        progress(0, 0, nil)
        do {
            let url = try await workspace.withPrintSources(selection, artwork: artwork) { photos in
                try await PrintPhotoPDF.render(plan: artwork, photos: photos, sources: request.sources, media: media)
            }
            defer { try? FileManager.default.removeItem(at: url) }
            activity = .sending
            try await PrintNative.deliver(url, plan: artwork, info: info, roll: deliveryRoll, window: request.window, accepted: progress)
        } catch let failure as PrintPhotoFailure {
            if case .unavailable(let index, _) = failure, sources.indices.contains(index) {
                sources[index] = .init(pixels: nil, filename: sources[index].filename)
                resolve()
                if let affected = plan.pages.firstIndex(where: { $0.placements.contains(where: { $0.sourceIndex == index }) }) {
                    page = affected
                }
            }
            throw failure
        }
    }

    private func validateAcceptedSettings(
        _ info: NSPrintInfo, approved: PhotoPrintLayout.Plan
    ) throws {
        // The PDF destination writes the approved artwork directly, including mixed page lengths.
        if info.jobDisposition == .save,
           info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL != nil { return }
        let across = info.dictionary()[NSPrintInfo.AttributeKey.pagesAcross] as? Int ?? 1
        let down = info.dictionary()[NSPrintInfo.AttributeKey.pagesDown] as? Int ?? 1
        guard abs(info.scalingFactor - 1) < 0.0001, across == 1, down == 1 else {
            retryPrintInfo = info
            throw HandoffAdmissionError(reason: "Use 100% scale and one page per sheet in the macOS Print panel to keep these dimensions.")
        }
        let saving = info.jobDisposition == .save || info.jobDisposition == .preview
        refreshPrinters()
        let destination = printers.first { $0.id == info.queueID }
        if !saving && destination == nil {
            throw HandoffAdmissionError(reason: "Choose an installed printer in the macOS Print panel.")
        }
        if saving, let first = approved.pages.first, PrintNative.sizesMatch(info.paperSize, first.size) { return }

        guard let selectedPaper = PrintPaper.read(from: info) else {
            throw HandoffAdmissionError(reason: "The selected printer didn’t provide a usable paper size.")
        }
        let landscape = info.orientation == .landscape
        let candidates = destination?.papers ?? PrintPaper.standardSheets
        let equivalent = candidates.first {
            $0.nativeName == selectedPaper.nativeName && PrintNative.sizesMatch($0.size, selectedPaper.size)
                && PrintNative.rectsMatch($0.imageable, selectedPaper.imageable)
        }
        let nativeRoll = type == .strip && !saving ? destination?.roll : nil
        let actual = nativeRoll?.geometry ?? selectedPaper.geometry(landscape: landscape)
        let updated = makePlan(actual)
        let matches = PrintNative.matches(approved, updated)
        if !saving || !matches {
            change {
                if !saving { $0.printer = destination?.reference }
                $0.paperID = nativeRoll?.id ?? equivalent?.id ?? selectedPaper.id
                $0.customPaper = nativeRoll == nil && equivalent == nil ? selectedPaper : nil
                $0.landscape = nativeRoll == nil && landscape
            }
        }
        guard matches else {
            retryPrintInfo = info
            throw HandoffAdmissionError(reason: "Paper or printer settings changed. Review the updated layout, then choose Print again.")
        }
        if nativeRoll != nil, let first = approved.pages.first, let issue = PrintNative.rollPageIssue(first, info: info) {
            throw HandoffAdmissionError(reason: issue)
        }
    }
}

extension Workspace {
    func printPhotosAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard !isQuitting, printLayout.activity == nil, let presentPrintLayout else { return .unavailable }
        if printLayout.selection != nil { return .init(isEnabled: true, perform: presentPrintLayout) }
        guard let tab = activeTab else { return .unavailable }
        let lease = tab.lease
        let photos: [PhotoCapture]
        if let server = serverReview {
            photos = fileTargets(in: mode)
            if let problem = server.imageReadProblem(for: photos) {
                return .init(isEnabled: false, reason: problem) {}
            }
        } else {
            guard let selected = deliverySelection(in: mode) else { return .unavailable }
            photos = selected
        }
        let prefersJPEG = preferences.preferPairedJPEG
        return .init(isEnabled: true) {
            guard !self.isQuitting else { return }
            if self.printLayout.selection != nil { presentPrintLayout(); return }
            if tab.isRemote {
                guard let server = self.serverReview, server.tab === tab,
                      server.imageReadProblem(for: photos) == nil,
                      photos.allSatisfy({ tab.byID[$0.id] == $0 }) else {
                    self.notice = "The server photos changed. Check the selection and try Print again."
                    return
                }
            }
            self.printLayout.begin(PrintSelection(lease: lease, captures: photos, prefersPairedJPEG: prefersJPEG))
            presentPrintLayout()
        }
    }

    /// The approved layout fixes the image choice and printed filename.
    /// Release the originals as soon as the PDF has its own copy.
    func withPrintSources<Result>(
        _ selection: PrintSelection, preparing: Bool = false, artwork: PhotoPrintLayout.Plan? = nil,
        render: @MainActor ([PrintPhoto]) async throws -> Result
    ) async throws -> Result {
        if let request = selection.remote {
            guard let server = serverReview, server.tab.lease === selection.lease else {
                throw RemoteError("Reopen Print Layout from the connected server folder.")
            }
            let read = server.reserveRead(request)
            defer { server.finishRead(read) }
            try await server.waitForImageSources(read)
            let indices = artwork.map { Set($0.pages.flatMap { $0.placements.map(\.sourceIndex) }) }
            let photos = try server.printSources(selection, indices: indices)
            if !preparing { server.renderingPrint = true }
            defer { if !preparing { server.renderingPrint = false } }
            let result = try await render(photos)
            if preparing {
                try Task.checkCancellation()
                guard serverReview === server, server.tab.lease === selection.lease, server.connected, !server.loading else {
                    throw RemoteError("Reopen Print Layout from the connected server folder.")
                }
                _ = try server.printSources(selection)
            }
            return result
        }
        let inputs = PhotoFileSelection(selection.inputs.captures, lease: selection.lease)
        acceptFileCommand(inputs, access: .image(pairedJPEG: selection.prefersPairedJPEG))
        defer { finishFileCommand(inputs) }
        try await awaitEarlierMetadata(for: inputs)
        let approved = selection.photos
        guard inputs.captures == selection.inputs.captures else { throw XMPStoreError.sourceChanged }
        return try await render(approved)
    }

    func submitPrintJob() {
        let model = printLayout
        guard !isQuitting, printTask == nil, let request = model.beginPrinting() else { return }
        let id = UUID()
        printTask = Task { [self] in
            defer {
                printTask = nil
                if printJobStatus?.id == id { printJobStatus = nil }
            }
            var status = JobStatus(id: id, workflow: .printPhotos, phase: .preparing)
            do {
                try await model.printPhotos(request, in: self) { count, total, pdf in
                    status.phase = total == 0 ? .preparing : .running
                    status.progress = total == 0 ? nil : .init(completed: count, total: total)
                    status.destination = pdf?.path
                    status.canStop = !Task.isCancelled && (total == 0 || count < total)
                    printJobStatus = status
                    guard total > 0 else { return }
                    let receipt = pdf == nil ? "\(count) of \(total) print segments accepted." : "PDF saved."
                    status.message = receipt
                    guard count > 0 else { return }
                    recordJobLog(jobID: id, workflow: .printPhotos, step: pdf == nil ? "Accepted" : "Saved",
                                 message: receipt, affectedPath: pdf?.path)
                }
                status.phase = .done
            } catch is CancellationError {
                guard printJobStatus?.id == id else { return } // Cancel in the settings panel.
                status.phase = .stopped
                status.message = status.message ?? "Print preparation stopped."
            } catch {
                model.errorMessage = error.localizedDescription
                status.phase = .failed
                status.message = [status.message, error.localizedDescription].compactMap { $0 }.joined(separator: " ")
            }
            status.canStop = false
            showJobOutcome(status)
            if status.phase == .done { request.window.close() }
        }
    }
}
