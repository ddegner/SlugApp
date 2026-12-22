import AppKit
import FrameReviewCore
import Observation

struct PrintSelection: Sendable {
    let id = UUID()
    let lease: FolderLease
    let photos: [PrintPhoto]

    init(lease: FolderLease, captures: [PhotoCapture], prefersPairedJPEG: Bool) {
        self.lease = lease
        photos = captures.map {
            PrintPhoto(file: prefersPairedJPEG ? $0.raster ?? $0.primary : $0.primary, filename: $0.filename)
        }
    }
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
    private(set) var printers: [PrintPrinter] = []
    private(set) var plan = PhotoPrintLayout.Plan()
    private(set) var estimates: [PhotoPrintLayout.Orientation: CGFloat] = [:]
    private(set) var activity: Activity?
    private(set) var notice: String?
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
    var isReading: Bool { selection != nil && sources.isEmpty }
    var canPrint: Bool { activity == nil && !printerMissing && plan.canPrint }

    func begin(_ selection: PrintSelection) {
        guard activity == nil else { return }
        self.selection = selection
        cropAnchors.removeAll()
        retryPrintInfo = nil
        notice = nil
        sources = []
        page = 0
        refreshPrinters()
        initialize(type)
        resolve()
    }

    func close() {
        guard activity == nil else { return }
        selection = nil
        sources = []
        cropAnchors.removeAll()
        retryPrintInfo = nil
        resolve()
    }

