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

struct ReviewActivityControl: View {
    let workspace: Workspace
    let window: ReviewWindow
    let pane: ReviewActivityPane
    @FocusState private var isFocused: Bool

    var body: some View {
        let opened = presentation
        control
            .focused($isFocused)
            .popover(isPresented: Binding(
                get: { presentation != nil },
                set: { visible in
                    if !visible, let opened { workspace.dismissActivityDetails(opened) }
                }
            ), arrowEdge: .bottom) {
                if let opened = presentation {
                    details
                        .onExitCommand { workspace.dismissActivityDetails(opened, fromKeyboard: true) }
                        .onDisappear {
                            workspace.restoreActivityFocusAfterClose(opened) { isFocused = true }
                        }
                }
            }
            .onDisappear {
                if let presentation { workspace.dismissActivityDetails(presentation) }
            }
    }

    @ViewBuilder
    private var control: some View {
        switch pane {
        case .progress:
            ReviewProgressControl(workspace: workspace, showDetails: toggle)
        case .issues:
            ReviewIssueControl(activity: workspace.reviewActivity, showDetails: toggle)
        }
    }

    @ViewBuilder
    private var details: some View {
        switch pane {
        case .progress:
            ReviewProgressPopover(workspace: workspace, window: window, openLog: openLog)
        case .issues:
            ReviewIssuesPopover(workspace: workspace, window: window, openLog: openLog)
        }
    }

    private var presentation: ReviewActivityPresentation? {
        guard let current = workspace.activityPresentation, current.window == window, current.pane == pane else { return nil }
        return current
    }

    private func toggle() {
        if let opened = presentation {
            workspace.dismissActivityDetails(opened)
        } else {
            workspace.presentActivityDetails(in: window, pane: pane, returnsToAnchor: isFocused)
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
        let first = workspace.footerProgress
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
        let active = statuses.filter { $0.phase.active && !$0.isQueued }
        let queued = statuses.filter(\.isQueued)
        let first = active.first { $0.workflow == .ingest } ?? active.first
        let stopped = workspace.transferWorkflow.stoppedIngest ?? statuses.first {
            $0.phase == .stopped && $0.workflow != .ingest && $0.workflow != .autoIngest && $0.id == workspace.currentJobSummary?.id
        }
        let additional = active.filter { $0.id != first?.id }
        let focused = workspace.focusedMetadataActivity(in: window)

        ReviewPopoverSurface(owner: workspace.reviewWindow(for: window), width: 374) { cap in
            if let main = first ?? stopped {
                jobRow(main)
            } else if focused == nil && queued.isEmpty {
                Text("No activity").font(.callout).foregroundStyle(.secondary)
            }
            if !queued.isEmpty || !additional.isEmpty || (first != nil && stopped != nil) || focused != nil {
                if first != nil || stopped != nil { Divider() }
                ReviewPopoverScroll(cap: cap, fitsContent: true) {
                    VStack(alignment: .leading, spacing: 9) {
                        if let stopped, first != nil { jobRow(stopped) }
                        ForEach(additional) { jobRow($0) }
                        if !queued.isEmpty {
                            Text("Queued").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(queued) { status in
                                HStack {
                                    Text(status.workflow.rawValue)
                                    Spacer()
                                    Text(status.message ?? "").foregroundStyle(.secondary)
                                }.font(.callout)
                            }
                        }
                        if let focused {
                            Text(focused)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            Button("Open Log") { openLog(nil) }.buttonStyle(.link)
        }
    }

    private func jobRow(_ status: JobStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(status.phase.active && status.workflow == .ingest ? "Ingest" : status.headline)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if status.canStop || status.phase == .stopping {
                    Button("Stop") { workspace.stopJob(status) }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(!status.canStop || status.phase == .stopping)
                        .help(status.stopLabel + ". Published changes are kept.")
                        .accessibilityLabel(status.stopLabel)
                        .accessibilityIdentifier("reviewFooterStopJob")
                } else if status.phase == .stopped {
                    if status.id == workspace.transferWorkflow.stoppedIngest?.id {
                        Button("Continue") { workspace.continueIngest(status.id) }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .disabled(!workspace.canContinueIngest)
                            .help("Check the original files and continue with the same names, settings and destinations.")
                            .accessibilityLabel("Continue Ingest")
                            .accessibilityIdentifier("reviewFooterContinueIngest")
                    }
                    ReviewActivityIcon(glyph: "book", label: "Open " + status.actionName + " Log",
                                       help: "Show the completed and remaining work") { openLog(status.id) }
                }
            }
            if status.phase == .running, let primary = status.primary {
                destinationRow(primary, path: status.destination, fallback: "Primary")
                if let backup = status.backup {
                    destinationRow(backup, path: status.backupDestination, fallback: "Backup")
                }
            } else {
                if status.phase.active {
                    ReviewActivityBar(status: status, height: 6).accessibilityHidden(true)
                }
                if let line = statusLine(status) {
                    Text(line).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(2).help(status.message ?? line)
                        .accessibilityIdentifier("reviewFooterProgressStatus")
                }
            }
        }
    }

    private func destinationRow(_ count: JobStatus.Count, path: String?, fallback: String) -> some View {
        let name = path.map { path in
            let components = URL(fileURLWithPath: path).pathComponents
            if components.count > 2 && components[1] == "Volumes" { return components[2] }
            return components.last ?? fallback
        } ?? fallback
        return VStack(spacing: 4) {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle).help(path ?? fallback)
                Spacer()
                Text("\(count.completed) of \(count.total) \(count.total == 1 ? "file" : "files") done")
                    .monospacedDigit().fixedSize(horizontal: true, vertical: false)
            }.font(.callout).accessibilityElement(children: .combine)
            ProgressView(value: Double(count.completed), total: Double(count.total))
                .progressViewStyle(.linear).accessibilityHidden(true)
        }
        .accessibilityIdentifier("reviewFooterProgressStatus")
    }

    private func statusLine(_ status: JobStatus) -> String? {
        if status.id == workspace.transferWorkflow.stoppedIngest?.id, let message = status.message { return message }
        if status.phase == .stopped, let job = workspace.currentJob, job.id == status.id {
            return job.resultCounts
        }
        if status.phase == .stopping { return status.workflow == .ingest ? "Stopping ingest…" : "Stopping…" }
        if status.phase == .preparing { return status.progressLabel ?? status.titleOverride ?? status.phase.title }
        return status.progressLabel ?? status.message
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
