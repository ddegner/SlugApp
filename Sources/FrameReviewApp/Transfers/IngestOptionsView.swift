import Accessibility
import FrameReviewCore
import SwiftUI

struct IngestSourceRow: Identifiable {
    let id: UUID
    let url: URL
    let scanning: Bool
    let problem: String?
}

struct IngestMountedVolume: Identifiable {
    let url: URL
    let name: String
    let kind: IngestMountedVolumeKind

    var id: URL { url }
}

/// Fields the form can focus directly, including validation targets.
enum IngestFocus: Hashable {
    case sources, slug, sequence, folderName, fileNames, city, state, country
}

/// The route and naming share a row above the full-width metadata editor.
struct IngestOptionsView: View {
    private struct SampleRequest: Equatable {
        let options: IngestOptions
        let defaults: CaptionTemplate
        let locations: IngestLocationOverrides
        let gps: ContinuousClock.Instant?
        let capture: PhotoCapture?
        let primary: URL?
        let backup: URL?
        let policy: MetadataWritePolicy
    }

    let workspace: Workspace
    let draft: TransferDraft

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: IngestFocus?
    @State private var tabNavigation = IngestTabNavigation()
    @State private var namingExpanded = false
    @State private var viewportHeight: CGFloat = 0
    @State private var highlightedField: IngestStartField?
    @State private var highlightRequestID: UUID?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    IngestRouteLayout {
                        IngestSourcesSection(workspace: workspace, draft: draft, focus: $focus, highlightedField: highlightedField)
                        IngestDestinationSection(workspace: workspace, draft: draft, highlightedField: highlightedField)
                        IngestNamingSection(workspace: workspace, draft: draft, focus: $focus, isExpanded: $namingExpanded,
                                            highlightedField: highlightedField)
                    }
                    Divider()
                    IngestMetadataSection(workspace: workspace, draft: draft, focus: $focus, highlightedField: highlightedField)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    Task { @MainActor in
                        guard viewportHeight > 0 else { return }
                        workspace.fitIngestWindow(for: draft, overflow: height - viewportHeight)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { viewportHeight = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .contentMargins(.horizontal, 6, for: .scrollContent)
            .padding(.horizontal, -6)
            .task(id: draft.ingestStartFeedback?.id) {
                guard let feedback = draft.ingestStartFeedback else { return }
                await showStartFeedback(feedback, scrollingWith: proxy)
            }
        }
        .environment(\.ingestTabNavigation, tabNavigation)
        .background {
            IngestTabKeyMonitor(navigation: tabNavigation, fromNamingOption: isEditingNamingOption)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .defaultFocus($focus, .sources)
        .task {
            await Task.yield()
            if focus == nil { focus = .sources }
        }
        .task(id: sampleRequest) {
            draft.ingestSample = nil
            do {
                try await Task.sleep(for: .milliseconds(170))
                let sample = try await workspace.previewIngestSample(draft)
                try Task.checkCancellation()
                draft.ingestSample = sample
            } catch {
                // An incomplete setup can still use the naming placeholders; Start reports planning errors.
            }
        }
    }

    private var sampleRequest: SampleRequest {
        SampleRequest(options: draft.ingestOptions, defaults: workspace.ingestCreatorDefaults,
                      locations: draft.ingestLocationOverrides, gps: draft.ingestGPSResult?.startedAt,
                      capture: draft.incomingIngestSources.lazy.compactMap { $0.captures.first }.first,
                      primary: draft.primary?.url, backup: draft.backup?.url, policy: workspace.preferences.metadataWriteMode)
    }

    private var isEditingNamingOption: Bool {
        focus == .sequence || focus == .folderName || focus == .fileNames
    }

    private func showStartFeedback(_ feedback: IngestStartFeedback, scrollingWith proxy: ScrollViewProxy) async {
        guard !Task.isCancelled else { return }
        highlightRequestID = feedback.id
        defer {
            if highlightRequestID == feedback.id { highlightedField = nil }
        }
        let target: IngestFocus? = switch feedback.field {
        case .sources, .source: .sources
        case .slug: .slug
        case .sequence: .sequence
        case .folderName: .folderName
        case .fileNames: .fileNames
        default: nil
        }
        if target == .folderName || target == .fileNames, !namingExpanded {
            namingExpanded = true
            // Let the naming fields appear before scrolling to them.
            await Task.yield()
        }
        if feedback.field == .sequence, draft.ingestOptions.resetsSequenceDaily, !namingExpanded {
            namingExpanded = true
            await Task.yield()
        }
        let scroll = { proxy.scrollTo(feedback.field) }
        if reduceMotion { scroll() }
        else { withAnimation(.easeInOut(duration: 0.18), scroll) }
        if let target { focus = target }
        AccessibilityNotification.Announcement(feedback.message).post()

        if reduceMotion {
            highlightedField = feedback.field
            try? await Task.sleep(for: .milliseconds(900))
            return
        }
        do {
            for _ in 0..<2 {
                try Task.checkCancellation()
                withAnimation(.easeInOut(duration: 0.1)) { highlightedField = feedback.field }
                try await Task.sleep(for: .milliseconds(260))
                withAnimation(.easeInOut(duration: 0.1)) { highlightedField = nil }
                try await Task.sleep(for: .milliseconds(140))
            }
        } catch {
            // A new Start press or updated draft replaces this pulse.
        }
    }
}

private struct IngestRouteLayout: Layout {
    private let gap: CGFloat = 20

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? ((subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0)
            * CGFloat(subviews.count) + spacing(for: subviews.count))
        let columnProposal = ProposedViewSize(width: columnWidth(in: width, count: subviews.count), height: nil)
        let height = subviews.map { view in
            view.sizeThatFits(columnProposal).height
        }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = columnWidth(in: bounds.width, count: subviews.count)
        let columnProposal = ProposedViewSize(width: width, height: nil)
        var x = bounds.minX
        for view in subviews {
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: columnProposal)
            x += width + gap
        }
    }

    private func columnWidth(in width: CGFloat, count: Int) -> CGFloat {
        max(0, width - spacing(for: count)) / CGFloat(max(1, count))
    }

    private func spacing(for count: Int) -> CGFloat {
        gap * CGFloat(max(0, count - 1))
    }
}

