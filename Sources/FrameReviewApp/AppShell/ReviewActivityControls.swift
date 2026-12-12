import AppKit
import Combine
import FrameReviewCore
import SwiftUI

enum ReviewActivityPane: Hashable {
    case progress, issues
}

struct ReviewActivityPresentation: Equatable {
    let id = UUID()
    let window: ReviewWindow
    let pane: ReviewActivityPane
    let returnsToAnchor: Bool
}

struct ReviewActivityControls: View {
    let workspace: Workspace
    let window: ReviewWindow
    @FocusState private var focusedAnchor: ReviewActivityPane?

    var body: some View {
        HStack(spacing: 8) {
            anchored(.issues) {
                ReviewIssueControl(workspace: workspace) { toggle(.issues) }
            } details: {
                ReviewIssuesPopover(workspace: workspace, window: window) { jobID in openLog(jobID) }
            }
            anchored(.progress) {
                ReviewProgressControl(workspace: workspace) { toggle(.progress) }
            } details: {
                ReviewProgressPopover(workspace: workspace, window: window) { jobID in openLog(jobID) }
            }
        }
        .onDisappear {
            if let presentation = workspace.activityPresentation, presentation.window == window {
                workspace.dismissActivityDetails(presentation)
            }
        }
    }

    private func anchored<Control: View, Details: View>(
        _ pane: ReviewActivityPane, @ViewBuilder control: () -> Control, @ViewBuilder details: @escaping () -> Details
    ) -> some View {
        let opened = presentation(for: pane)
        return control()
            .focused($focusedAnchor, equals: pane)
            .popover(isPresented: Binding(
                get: { presentation(for: pane) != nil },
                set: { visible in
                    if !visible, let opened { workspace.dismissActivityDetails(opened) }
                }
            ), arrowEdge: .bottom) {
                if let opened = presentation(for: pane) {
                    details()
                        .onExitCommand { workspace.dismissActivityDetails(opened, fromKeyboard: true) }
                        .onDisappear {
                            workspace.restoreActivityFocusAfterClose(opened) { focusedAnchor = pane }
                        }
                }
            }
    }

    private func presentation(for pane: ReviewActivityPane) -> ReviewActivityPresentation? {
        guard let current = workspace.activityPresentation, current.window == window, current.pane == pane else { return nil }
        return current
    }

    private func toggle(_ pane: ReviewActivityPane) {
        if let opened = presentation(for: pane) {
            workspace.dismissActivityDetails(opened)
        } else {
            workspace.presentActivityDetails(in: window, pane: pane, returnsToAnchor: focusedAnchor == pane)
        }
    }

    private func openLog(_ jobID: UUID?) {
        if let opened = workspace.activityPresentation, opened.window == window {
            workspace.dismissActivityDetails(opened)
        }
        workspace.openJobLog(jobID: jobID)
    }
}

private struct ReviewProgressControl: View {
    let workspace: Workspace
    let showDetails: () -> Void

    var body: some View {
        let active = workspace.displayedJobStatuses.filter {
            $0.phase.active && ($0.showsProgressImmediately || workspace.jobActivityClock.visibleIDs.contains($0.id))
        }
        let first = active.first { $0.workflow == .ingest } ?? active.first
        Button(action: showDetails) {
            ReviewActivityBar(status: first, height: 4)
                .frame(width: 40)
                .frame(width: 48, height: 26)
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Progress")
        .accessibilityValue(first.map { $0.progressLabel ?? $0.headline } ?? "Idle")
        .accessibilityIdentifier("reviewFooterActivity")
        .help("Show progress")
    }
}

private struct ReviewProgressPopover: View {
    let workspace: Workspace
    let window: ReviewWindow
    let openLog: (UUID?) -> Void

