import SwiftUI

struct ReviewIssueControl: View {
    let workspace: Workspace
    let showDetails: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let count = workspace.currentFooterIssues.count
        ReviewActivityIcon(glyph: count == 0 ? "book.closed" : "exclamationmark.triangle.fill",
                           label: "Issues and Log", help: "Show current warnings and errors",
                           tint: count == 0 ? .secondary : warningColor(in: colorScheme), action: showDetails)
            .accessibilityValue(count == 0 ? "No current issues" : "\(count) current \(count == 1 ? "issue" : "issues")")
            .accessibilityIdentifier("reviewFooterLog")
    }
}

struct ReviewIssuesPopover: View {
    let workspace: Workspace
    let window: ReviewWindow
    let openLog: (UUID?) -> Void

    var body: some View {
        let issues = workspace.currentFooterIssues
        ReviewPopoverSurface(owner: workspace.reviewWindow(for: window), width: 374) { cap in
            HStack {
                Text(issues.isEmpty ? "No current issues" : "\(issues.count) \(issues.count == 1 ? "issue" : "issues")")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("reviewFooterIssueCount")
                Spacer()
                ReviewActivityIcon(glyph: "document.on.document", label: "Copy All Current Issues",
                                   help: "Copy current warnings and errors (⇧⌘C)",
                                   shortcut: KeyboardShortcut("c", modifiers: [.command, .shift])) {
                    copy(issues.map(\.event))
                }
                    .accessibilityIdentifier("reviewFooterCopyIssues")
                    .disabled(issues.isEmpty)
            }
            if !issues.isEmpty {
                Divider()
                ReviewPopoverScroll(cap: cap, fitsContent: issues.count < 7) {
                    if issues.count < 7 {
                        VStack(spacing: 0) { issueRows(issues) }
                    } else {
                        LazyVStack(spacing: 0) { issueRows(issues) }
                    }
                }
            }
            Divider()
            HStack {
                ReviewActivityIcon(glyph: "book", label: "Open Full Log",
                                   help: workspace.shortcutHelp("Open Full Log", for: .showLog),
                                   tint: .primary) { openLog(nil) }
                    .accessibilityIdentifier("reviewFooterOpenLog")
                Spacer()
                ReviewActivityIcon(glyph: "checkmark.circle", label: "Clear Current Errors",
                                   help: "Acknowledge current warnings and errors. Full Log is kept.",
                                   tint: .primary, size: 17) { workspace.acknowledgeFooterIssues(issues) }
                    .accessibilityIdentifier("reviewFooterClearIssues")
                    .disabled(issues.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func issueRows(_ issues: [JobLogIssueGroup]) -> some View {
        ForEach(issues) { issue in
            ReviewIssueRow(event: issue.event, copy: { copy([issue.event]) }, openLog: openLog)
            if issue.id != issues.last?.id { Divider() }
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
    let event: JobLogEvent
    let copy: () -> Void
    let openLog: (UUID?) -> Void
    @State private var expanded = false
    @Environment(\.colorScheme) private var colorScheme

    private var filename: String? {
        event.affectedPath?.split(separator: "/").last.map(String.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: event.severity == .error ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(event.severity == .error ? Color(nsColor: .systemRed) : warningColor(in: colorScheme))
                        .frame(width: 15)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(filename ?? event.step)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(event.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 17)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([event.severity.rawValue, filename ?? event.step, event.message].joined(separator: ", "))
            .accessibilityValue(expanded ? "Details shown" : "Details hidden")
            .accessibilityIdentifier("reviewFooterIssueDetails")
            .help(expanded ? "Hide details" : "Show full issue details")

            if expanded {
                HStack {
                    Text(event.workflow.rawValue + " · " + event.step)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    ReviewActivityIcon(glyph: "document.on.document", label: "Copy Issue",
                                       help: "Copy this issue and its full path", action: copy)
                        .accessibilityIdentifier("reviewFooterCopyIssue")
                    if let jobID = event.jobID {
                        ReviewActivityIcon(glyph: "book", label: "Open Job Log",
                                           help: "Show this job in Log") { openLog(jobID) }
                    }
                }
                .padding(.leading, 23)
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.message)
                    if let path = event.affectedPath {
                        Text(verbatim: path)
                            .monospaced()
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("reviewFooterIssuePath")
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.leading, 23)
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func warningColor(in appearance: ColorScheme) -> Color {
    appearance == .dark ? .yellow : Color(red: 0.52, green: 0.34, blue: 0.02)
}