struct IngestDestinationSection: View {
    let workspace: Workspace
    let draft: TransferDraft
    let highlightedField: IngestStartField?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let hasBackup = draft.backup != nil || draft.ingestOptions.backupPath != nil
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                IngestHeading(hasBackup ? "Destinations" : "Destination")
                Spacer()
                if !hasBackup {
                    PaneIconButton(title: "Add Backup Destination", symbol: "plus") {
                        workspace.chooseDestination(draft, backup: true)
                    }
                }
            }
            VStack(spacing: 6) {
                destinationRow(path: draft.primary?.url.path, savedPath: draft.ingestOptions.primaryPath,
                               backup: false, hasBackup: hasBackup)
                    .ingestStartTarget(.primaryDestination, highlighted: highlightedField)
                if hasBackup {
                    destinationRow(path: draft.backup?.url.path, savedPath: draft.ingestOptions.backupPath,
                                   backup: true, hasBackup: hasBackup)
                        .ingestStartTarget(.backupDestination, highlighted: highlightedField)
                }
            }
        }
    }

    private func destinationRow(path: String?, savedPath: String?, backup: Bool, hasBackup: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            destination(path: path, savedPath: savedPath, backup: backup, hasBackup: hasBackup)
            if let warning = draft.ingestDestinationWarning,
               warning.field == (backup ? .backupDestination : .primaryDestination) {
                IngestWarningLabel(message: warning.message)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReviewTheme.background(ReviewTheme.selectedTile, in: colorScheme, light: Color.primary.opacity(0.045)),
                    in: .rect(cornerRadius: 6))
    }

    private func destination(path: String?, savedPath: String?, backup: Bool, hasBackup: Bool) -> some View {
        let role = backup ? "Backup" : "Primary"
        let displayedPath = path ?? savedPath
        let needsReconnect = path == nil && savedPath != nil
        let destination = backup ? "Backup Destination" : "Ingest Destination"
        let chooseDestination = { workspace.chooseDestination(draft, backup: backup) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                if hasBackup {
                    Text(role)
                        .font(.caption)
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                        .fixedSize()
                        .frame(minHeight: PaneIconButton.size)
                    Spacer(minLength: 0)
                } else if let displayedPath {
                    folderSummary(displayedPath, needsReconnect: needsReconnect)
                }
                if hasBackup, displayedPath != nil {
                    PaneIconButton(title: "Remove \(role) Destination", symbol: "minus.circle") {
                        workspace.removeIngestDestination(backup: backup, from: draft)
                    }
                }
                if path != nil {
                    InspectorEditButton(title: "Change \(destination)", action: chooseDestination)
                } else {
                    let action = needsReconnect ? "Reconnect…" : "Choose Folder…"
                    Button(action, action: chooseDestination)
                        .fixedSize()
                        .frame(minHeight: PaneIconButton.size)
                        .accessibilityLabel("\(action) \(destination)")
                }
            }
            if hasBackup, let displayedPath {
                folderSummary(displayedPath, needsReconnect: needsReconnect)
            }
        }
        .help(displayedPath ?? "")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(displayedPath.map { "\(destination), \($0)" } ?? destination)
    }

    private func folderSummary(_ path: String, needsReconnect: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: (path as NSString).lastPathComponent)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: (path as NSString).deletingLastPathComponent)
                    .font(.caption)
                    .foregroundStyle(needsReconnect ? .orange : ReviewTheme.secondaryText(in: colorScheme))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct IngestWarningLabel: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.caption)
        .foregroundStyle(.orange)
    }
}

struct IngestHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.headline)
            .frame(minHeight: PaneIconButton.size, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Mark a control Start can point at when something needs attention.
    func ingestStartTarget(_ field: IngestStartField, highlighted: IngestStartField?) -> some View {
        overlay {
            if highlighted == field {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.orange, lineWidth: 2)
                    .padding(-2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .id(field)
    }
}
