import AppKit
import FrameReviewCore
import SwiftUI

struct JobLogRequest: Equatable {
    let jobID: UUID?
    var workflow: JobLogWorkflow?
    private let id = UUID()
}

extension Workspace {
    func openJobLog(jobID: UUID? = nil, workflow: JobLogWorkflow? = nil) {
        guard !isQuitting else { return }
        let hasLogReconnect = transferReconnectRequest != nil
        if jobID != nil || workflow != nil || !hasLogReconnect {
            cancelTransferReconnect()
            jobLogRequest = JobLogRequest(jobID: jobID, workflow: workflow)
        }
        presentJobLogWindow?()
    }

    @discardableResult
    func recordJobLog(jobID: UUID?, workflow: JobLogWorkflow, severity: JobLogSeverity = .info,
                      step: String, message: String, affectedPath: String? = nil,
                      attention: JobLogAttention? = nil, context: JobLogEvent.Context? = nil) -> JobLogEvent {
        let event = JobLogEvent(jobID: jobID, workflow: workflow, severity: severity,
                                step: step, message: message, affectedPath: affectedPath, attention: attention,
                                context: context)
        jobLog.record(event)
        return event
    }
}

struct JobLogCatalog: Sendable {
    var transfers: [JobLogSnapshot.Job] = []
    var exports: [JobLogSnapshot.Job] = []

    static func transfer(_ summary: FileJobSummary) -> JobLogSnapshot.Job {
        .init(id: summary.id, workflow: JobLogWorkflow(summary), date: summary.createdAt,
              destination: summary.primaryDirectory?.lastPathComponent, transferSummary: summary)
    }