    var body: some View {
        let statuses = workspace.jobStatuses(includingBriefMetadataJobs: true)
        let active = statuses.filter { $0.phase.active }
        let first = active.first { $0.workflow == .ingest } ?? active.first
        let stopped = statuses.first { $0.phase == .stopped && $0.id == workspace.currentJobSummary?.id }
        let additional = active.filter { $0.id != first?.id }
        let focused = workspace.focusedCapture.flatMap { capture in
            saveState(for: capture).map { (filename: capture.filename, state: $0) }
        }

        ReviewPopoverSurface(owner: workspace.reviewWindow(for: window), width: 330) { cap in
            if let main = first ?? stopped {
                jobRow(main)
            } else {
                Text("No activity").font(.callout).foregroundStyle(.secondary)
            }
            if !additional.isEmpty || (first != nil && stopped != nil) || focused != nil {
                Divider()
                ReviewPopoverScroll(cap: cap, fitsContent: true) {
                    VStack(alignment: .leading, spacing: 9) {
                        if let stopped, first != nil { jobRow(stopped) }
                        ForEach(additional) { jobRow($0) }
                        if let focused {
                            Text(focused.filename + " · " + focused.state)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func jobRow(_ status: JobStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(status.phase.active && status.workflow == .ingest ? "Ingest" : status.headline)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if status.canStop {
                    ReviewActivityIcon(glyph: "xmark.circle.fill", label: "Stop " + status.workflow.rawValue,
                                       help: stopHelp(status), tint: Color(nsColor: .systemRed), size: 18) {
                        workspace.stopJob(status)
                    }
                    .accessibilityIdentifier("reviewFooterStopJob")
                } else if status.phase == .stopped {
                    ReviewActivityIcon(glyph: "book", label: "Open " + status.workflow.rawValue + " Log",
                                       help: "Show the completed and remaining work") { openLog(status.id) }
                }
            }
            if status.phase.active {
                ReviewActivityBar(status: status, height: 7)
                    .accessibilityHidden(true)
            }
            if let line = statusLine(status) {
                Text(line)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(status.message ?? line)
                    .accessibilityIdentifier("reviewFooterProgressStatus")
            }
        }
    }

    private func statusLine(_ status: JobStatus) -> String? {
        if status.phase == .stopped, let count = status.progress, let failed = status.failedCount,
           status.workflow == .ingest || status.workflow == .copyPhotos {
            let unfinished = max(0, count.total - count.completed - failed)
            return "\(count.completed) verified · \(failed) failed · \(unfinished) unfinished"
        }
        if status.phase == .stopping { return status.workflow == .ingest ? "Stopping ingest…" : "Stopping…" }
        if status.phase == .preparing { return status.progressLabel ?? status.titleOverride ?? status.phase.title }
        return status.progressLabel ?? status.message
    }

    private func stopHelp(_ status: JobStatus) -> String {
        switch status.workflow {
        case .ingest, .copyPhotos: "Stop at a safe checkpoint. Verified copies are kept."
        case .rename: "Stop renaming. Use Log to finish an interrupted rename."
        default: "Request a stop for " + status.workflow.rawValue
        }
    }

    private func saveState(for capture: PhotoCapture) -> String? {
        let id = capture.id
        if workspace.interruptedSidecarWrites[id] != nil { return InterruptedSidecarWrite.message }
        if let issues = workspace.metadataEmbeddingIssues[id], !issues.isEmpty {
            return issues.sorted { $0.key.path < $1.key.path }.map(\.value.message).joined(separator: " ")
        }
        if let error = workspace.marksStore.entry(for: id).error { return error }
        if workspace.marksStore.entry(for: id).isPending { return "Saving metadata…" }
        if workspace.hasScheduledMetadataAutosave(for: capture) { return "Metadata save queued" }
        if let draft = workspace.inspectorDraft(for: capture), draft.isDirty { return "Unsaved metadata edits" }
        return nil
    }
}

private struct ReviewActivityBar: View {
    let status: JobStatus?
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let segmentWidth = min(14, width)
            ZStack(alignment: .leading) {
                Capsule().fill(status == nil ? Color.gray.opacity(0.67) : Color.blue.opacity(0.23))
                if let status {
                    if let count = status.progress, count.total > 0, status.phase != .stopping {
                        let fraction = min(max(CGFloat(count.completed) / CGFloat(count.total), 0), 1)
                        Capsule().fill(.blue).frame(width: width * fraction)
                    } else if reduceMotion {
                        Capsule().fill(.blue).frame(width: segmentWidth)
                            .offset(x: (width - segmentWidth) / 2)
                    } else {
                        Capsule().fill(.blue).frame(width: segmentWidth)
                            .phaseAnimator([false, true]) { content, atEnd in
                                content.offset(x: atEnd ? width - segmentWidth : 0)
                            } animation: { _ in .easeInOut(duration: 0.9) }
                    }
                }
            }
        }
        .frame(height: height)
    }
}

struct ReviewActivityIcon: View {
    let glyph: String
    let label: String
    let help: String
    var tint: Color = .secondary
    var size: CGFloat = 14
    var shortcut: KeyboardShortcut?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: glyph)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut(shortcut)
        .accessibilityLabel(label)
        .help(help)
    }
}

struct ReviewPopoverSurface<Content: View>: View {
    let owner: NSWindow?
    let width: CGFloat
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var availableWidth: CGFloat = .infinity
    @State private var availableBodyHeight: CGFloat = 270

    var body: some View {
        let backing = ReviewTheme.background(ReviewTheme.toolbar, in: colorScheme,
                                            light: Color(nsColor: .windowBackgroundColor))
        VStack(alignment: .leading, spacing: 8) { content(availableBodyHeight) }
            .padding(13)
            .frame(width: min(width, availableWidth))
            .background {
                Rectangle().fill(.regularMaterial)
                    .overlay { Rectangle().fill(backing).opacity(reduceTransparency ? 1 : 0.96) }
                    .accessibilityHidden(true)
            }
            .onAppear(perform: measureScreen)
            .onReceive(Publishers.Merge3(
                NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: owner),
                NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: owner),
                NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification, object: owner)
            )) { _ in measureScreen() }
    }

    private func measureScreen() {
        guard let owner, let visible = owner.screen?.visibleFrame else { return }
        let anchor = min(max(owner.frame.minY + 20, visible.minY), visible.maxY)
        availableWidth = max(150, visible.width - 48)
        availableBodyHeight = min(270, max(50, max(visible.maxY - anchor, anchor - visible.minY) - 140))
    }
}

struct ReviewPopoverScroll<Content: View>: View {
    let cap: CGFloat
    let fitsContent: Bool
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if fitsContent { contentHeight = height }
                }
        }
        .frame(height: fitsContent ? min(cap, contentHeight ?? cap) : cap)
        .scrollBounceBehavior(.basedOnSize)
    }
}
