import FrameReviewCore
import SwiftUI

struct ReviewIssueControl: View {
    let activity: ReviewActivityState
    let showDetails: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let count = activity.issueCount
        Button(action: showDetails) {
            HStack(spacing: 4) {
                Image(systemName: "book")
                if count > 0 { Text("\(count)").monospacedDigit() }
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(count == 0 ? Color.secondary : warningColor(in: colorScheme))
            .frame(minWidth: 28, minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help("Show warnings and Log")
        .accessibilityLabel("Issues and Log")
        .accessibilityValue(count == 0 ? "No current issues" : "\(count) current \(count == 1 ? "issue" : "issues")")
        .accessibilityIdentifier("reviewFooterLog")
    }
}

struct ReviewIssuesPopover: View {
    let workspace: Workspace
    let window: ReviewWindow
    let openLog: (UUID?) -> Void

    var body: some View {
        let issues = workspace.reviewActivity.issues
        ReviewPopoverSurface(owner: workspace.reviewWindow(for: window), width: 374) { cap in
            if issues.isEmpty {
                Text("No current issues").font(.headline)
            } else {
                ReviewPopoverScroll(cap: cap, fitsContent: issues.count < 7) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(issues) { issue in
                            ReviewIssueRow(issue: issue, copy: { copy([issue.event]) },
                                           openLog: openLog, acknowledge: {
                                workspace.reviewActivity.acknowledge([issue])
                            })
                            if issue.id != issues.last?.id { Divider() }
                        }
                    }
                }
            }
            if issues.count != 1 {
                Divider()
                HStack {
                    Button("Open Full Log") { openLog(nil) }
                        .buttonStyle(.link).accessibilityIdentifier("reviewFooterOpenLog")
                    Spacer()
                    if !issues.isEmpty {
                        Text("\(issues.count) issues").font(.caption)
                            .accessibilityIdentifier("reviewFooterIssueCount")
                        ReviewActivityIcon(glyph: "document.on.document", label: "Copy All Current Issues",
                                           help: "Copy current warnings and errors (⇧⌘C)",
                                           shortcut: KeyboardShortcut("c", modifiers: [.command, .shift])) {
                            copy(issues.map(\.event))
                        }.accessibilityIdentifier("reviewFooterCopyIssues")
                    }
                }
            }
        }
    }

    private func copy(_ events: [JobLogEvent]) {
        ReviewPasteboard.copy(events.map { event in
            [event.timestamp.formatted(), event.severity.rawValue, event.workflow.rawValue, event.step,
             event.message, event.affectedPath].compactMap { $0 }.joined(separator: " · ")
        }.joined(separator: "\n"))
    }
}

private struct ReviewIssueRow: View {
    let issue: JobLogIssueGroup
    let copy: () -> Void
    let openLog: (UUID?) -> Void
    let acknowledge: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let event = issue.event
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(warningColor(in: colorScheme))
                Text(event.workflow.rawValue + (event.severity == .error ? " failed" : " warning"))
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                ReviewActivityIcon(glyph: "xmark.circle.fill", label: "Acknowledge " + event.workflow.rawValue,
                                   help: "Acknowledge this issue. The Log entry is kept.", size: 18,
                                   action: acknowledge)
                    .accessibilityIdentifier("reviewFooterClearIssues")
            }
            VStack(alignment: .leading, spacing: 4) {
                if let failure = event.context?.failure {
                    Text(failure.stage.logTitle).fontWeight(.medium)
                } else if !["Failed", "Needs attention"].contains(event.step) {
                    Text(event.step).fontWeight(.medium)
                }
                Text(event.message).accessibilityIdentifier("reviewFooterIssueDetails")
                if let path = event.affectedPath {
                    Text(verbatim: path).foregroundStyle(.secondary)
                        .accessibilityIdentifier("reviewFooterIssuePath")
                }
            }.font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let result = event.context?.transfer {
                Divider()
                countRow("Primary", result.primary)
                if let backup = result.backup { countRow("Backup", backup) }
            }
            HStack {
                Button("Show in Log") { openLog(event.jobID) }
                    .accessibilityIdentifier("reviewFooterOpenLog")
                Spacer()
                ReviewActivityIcon(glyph: "document.on.document", label: "Copy Issue",
                                   help: "Copy this issue and its full path", action: copy)
                    .accessibilityIdentifier("reviewFooterCopyIssue")
            }
        }
    }

    private func countRow(_ label: String, _ count: JobStatus.Count) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text("\(count.completed) of \(count.total) files verified").monospacedDigit()
        }.font(.callout)
    }
}

private func warningColor(in appearance: ColorScheme) -> Color {
    appearance == .dark ? .yellow : Color(red: 0.52, green: 0.34, blue: 0.02)
}
