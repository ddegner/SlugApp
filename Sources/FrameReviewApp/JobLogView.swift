import AppKit
import SwiftUI

struct JobLogRequest: Equatable {
    let jobID: UUID?
    private let id = UUID()
}

extension Workspace {
    func openJobLog(jobID: UUID? = nil) {
        jobLogRequest = JobLogRequest(jobID: jobID)
        presentJobLogWindow?()
    }

    func recordJobLog(jobID: UUID, workflow: JobLogWorkflow, severity: JobLogSeverity = .info,
                      step: String, message: String, affectedPath: String? = nil) {
        jobLog.record(.init(jobID: jobID, workflow: workflow, severity: severity,
                            step: step, message: message, affectedPath: affectedPath))
    }
}

struct JobLogView: View {
    static let windowID = "job-log"

    private struct ReadRequest: Equatable {
        let query: JobLogQuery
        let focus: JobLogRequest

        func sharesScope(with other: Self) -> Bool {
            focus == other.focus && query.jobID == other.query.jobID && query.workflow == other.query.workflow
                && query.errorsOnly == other.query.errorsOnly
        }
    }

    let workspace: Workspace
    @State private var query = JobLogQuery()
    @State private var snapshot: JobLogSnapshot?
    @State private var displayedRequest: ReadRequest?
    @State private var selection: JobLogEvent.ID?
    @State private var openError: String?

    private var request: ReadRequest { ReadRequest(query: query, focus: workspace.jobLogRequest) }

    var body: some View {
        VStack(spacing: 0) {
            filters
            Divider()
            if let snapshot, displayedRequest?.sharesScope(with: request) == true {
                if snapshot.entries.isEmpty {
                    let isFiltered = query.errorsOnly || query.jobID != nil || query.workflow != nil || !query.search.isEmpty
                    ContentUnavailableView(isFiltered ? "No Matching Entries" : "No Log Entries", systemImage: "doc.text")
                } else {
                    entries(snapshot.entries)
                }
                if let entry = snapshot.entries.first(where: { $0.id == selection }) {
                    Divider()
                    details(entry)
                }
                if let activeJob = activeJob(in: snapshot) {
                    jobActions(activeJob)
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading Log")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error = openError ?? snapshot?.storageError {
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
        .background {
            JobLogWindowRegistration(workspace: workspace)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onDisappear(perform: workspace.jobLogWindowDidClose)
        .toolbar {
            ToolbarItem {
                Button("Open Log File", systemImage: "doc.text", action: openFile)
                    .help("Open Log File")
            }
        }
        .searchable(text: $query.search, placement: .toolbar, prompt: "Search Log")
        .onChange(of: workspace.jobLogRequest, initial: true) { _, request in
            query = JobLogQuery(jobID: request.jobID)
            selection = nil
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
                if let selection, !next.entries.contains(where: { $0.id == selection }) {
                    self.selection = nil
                }
            }
        }
    }

    private var filters: some View {
        HStack(spacing: 12) {
            Picker("Job", selection: $query.jobID) {
                Text("All Jobs").tag(nil as UUID?)
                let jobs = snapshot?.jobs ?? []
                if let selected = query.jobID, !jobs.contains(where: { $0.id == selected }) {
                    Text(selected.uuidString).tag(Optional(selected))
                }
                ForEach(jobs) { job in
                    Text("\(job.workflow.rawValue) · \(String(job.id.uuidString.prefix(8)))").tag(Optional(job.id))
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
                Text(event.timestamp, format: .dateTime.month(.abbreviated).day().year().hour().minute().second())
                    .monospacedDigit()
            }
            .width(min: 120, ideal: 175)
            TableColumn("Workflow") { event in
                Text(event.workflow.rawValue)
            }
            .width(min: 80, ideal: 110)
            TableColumn("Level") { event in
                severity(event.severity)
            }
            .width(min: 62, ideal: 75)
            TableColumn("Step") { event in
                Text(verbatim: event.step).lineLimit(1)
            }
            .width(min: 75, ideal: 145)
            TableColumn("Message") { event in
                Text(verbatim: event.message).lineLimit(1)
            }
            .width(min: 145)
        }
        .accessibilityLabel("Job Log")
    }

    private func activeJob(in snapshot: JobLogSnapshot) -> JobLogSnapshot.Job? {
        let selectedJobID = query.jobID ?? snapshot.entries.first(where: { $0.id == selection })?.jobID
        guard let selectedJobID else { return nil }
        return snapshot.jobs.first(where: { $0.id == selectedJobID })
    }

    @ViewBuilder private func jobActions(_ job: JobLogSnapshot.Job) -> some View {
        switch job.workflow {
        case .export:
            Divider()
            HStack {
                Spacer()
                Button("Check Result") { workspace.checkExportResult(job.id) }
                    .disabled(workspace.exports.isWorking)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        case .ingest, .copyPhotos, .rename:
            Divider()
            JobLogTransferActions(workspace: workspace, jobID: job.id) {
                guard let snapshot, displayedRequest?.sharesScope(with: request) == true else { return false }
                return activeJob(in: snapshot)?.id == job.id
            }
            .id(job.id)
        case .application, .autoIngest, .batchMetadata, .embedMetadata:
            EmptyView()
        }
    }

    private func details(_ event: JobLogEvent) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: event.message)
                if let affectedPath = event.affectedPath {
                    Text(verbatim: affectedPath).foregroundStyle(.secondary)
                }
                if let jobID = event.jobID {
                    Text("Job \(jobID.uuidString)").foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .defaultScrollAnchor(.top)
        .frame(height: 90)
    }

    private func severity(_ value: JobLogSeverity) -> some View {
        let color: Color = switch value {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
        return Text(value.rawValue).foregroundStyle(color)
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
