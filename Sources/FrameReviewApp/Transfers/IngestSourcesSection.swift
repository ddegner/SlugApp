import AppKit
import FrameReviewCore
import SwiftUI

/// Cards first, then drives and folders. The list is one Tab stop: arrow keys move and Space checks.
struct IngestSourcesSection: View {
    let workspace: Workspace
    let draft: TransferDraft
    var focus: FocusState<IngestFocus?>.Binding
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme
    @State private var cursor = 0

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
        let cursor = min(cursor, max(choices.count - 1, 0))
        let listFocused = focus.wrappedValue == .sources
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                IngestHeading("Source")
                Spacer()
                if choices.isEmpty {
                    IngestAddFolderButton { workspace.chooseIngestFolders(draft) }
                        .frame(width: PaneIconButton.size, height: PaneIconButton.size)
                        .focused(focus, equals: .sources)
                } else {
                    PaneIconButton(title: "Add Folder…", symbol: "plus") {
                        workspace.chooseIngestFolders(draft)
                    }
                }
            }
            .ingestStartTarget(.sources, highlighted: highlightedField)
            if choices.isEmpty {
                Text("Connect a card or add a folder.")
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                        sourceRow(choice, source: selected[choice.url.path], index: index,
                                  isCursor: listFocused && index == cursor)
                            .ingestStartTarget(.source(choice.url.path), highlighted: highlightedField)
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused(focus, equals: .sources)
                .onKeyPress(.upArrow) { move(by: -1, count: choices.count) }
                .onKeyPress(.downArrow) { move(by: 1, count: choices.count) }
                .onKeyPress(.space) {
                    guard choices.indices.contains(cursor) else { return .ignored }
                    toggle(choices[cursor], source: selected[choices[cursor].url.path])
                    return .handled
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Ingest sources")
                .accessibilityHint("Use the arrow keys to move and Space to check a source.")
                .ingestTabStop(.source, includesTextEditors: false)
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

    private func move(by offset: Int, count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        cursor = min(max(min(cursor, count - 1) + offset, 0), count - 1)
        return .handled
    }

    private func toggle(_ choice: Choice, source: IngestSourceRow?) {
        if let source {
            workspace.removeIngestSource(source.id, in: draft)
        } else if choice.isVolume {
            workspace.chooseIngestFolders(draft, startingAt: choice.url)
        } else {
            workspace.selectIngestFolder(choice.url, in: draft)
        }
    }

    private func sourceRow(_ choice: Choice, source: IngestSourceRow?, index: Int, isCursor: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { source != nil }, set: { checked in
                    cursor = index
                    if checked != (source != nil) { toggle(choice, source: source) }
                })) {
                    HStack(spacing: 6) {
                        Image(systemName: choice.symbol)
                            .frame(width: 17)
                            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                            .accessibilityHidden(true)
                        Text(verbatim: choice.name)
                            .fontWeight(source != nil ? .semibold : .regular)
                            .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: source != nil))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        Text(choice.kind)
                            .font(.caption)
                            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                            .fixedSize()
                    }
                }
                .toggleStyle(.checkbox)
                .tint(Color(nsColor: .systemGray))
                .focusable(false)
                .accessibilityLabel("\(choice.name), \(choice.kind)")
                .help(choice.url.path)
                if let source, source.scanning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Reading \(choice.name)")
                } else if let source, source.problem != nil {
                    Button("Retry", systemImage: "arrow.clockwise") { workspace.rescanIngestSource(source.id, in: draft) }
                        .labelStyle(.iconOnly)
                        .focusable(false)
                        .help("Read \(choice.name) again")
                }
            }
            .buttonStyle(.borderless)
            if let problem = source?.problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background {
            if source != nil {
                RoundedRectangle(cornerRadius: 6).fill(
                    ReviewTheme.background(ReviewTheme.selectedTile, in: colorScheme, light: Color.primary.opacity(0.045))
                )
            }
        }
        .overlay {
            if isCursor {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contextMenu {
            if let source {
                Button("Read Folder Again") { workspace.rescanIngestSource(source.id, in: draft) }
                    .disabled(source.scanning)
            }
        }
    }
}

/// With an empty list, the Add Folder button itself is the Source tab stop.
private struct IngestAddFolderButton: NSViewRepresentable {
    let addFolder: () -> Void
    @Environment(\.ingestTabNavigation) private var navigation

    func makeNSView(context: Context) -> FolderButton {
        let button = FolderButton(frame: .zero)
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.setAccessibilityLabel("Add Folder…")
        button.toolTip = "Add Folder…"
        button.target = button
        button.action = #selector(FolderButton.choose)
        return button
    }

    func updateNSView(_ button: FolderButton, context: Context) {
        button.addFolder = addFolder
        button.navigation = navigation
        navigation?.attach(button, owner: button.id, order: [IngestTabSection.source.rawValue])
    }

    static func dismantleNSView(_ button: FolderButton, coordinator: ()) {
        button.navigation?.remove(button.id)
    }

    final class FolderButton: NSButton {
        let id = UUID()
        weak var navigation: IngestTabNavigation?
        var addFolder: (() -> Void)?

        override var acceptsFirstResponder: Bool { isEnabled }

        @objc func choose() { addFolder?() }
    }
}
