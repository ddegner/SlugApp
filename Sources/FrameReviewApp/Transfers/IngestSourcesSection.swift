import AppKit
import FrameReviewCore
import SwiftUI

/// Cards first, then drives and folders. The list is one Tab stop: arrow keys move and Space checks.
struct IngestSourcesSection: View {
    let workspace: Workspace
    let draft: IngestDraft
    var focus: FocusState<IngestFocus?>.Binding
    let highlightedField: IngestStartField?
    let revealChoice: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var cursorID: Choice.ID?

    private struct Choice: Identifiable {
        let url: URL
        let name: String
        let symbol: String
        let kind: String
        let isVolume: Bool

        var id: String { url.path }
    }

    private var choices: [Choice] {
        let volumes = draft.ingestMountedVolumes
        let volumePaths = Set(volumes.map(\.url.path))
        return volumes.map {
            Choice(url: $0.url, name: $0.name, symbol: $0.kind.symbol, kind: $0.kind.label, isVolume: true)
        } + draft.ingestFolderChoices.map(\.url).filter { !volumePaths.contains($0.path) }.map {
            Choice(url: $0, name: $0.lastPathComponent, symbol: "folder", kind: "Folder", isVolume: false)
        }
    }

    var body: some View {
        let choices = choices
        let selected = Dictionary(draft.ingestSources.map { ($0.lease.url.path, $0.row) }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 6) {
            IngestChoiceList(section: .sources, focus: focus, choices: choices, cursorID: $cursorID,
                             highlightedField: highlightedField, revealChoice: revealChoice,
                             add: { workspace.chooseIngestFolders(draft) }, toggle: toggle) { choice, isCursor, toggle in
                let source = selected[choice.id]
                IngestChoiceRow(path: choice.id, name: choice.name, symbol: choice.symbol, detail: choice.kind,
                                checked: source != nil, isCursor: isCursor, toggle: toggle) {
                    if let source, source.scanning {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Reading \(choice.name)")
                    } else if let source, source.problem != nil {
                        Button("Retry", systemImage: "arrow.clockwise") { workspace.rescanIngestSource(source.id, in: draft) }
                            .labelStyle(.iconOnly)
                            .focusable(true)
                            .help("Read \(choice.name) again")
                    }
                } feedback: {
                    if let problem = source?.problem {
                        Text(verbatim: problem).font(.caption).foregroundStyle(Color.reviewWarning)
                    }
                }
                .contextMenu {
                    if let source {
                        Button("Read Folder Again") { workspace.rescanIngestSource(source.id, in: draft) }
                            .disabled(source.scanning)
                    }
                }
            }
            if draft.ingestCardsNeedAccess {
                HStack(spacing: 8) {
                    Text("Allow access once to read every card you connect.")
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("Allow…") { workspace.allowAccessToAllCards(draft) }
                        .fixedSize()
                        .accessibilityLabel("Allow Access to All Cards")
                        .help("Choose the Volumes folder once. Cards you connect later open without asking.")
                }
                .font(.callout)
            }
        }
    }

    private func toggle(_ choice: Choice) {
        if let source = draft.ingestSources.first(where: { $0.lease.url.path == choice.id }) {
            workspace.removeIngestSource(source.id, in: draft)
        } else if choice.isVolume {
            workspace.chooseIngestFolders(draft, startingAt: choice.url)
        } else {
            workspace.selectIngestFolder(choice.url, in: draft)
        }
    }
}
