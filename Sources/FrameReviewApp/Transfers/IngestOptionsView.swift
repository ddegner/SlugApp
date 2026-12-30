import Accessibility
import FrameReviewCore
import SwiftUI

struct IngestSourceRow: Identifiable {
    let id: UUID
    let url: URL
    let scanning: Bool
    let problem: String?
}

/// Fields the form can focus directly, including validation targets.
enum IngestFocus: Hashable {
    case sources, destinations, slug, sequence, folderName, fileNames
}

/// The route and naming share a row above the full-width metadata editor.
struct IngestOptionsView: View {
    private struct SampleRequest: Equatable {
        let options: IngestOptions
        let defaults: CaptionTemplate
        let locations: TemplateLocations
        let gps: ContinuousClock.Instant?
        let capture: PhotoCapture?
        let primary: URL?
        let backup: URL?
        let policy: MetadataWritePolicy
    }

    let workspace: Workspace
    let draft: IngestDraft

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
                        IngestSourcesSection(workspace: workspace, draft: draft, focus: $focus, highlightedField: highlightedField) {
                            proxy.scrollTo(IngestStartField.source($0))
                        }
                        .commandOption(.sources)
                        IngestDestinationSection(workspace: workspace, draft: draft, focus: $focus, highlightedField: highlightedField) {
                            proxy.scrollTo(IngestStartField.destination($0))
                        }
                        .commandOption(.destinations)
                        IngestNamingSection(workspace: workspace, draft: draft, focus: $focus, isExpanded: $namingExpanded,
                                            highlightedField: highlightedField)
                    }
                    Divider()
                    IngestMetadataSection(workspace: workspace, draft: draft, highlightedField: highlightedField)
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
            IngestTabKeyMonitor(navigation: tabNavigation, focus: $focus)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task {
            // Set this once. A persistent defaultFocus pulls focus back from Destinations.
            await Task.yield()
            if draft.ingestStartFeedback == nil, workspace.commandGuide.request?.option.command != .ingest {
                focus = .sources
            }
        }
        .task(id: workspace.commandGuide.request?.id) {
            guard let option = workspace.commandGuide.request?.option, option.command == .ingest else { return }
            if [.ingestFolder, .ingestNames, .ingestSequence].contains(option) {
                namingExpanded = true
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            switch option {
            case .sources: focus = .sources
            case .destinations: focus = .destinations
            case .ingestSlug: focus = .slug
            case .ingestFolder: focus = .folderName
            case .ingestNames: focus = .fileNames
            default: break
            }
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
        SampleRequest(options: draft.ingestOptions, defaults: draft.creatorDetails ?? workspace.ingestCreatorDefaults,
                      locations: draft.ingestLocationOverrides, gps: draft.ingestGPSResult?.startedAt,
                      capture: draft.incomingIngestSources.lazy.compactMap { $0.captures.first }.first,
                      primary: draft.primary?.url, backup: draft.backup?.url, policy: workspace.preferences.metadataWriteMode)
    }

    private func showStartFeedback(_ feedback: IngestStartFeedback, scrollingWith proxy: ScrollViewProxy) async {
        guard !Task.isCancelled else { return }
        highlightRequestID = feedback.id
        defer {
            if highlightRequestID == feedback.id { highlightedField = nil }
        }
        let target: IngestFocus? = switch feedback.field {
        case .sources, .source: .sources
        case .primaryDestination, .backupDestination, .destination: .destinations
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
        let field: IngestStartField = switch feedback.field {
        case .primaryDestination: draft.ingestOptions.primaryPath.map(IngestStartField.destination) ?? .primaryDestination
        case .backupDestination: draft.ingestOptions.backupPath.map(IngestStartField.destination) ?? .backupDestination
        default: feedback.field
        }
        let scroll = { proxy.scrollTo(field) }
        if reduceMotion { scroll() }
        else { withAnimation(.easeInOut(duration: 0.18), scroll) }
        if let target { focus = target }
        if feedback.field == .metadata {
            let layout = workspace.metadataLayout(for: .ingest)
            let form = workspace.ingestMetadataRules(for: draft).form
            let index = layout.shown.firstIndex { field in
                guard form.isApplied(field) else { return false }
                var isolated = form
                for other in form.appliedFields where other != field { isolated.setApplied(false, for: other) }
                return isolated.validationError != nil
            }
            if let index, index >= layout.assignment.count {
                workspace.expandMetadata(true, at: .ingest, in: .contactSheet)
                await Task.yield()
            }
            guard !Task.isCancelled, draft.ingestStartFeedback?.id == feedback.id else { return }
            tabNavigation.focusMetadata(at: index)
        }
        AccessibilityNotification.Announcement(feedback.message).post()

        if reduceMotion {
            highlightedField = field
            try? await Task.sleep(for: .milliseconds(900))
            return
        }
        do {
            for _ in 0..<2 {
                try Task.checkCancellation()
                withAnimation(.easeInOut(duration: 0.1)) { highlightedField = field }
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

struct IngestWarningLabel: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.caption)
        .foregroundStyle(Color.reviewWarning)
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
