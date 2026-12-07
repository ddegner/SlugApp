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

/// The controls Tab moves between, in window order.
enum IngestFocus: Hashable {
    case sources, slug, sequence, folderName, fileNames, city, state, country
}

/// The Ingest window: Sources, Destination, Naming, then Metadata.
struct IngestOptionsView: View {
    let workspace: Workspace
    let draft: TransferDraft

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: IngestFocus?
    @State private var namingExpanded = false
    @State private var viewportHeight: CGFloat = 0
    @State private var highlightedField: IngestStartField?
    @State private var highlightRequestID: UUID?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    IngestSourcesSection(workspace: workspace, draft: draft, focus: $focus, highlightedField: highlightedField)
                    IngestDestinationSection(workspace: workspace, draft: draft, highlightedField: highlightedField)
                    IngestNamingSection(workspace: workspace, draft: draft, focus: $focus, isExpanded: $namingExpanded,
                                        highlightedField: highlightedField)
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
        .defaultFocus($focus, initialFocus)
        .task {
            // The Ingest window can open with Cancel focused; start where the photographer begins.
            await Task.yield()
            if focus == nil { focus = initialFocus }
        }
    }

    /// Start on the source list until a source is checked, then on the first name field.
    private var initialFocus: IngestFocus? {
        let options = draft.ingestOptions
        if draft.ingestSources.isEmpty { return .sources }
        if options.usesSlug { return .slug }
        return options.usesFilenameSequence ? .sequence : nil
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
            VStack(spacing: 0) {
                destinationRow(path: draft.primary?.url.path, savedPath: draft.ingestOptions.primaryPath,
                               backup: false, hasBackup: hasBackup)
                    .ingestStartTarget(.primaryDestination, highlighted: highlightedField)
                if hasBackup {
                    Divider()
                    destinationRow(path: draft.backup?.url.path, savedPath: draft.ingestOptions.backupPath,
                                   backup: true, hasBackup: hasBackup)
                        .ingestStartTarget(.backupDestination, highlighted: highlightedField)
                }
            }
            .ingestBox(colorScheme)
        }
    }

    private func destinationRow(path: String?, savedPath: String?, backup: Bool, hasBackup: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            destination(path: path, savedPath: savedPath, backup: backup, hasBackup: hasBackup)
            if let warning = draft.ingestDestinationWarning,
               warning.field == (backup ? .backupDestination : .primaryDestination) {
                IngestWarningLabel(message: warning.message)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 5)
            }
        }
    }

    private func destination(path: String?, savedPath: String?, backup: Bool, hasBackup: Bool) -> some View {
        let role = backup ? "Backup" : "Primary"
        let displayedPath = path ?? savedPath
        let needsReconnect = path == nil && savedPath != nil
        let action = needsReconnect ? "Reconnect…" : path != nil ? "Change…" : "Choose Folder…"
        let destination = backup ? "Backup Destination" : "Ingest Destination"
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .frame(width: 17)
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .accessibilityHidden(true)
            if let displayedPath {
                Text(verbatim: (displayedPath as NSString).lastPathComponent)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(verbatim: (displayedPath as NSString).deletingLastPathComponent)
                    .font(.caption)
                    .foregroundStyle(needsReconnect ? AnyShapeStyle(.orange) : AnyShapeStyle(ReviewTheme.secondaryText(in: colorScheme)))
                    .lineLimit(1)
                    .truncationMode(.head)
            } else {
                Text("No folder selected")
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
            Spacer(minLength: 4)
            if hasBackup {
                Text(role)
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                    .fixedSize()
            }
            Button(action) { workspace.chooseDestination(draft, backup: backup) }
                .fixedSize()
                .accessibilityLabel("\(action) \(destination)")
            if hasBackup, displayedPath != nil {
                PaneIconButton(title: "Remove \(role) Destination", symbol: "minus.circle") {
                    workspace.removeIngestDestination(backup: backup, from: draft)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .help(displayedPath ?? "")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(displayedPath.map { "\(destination), \($0)" } ?? destination)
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

    func ingestBox(_ colorScheme: ColorScheme) -> some View {
        clipShape(.rect(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(ReviewTheme.background(ReviewTheme.divider, in: colorScheme, light: Color.primary.opacity(0.12)))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}