    func jobs(in snapshot: JobLogSnapshot?, currentTransfer: FileJobSummary?,
              currentExports: [ExportJobRecord], captureOne: [JobLogSnapshot.Job] = []) -> [JobLogSnapshot.Job] {
        var byID: [UUID: JobLogSnapshot.Job] = [:]
        for job in snapshot?.jobs ?? [] { byID[job.id] = job }
        for job in transfers { byID[job.id] = job }
        for job in exports { byID[job.id] = job }
        if let currentTransfer { byID[currentTransfer.id] = Self.transfer(currentTransfer) }
        for record in currentExports { byID[record.id] = record.logJob }
        for receipt in captureOne { byID[receipt.id] = receipt }
        return byID.values.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

struct JobLogView: View {
    static let windowID = "job-log"

    private struct ReadRequest: Equatable {
        let query: JobLogQuery
        let focus: JobLogRequest

        func sharesScope(with other: Self) -> Bool {
            focus == other.focus && query.jobID == other.query.jobID && query.workflow == other.query.workflow
                && query.errorsOnly == other.query.errorsOnly && query.includesFileEvents == other.query.includesFileEvents
        }
    }

    private struct TransferIndexRequest: Equatable {
        let focus: JobLogRequest
        let currentJobID: UUID?
    }

    let workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = JobLogQuery(includesFileEvents: false)
    @State private var snapshot: JobLogSnapshot?
    @State private var displayedRequest: ReadRequest?
    @State private var selection: Set<JobLogEvent.ID> = []
    @State private var confirmsClear = false
    @State private var catalog = JobLogCatalog()
    @State private var transferIndexError: String?
    @State private var exportIndexError: String?
    @State private var openError: String?
    @State private var exportDocument: JobLogExportDocument?
    @State private var showsLogExporter = false
    @State private var showsEntryDetails = false
    @State private var copyingFullLog = false
    @State private var copiedFullLog = false

    private var request: ReadRequest { ReadRequest(query: query, focus: workspace.jobLogRequest) }

    var body: some View {
        VStack(spacing: 0) {
            let jobs = catalog.jobs(in: snapshot, currentTransfer: workspace.currentJobSummary,
                                    currentExports: workspace.exports.records,
                                    captureOne: workspace.captureOneCatalogReceipts.values.map(\.logJob))
            let entriesInScope = displayedRequest?.sharesScope(with: request) == true ? snapshot?.entries ?? [] : []
            let selectedJob = activeJob(in: jobs, entries: entriesInScope)
            filters(jobs)
                .modifier(ReviewWindowSurface(color: ReviewTheme.sidebar))
            Divider()
            if let snapshot, displayedRequest?.sharesScope(with: request) == true {
                if snapshot.entries.isEmpty {
                    let isFiltered = query.errorsOnly || query.jobID != nil || query.workflow != nil || !query.search.isEmpty
                    ContentUnavailableView {
                        Label {
                            if isFiltered { Text("No Matching Entries") }
                        } icon: {
                            Image(systemName: "doc.text")
                        }
                        .accessibilityHidden(!isFiltered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    entries(snapshot.entries)
                }
                if selection.count == 1, let entry = entriesInScope.first(where: { selection.contains($0.id) }),
                   entry.hasEntryDetails {
                    Divider()
                    details(entry)
                        .modifier(ReviewWindowSurface(color: ReviewTheme.sidebar))
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading Log")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let selectedJob { jobActions(selectedJob) }
            if let error = openError ?? snapshot?.storageError ?? transferIndexError ?? exportIndexError {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
        }
        .modifier(TransferReconnectFileImporter(workspace: workspace))
        .background {
            JobLogWindowRegistration(workspace: workspace)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onDisappear(perform: workspace.jobLogWindowDidClose)
        .toolbar {
            ToolbarItemGroup {
                Button(copiedFullLog ? "Copied" : "Copy Full Log",
                       systemImage: copiedFullLog ? "checkmark" : "document.on.document", action: copyFullLog)
                    .disabled(copyingFullLog)
                    .accessibilityIdentifier("jobLogCopyFull")
                Menu("Log Options", systemImage: "ellipsis.circle") {
                    Toggle("Show File Events", isOn: $query.includesFileEvents)
                    Divider()
                    Button("Copy Selected Rows") { JobLogEvent.copyToPasteboard(entriesSelected(in: selection)) }
                        .disabled(selection.isEmpty)
                    Button("Copy Errors") {
                        Task {
                            let scope = JobLogQuery(jobID: query.jobID, workflow: query.workflow, errorsOnly: true)
                            let snapshot = await workspace.jobLog.snapshot(matching: scope)
                            let text = await JobLogEvent.encodeForClipboard(snapshot.entries)
                            if let text { ReviewPasteboard.copy(text) }
                        }
                    }
                    Button("Save Log…", action: saveLog).disabled(exportDocument != nil)
                    Button("Open Log File", action: openFile)
                    Divider()
                    Button("Clear Log…", role: .destructive) { confirmsClear = true }
                }
            }
        }
        .task(id: copiedFullLog) {
            guard copiedFullLog else { return }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            copiedFullLog = false
        }
        .fileExporter(
            isPresented: $showsLogExporter,
            document: exportDocument,
            contentType: .data,
            defaultFilename: JobLogExportDocument.defaultFilename
        ) { result in
            exportDocument = nil
            switch result {
            case .success: openError = nil
            case .failure(let error): openError = error.localizedDescription
            }
        } onCancellation: {
            exportDocument = nil
        }
        .fileDialogMessage("Save Log")
        .fileDialogConfirmationLabel("Save")
        .confirmationDialog("Clear the log?", isPresented: $confirmsClear) {
            Button("Clear Log", role: .destructive) {
                Task {
                    openError = nil
                    do { try await workspace.jobLog.clear() }
                    catch { openError = error.localizedDescription }
                }
            }
        } message: {
            Text("This removes the saved diagnostic entries.")
        }
        .searchable(text: $query.search, placement: .toolbar, prompt: "Search Log")
        .onChange(of: workspace.jobLogRequest, initial: true) { _, request in
            query = JobLogQuery(jobID: request.jobID, workflow: request.workflow, includesFileEvents: query.includesFileEvents)
            selection = []
        }
        .onChange(of: selection) { _, selected in
            if selected.isEmpty { showsEntryDetails = false }
        }
        .onChange(of: query.jobID) { _, _ in cancelReconnectIfOutOfScope() }
        .onChange(of: query.workflow) { _, _ in cancelReconnectIfOutOfScope() }
        .onChange(of: query.errorsOnly) { _, _ in cancelReconnectIfOutOfScope() }
        .task(id: TransferIndexRequest(focus: workspace.jobLogRequest,
                                       currentJobID: workspace.currentJobSummary?.id)) {
            do {
                let summaries = try await workspace.operations?.historyReader.jobSummaries() ?? []
                try Task.checkCancellation()
                catalog.transfers = summaries.map(JobLogCatalog.transfer)
                transferIndexError = workspace.operationsError
            } catch {
                guard !Task.isCancelled else { return }
                transferIndexError = error.localizedDescription
            }
        }
        .task(id: workspace.exports.records.first?.id, priority: .utility) {
            do {
                let jobs = try await workspace.exports.store.jobsForLog()
                try Task.checkCancellation()
                catalog.exports = jobs
                exportIndexError = nil
            } catch {
                guard !Task.isCancelled else { return }
                exportIndexError = error.localizedDescription
            }
        }
        .task(id: request) {
            let requested = request
            if !requested.query.search.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            for await _ in workspace.jobLog.changes() {
                let next = await workspace.jobLog.snapshot(matching: requested.query)
                guard !Task.isCancelled, requested == request else { return }
                snapshot = next
                displayedRequest = requested
                selection.formIntersection(next.entries.map(\.id))
            }
        }
    }

    private func filters(_ jobs: [JobLogSnapshot.Job]) -> some View {
        HStack(spacing: 12) {
            Picker("Job", selection: $query.jobID) {
                Text("All Jobs").tag(nil as UUID?)
                let shown = jobs.filter { query.workflow == nil || $0.workflow == query.workflow || $0.id == query.jobID }
                if let selected = query.jobID, !shown.contains(where: { $0.id == selected }) {
                    Text("Selected Job").tag(Optional(selected))
                }
                ForEach(shown) { job in
                    Text(jobTitle(job)).tag(Optional(job.id))
                }
            }
            Picker("Workflow", selection: $query.workflow) {
                Text("All Workflows").tag(nil as JobLogWorkflow?)
                ForEach(JobLogWorkflow.allCases) { workflow in
                    Text(workflow.rawValue).tag(Optional(workflow))
                }
            }
            Toggle("Errors Only", isOn: $query.errorsOnly)
            Spacer(minLength: 0)
            Picker("Time Order", selection: $query.order) {
                ForEach(JobLogQuery.Order.allCases) { order in
                    Text(order.rawValue).tag(order)
                }
            }
            .labelsHidden()
        }
        .pickerStyle(.menu)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func entries(_ entries: [JobLogEvent]) -> some View {
        Table(entries, selection: $selection) {
            TableColumn("Time") { event in
                Text(event.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                    .monospacedDigit()
                    .help(event.timestamp.formatted())
            }
            .width(min: 108, ideal: 136)
            TableColumn("Activity") { event in
                HStack(spacing: 5) {
                    if event.severity != .info {
                        Image(systemName: event.severity == .error ? "exclamationmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(event.severity == .error ? Color.red : Color.orange)
                            .accessibilityLabel(event.severity.rawValue)
                    }
                    Text(verbatim: activityTitle(event)).lineLimit(1)
                }
            }
            .width(min: 120, ideal: 214)
            TableColumn("Result") { event in
                Text(verbatim: event.message).lineLimit(1)
            }
            .width(min: 235, ideal: 340)
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
        .accessibilityLabel("Job Log")
        .onCopyCommand {
            guard let text = JobLogEvent.encodedRows(entriesSelected(in: selection)) else { return [] }
            return [NSItemProvider(object: text as NSString)]
        }
        .contextMenu(forSelectionType: JobLogEvent.ID.self) { ids in
            Button(ids.count == 1 ? "Copy Row" : "Copy Rows") {
                JobLogEvent.copyToPasteboard(entriesSelected(in: ids))
            }
            .disabled(ids.isEmpty)
        }
    }

    private func activityTitle(_ event: JobLogEvent) -> String {
        if let action = event.context?.action {
            if event.step.localizedCaseInsensitiveContains(action) { return event.step }
            return "\(action) · \(event.step)"
        }
        if event.workflow == .application { return event.step }
        return "\(event.workflow.rawValue) · \(event.step)"
    }

    private func entriesSelected(in ids: Set<JobLogEvent.ID>) -> [JobLogEvent] {
        snapshot?.entries.filter { ids.contains($0.id) } ?? []
    }

    private func jobTitle(_ job: JobLogSnapshot.Job) -> String {
        let date = job.date.formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
        return [job.workflow.rawValue, job.destination, date].compactMap { $0 }.joined(separator: " · ")
    }

    private func activeJob(in jobs: [JobLogSnapshot.Job], entries: [JobLogEvent]) -> JobLogSnapshot.Job? {
        let selectedJobID = query.jobID ?? (selection.count == 1 ? entries.first(where: { selection.contains($0.id) })?.jobID : nil)
        guard let selectedJobID else { return nil }
        return jobs.first(where: { $0.id == selectedJobID })
    }

    @ViewBuilder private func jobActions(_ job: JobLogSnapshot.Job) -> some View {
        let focus = workspace.jobLogRequest
        switch job.workflow {
        case .export:
            Divider()
            JobLogExportDetails(workspace: workspace, jobID: job.id) { isSelected(job.id, focus: focus) }
                .id(job.id)
        case .ingest, .copyPhotos, .rename, .autoIngest:
            if job.workflow != .autoIngest || catalog.transfers.contains(where: { $0.id == job.id })
                || workspace.currentJobSummary?.id == job.id {
                Divider()
                JobLogTransferActions(workspace: workspace, jobID: job.id, persistedSummary: job.transferSummary,
                                      result: snapshot?.transferResults[job.id]) { isSelected(job.id, focus: focus) }
                    .id(job.id)
            }
        case .captureOneCatalog:
            if let receipt = workspace.captureOneCatalogReceipts[job.id], receipt.phase == .verified {
                Divider()
                Button("Reveal Catalog") {
                    if isSelected(job.id, focus: focus) { NSWorkspace.shared.activateFileViewerSelecting([receipt.catalog]) }
                }
                .padding(10)
            } else if let receipt = workspace.captureOneCatalogReceipts[job.id] {
                Divider()
                HStack {
                    Text(verbatim: receipt.catalog.path).lineLimit(1).truncationMode(.middle).help(receipt.catalog.path)
                    Spacer()
                    if receipt.batchID == nil {
                        Button("Check Result") {
                            guard isSelected(job.id, focus: focus) else { return }
                            workspace.checkCaptureOneResult(job.id)
                        }
                        .disabled(!workspace.canCheckCaptureOneResult)
                    }
                }
                .padding(10)
            }
        case .saveMetadata:
            if let write = workspace.interruptedSidecarWrites.values.first(where: { $0.id == job.id }) {
                Divider()
                HStack {
                    Text(verbatim: write.capture.sidecar.path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Check Result") {
                        guard isSelected(job.id, focus: focus) else { return }
                        workspace.checkInterruptedSidecar(write)
                    }
                    .disabled(workspace.marksStore.entry(for: write.capture.id).isPending)
                }
                .padding(10)
            } else if let interrupted = workspace.interruptedMetadataEmbeddings[job.id],
               let target = interrupted.record.remaining.first {
                Divider()
                HStack {
                    Text(verbatim: target.image.url.path).lineLimit(1).truncationMode(.middle).help(target.image.url.path)
                    Spacer()
                    if interrupted.canRetry {
                        Button("Retry Embedding") {
                            guard isSelected(job.id, focus: focus) else { return }
                            workspace.retryMetadataEmbedding(job.id)
                        }
                        .disabled(!workspace.canRetryMetadataEmbedding(job.id))
                    } else if interrupted.canEmbedSavedMetadata {
                        Text("Use Metadata → Embed Saved Metadata").foregroundStyle(.secondary)
                    } else {
                        Text("Verify files manually").foregroundStyle(.secondary)
                    }
                }
                .padding(10)
            }
        case .application, .batchMetadata, .embedMetadata:
            EmptyView()
        }
    }

    private func isSelected(_ jobID: UUID, focus: JobLogRequest) -> Bool {
        guard workspace.jobLogRequest == focus else { return false }
        if let selected = query.jobID { return selected == jobID }
        guard displayedRequest?.sharesScope(with: request) == true,
              selection.count == 1, let snapshot else { return false }
        return snapshot.entries.contains { selection.contains($0.id) && $0.jobID == jobID }
    }

    private func details(_ event: JobLogEvent) -> some View {
        DisclosureGroup("Entry Details", isExpanded: $showsEntryDetails) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if event.severity != .info || event.message.contains("\n") {
                        Text(verbatim: event.message)
                    }
                    if let source = event.context?.sourcePath {
                        LabeledContent("Source", value: source)
                    }
                    if let path = event.affectedPath {
                        LabeledContent(event.context?.role?.rawValue.capitalized ?? "Path", value: path)
                    }
                    if let failure = event.context?.failure, event.step != failure.stage.logTitle {
                        LabeledContent("Stage", value: failure.stage.logTitle)
                    }
                    if let result = event.context?.transfer, event.context?.transferID != nil {
                        LabeledContent("Copies", value: "\(result.primary.completed) / \(result.primary.total) verified")
                    }
                    if let verified = event.context?.verifiedPaths, !verified.isEmpty {
                        ForEach(verified.indices, id: \.self) { index in
                            LabeledContent("Verified", value: verified[index])
                        }
                    }
                    if let transfer = event.context?.transferID, transfer != event.jobID {
                        Button("Show Transfer Record", systemImage: "arrow.up.right.square") {
                            workspace.openJobLog(jobID: transfer)
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 5)
            }
            .defaultScrollAnchor(.top)
            .frame(height: 116)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func cancelReconnectIfOutOfScope() {
        if let reconnect = workspace.transferReconnectRequest, !reconnect.isSelected() {
            workspace.cancelTransferReconnect(reconnect)
        }
    }

    private func copyFullLog() {
        guard !copyingFullLog else { return }
        copyingFullLog = true
        copiedFullLog = false
        Task {
            defer { copyingFullLog = false }
            do {
                let report = try await workspace.jobLog.fullReport()
                copiedFullLog = ReviewPasteboard.copy(report)
                openError = copiedFullLog ? nil : "Couldn’t copy the log."
            } catch {
                openError = error.localizedDescription
            }
        }
    }

    private func saveLog() {
        guard exportDocument == nil, workspace.transferReconnectRequest == nil,
              let window = workspace.jobLogWindow, window.attachedSheet == nil else { return }
        exportDocument = JobLogExportDocument(log: workspace.jobLog)
        showsLogExporter = true
    }

    private func openFile() {
        openError = nil
        Task {
            do {
                let file = try await workspace.jobLog.openFile()
                if !NSWorkspace.shared.open(file) { openError = "Couldn’t open the log file." }
            } catch {
                openError = "Couldn’t open the log file. \(error.localizedDescription)"
            }
        }
    }
}

extension JobLogEvent {
    fileprivate var hasEntryDetails: Bool {
        severity != .info || message.contains("\n") || affectedPath != nil
            || context?.sourcePath != nil || context?.transferID != nil || context?.failure != nil
            || context?.verifiedPaths?.isEmpty == false
    }

    @concurrent static func encodeForClipboard(_ entries: [Self]) async -> String? { encodedRows(entries) }

    static func encodedRows(_ entries: [Self]) -> String? {
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let date = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
        encoder.dateEncodingStrategy = .custom { timestamp, destination in
            try date.format(timestamp).encode(to: destination)
        }
        return entries.compactMap { event in
            (try? encoder.encode(event)).map { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n")
    }

    @MainActor static func copyToPasteboard(_ entries: [Self]) {
        guard let text = encodedRows(entries) else { return }
        ReviewPasteboard.copy(text)
    }
}