    func prepare(_ selection: PrintSelection) async {
        let photos = selection.photos
        let media = self.media
        let prepared = await withTaskGroup(of: (Int, PhotoPrintLayout.Source).self) { group in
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
        guard !Task.isCancelled, self.selection?.id == selection.id else { return }
        sources = prepared
        resolve()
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
        notice = nil
        resolve()
    }

    private func resetPaperPreview() {
        retryPrintInfo = nil
        notice = nil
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
        activity = .panel
        notice = nil
        return PrintRequest(window: window, selection: selection, plan: plan, sources: sources, info: info, isRoll: printRoll != nil)
    }

    func printPhotos(_ request: PrintRequest, progress: (_ count: Int, _ total: Int, _ pdf: URL?) -> Void,
                     onFailure: (String) -> Void) async {
        defer { activity = nil }
        let approved = request.plan
        let info = request.info
        let selection = request.selection
        guard !Task.isCancelled, await PrintNative.chooseSettings(info, in: request.window, isRoll: request.isRoll) else { return }
        guard validateAcceptedSettings(info, approved: approved) else {
            if let notice {
                self.notice = nil
                onFailure(notice)
            }
            return
        }
        let deliveryRoll = roll

        activity = .rendering
        progress(0, 0, nil)
        do {
            let url = try await PrintPhotoPDF.render(plan: approved, photos: selection.photos, sources: request.sources, media: media)
            defer { try? FileManager.default.removeItem(at: url) }
            activity = .sending
            try await PrintNative.deliver(url, plan: approved, info: info, roll: deliveryRoll, window: request.window, accepted: progress)
        } catch let failure as PrintPhotoFailure {
            if case .unavailable(let index, _) = failure, sources.indices.contains(index) {
                sources[index] = .init(pixels: nil, filename: sources[index].filename)
                resolve()
                if let affected = plan.pages.firstIndex(where: { $0.placements.contains(where: { $0.sourceIndex == index }) }) {
                    page = affected
                }
            }
            onFailure(failure.localizedDescription)
        } catch is CancellationError {
            // The layout remains available after cancellation.
        } catch {
            onFailure(error.localizedDescription)
        }
        withExtendedLifetime(selection.lease) {}
    }

    private func validateAcceptedSettings(
        _ info: NSPrintInfo, approved: PhotoPrintLayout.Plan
    ) -> Bool {
        // The PDF destination writes the approved artwork directly, including mixed page lengths.
        if info.jobDisposition == .save,
           info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL != nil { return true }
        let across = info.dictionary()[NSPrintInfo.AttributeKey.pagesAcross] as? Int ?? 1
        let down = info.dictionary()[NSPrintInfo.AttributeKey.pagesDown] as? Int ?? 1
        guard abs(info.scalingFactor - 1) < 0.0001, across == 1, down == 1 else {
            retryPrintInfo = info
            notice = "Use 100% scale and one page per sheet in the macOS Print panel to keep these dimensions."
            return false
        }
        let saving = info.jobDisposition == .save || info.jobDisposition == .preview
        refreshPrinters()
        let destination = printers.first { $0.id == info.queueID }
        if !saving && destination == nil {
            notice = "Choose an installed printer in the macOS Print panel."
            return false
        }
        if saving, let first = approved.pages.first, PrintNative.sizesMatch(info.paperSize, first.size) { return true }

        guard let selectedPaper = PrintPaper.read(from: info) else {
            notice = "The selected printer didn’t provide a usable paper size."
            return false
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
        if !saving || !PrintNative.matches(approved, updated) {
            change {
                if !saving { $0.printer = destination?.reference }
                $0.paperID = nativeRoll?.id ?? equivalent?.id ?? selectedPaper.id
                $0.customPaper = nativeRoll == nil && equivalent == nil ? selectedPaper : nil
                $0.landscape = nativeRoll == nil && landscape
            }
        }
        guard PrintNative.matches(approved, updated) else {
            retryPrintInfo = info
            notice = "Paper or printer settings changed. Review the updated layout, then choose Print again."
            return false
        }
        if nativeRoll != nil, let first = approved.pages.first {
            guard PrintNative.sizesMatch(info.paperSize, first.size), info.orientation == .portrait else {
                notice = "The printer changed the roll size. Select the custom strip paper size in the Print panel."
                return false
            }
            let bounds = info.topLeftImageableBounds.insetBy(dx: -0.2, dy: -0.2)
            guard first.placements.allSatisfy({ bounds.contains($0.frame) }) else {
                notice = "The printer’s current margins don’t fit the strip. Enlarge the border to fit them."
                return false
            }
        }
        return true
    }
}

extension Workspace {
    func printPhotosAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard printLayout.activity == nil, let presentPrintLayout else { return .unavailable }
        if printLayout.selection != nil { return .init(isEnabled: true, perform: presentPrintLayout) }
        guard let lease = activeTab?.lease else { return .unavailable }
        let photos = fileTargets(in: mode)
        let prefersJPEG = preferences.preferPairedJPEG
        return .init(isEnabled: !photos.isEmpty) {
            self.printLayout.begin(PrintSelection(lease: lease, captures: photos, prefersPairedJPEG: prefersJPEG))
            presentPrintLayout()
        }
    }

    func submitPrintJob() {
        let model = printLayout
        guard printTask == nil, let request = model.beginPrinting() else { return }
        let id = UUID()
        printTask = Task { [self] in
            defer {
                printTask = nil
                if printJobStatus?.id == id { printJobStatus = nil }
            }
            var receipt = ""
            await model.printPhotos(request, progress: { count, total, pdf in
                let status = JobStatus(id: id, workflow: .printPhotos, phase: total == 0 ? .preparing : .running,
                                       progress: total == 0 ? nil : .init(completed: count, total: total),
                                       destination: pdf?.path,
                                       canStop: !Task.isCancelled && (total == 0 || count + 1 < total))
                printJobStatus = status
                guard total > 0 else { return }
                receipt = pdf == nil ? "\(count) of \(total) print segments accepted." : "PDF saved and verified."
                if count > 0 {
                    recordJobLog(jobID: id, workflow: .printPhotos, step: pdf == nil ? "Accepted" : "Verified",
                                           message: receipt, affectedPath: pdf?.path)
                }
            }, onFailure: { issue in
                printJobStatus = nil
                showJobOutcome(JobStatus(id: id, workflow: .printPhotos, phase: .failed,
                                                   message: receipt.isEmpty ? issue : "\(receipt) \(issue)"))
            })
            guard var status = printJobStatus else { return }
            status.phase = Task.isCancelled ? .stopped : .done
            status.canStop = false
            status.message = receipt.isEmpty ? "Print preparation stopped." : receipt
            showJobOutcome(status)
        }
    }
}
