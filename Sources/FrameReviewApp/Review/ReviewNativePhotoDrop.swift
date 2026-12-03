import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

/// Supplies the existing file-promise receiver to an otherwise SwiftUI-owned window.
struct ReviewPhotoDropHost<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    func makeNSView(context: Context) -> Host {
        makeHost(environment: context.environment)
    }

    func makeHost(environment: EnvironmentValues = .init()) -> Host {
        Host(content: HostedContent(content: content, environment: environment))
    }

    func updateNSView(_ view: Host, context: Context) {
        view.host.rootView = HostedContent(content: content, environment: context.environment)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Host, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    struct HostedContent: View {
        let content: Content
        let environment: EnvironmentValues
        var body: some View {
            content
                .environment(\.colorScheme, environment.colorScheme)
                .environment(\.displayScale, environment.displayScale)
                .environment(\.isEnabled, environment.isEnabled)
                .environment(\.locale, environment.locale)
                .environment(\.reviewFocusCoordinator, environment.reviewFocusCoordinator)
                .environment(\.reviewPaneIsVisible, environment.reviewPaneIsVisible)
                .environment(\.reviewSplitIsResizing, environment.reviewSplitIsResizing)
                .defaultAppStorage(environment.reviewDefaults ?? .standard)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    final class Host: ReviewPhotoDropContainer {
        let host: NSHostingView<HostedContent>
        init(content: HostedContent) {
            host = NSHostingView(rootView: content)
            super.init(frame: .zero)
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }
    }
}

extension EnvironmentValues {
    @Entry var reviewDefaults: UserDefaults?
}

extension View {
    func reviewPhotoDrop(workspace: Workspace, into destination: URL?, opensFolders: Bool = false) -> some View {
        overlay {
            ReviewPhotoDropTarget(workspace: workspace, destination: destination, opensFolders: opensFolders)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct ReviewPhotoDropTarget: NSViewRepresentable {
    let workspace: Workspace
    let destination: URL?
    let opensFolders: Bool

    func makeNSView(context: Context) -> ReviewPhotoDropAnchor { ReviewPhotoDropAnchor() }

    func updateNSView(_ view: ReviewPhotoDropAnchor, context: Context) {
        view.workspace = context.environment.isEnabled ? workspace : nil
        view.destination = destination
        view.opensFolders = opensFolders
    }
}

@MainActor
private final class ReviewPhotoDropAnchor: NSView {
    weak var workspace: Workspace?
    var destination: URL?
    var opensFolders = false
    private weak var receiver: ReviewPhotoDropContainer?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        receiver?.remove(self)
        receiver = nil
        guard window != nil else { return }

        var ancestor = superview
        while let view = ancestor {
            if let container = view as? ReviewPhotoDropContainer {
                receiver = container
                container.add(self)
                return
            }
            ancestor = view.superview
        }
    }

    func highlight(_ active: Bool) {
        if active, !wantsLayer { wantsLayer = true }
        layer?.borderWidth = active ? 2 : 0
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.cornerRadius = 5
    }
}

/// The pane is an AppKit drag destination while its hosted SwiftUI views retain ordinary mouse handling.
@MainActor
class ReviewPhotoDropContainer: NSView {
    private let anchors = NSHashTable<ReviewPhotoDropAnchor>.weakObjects()
    private weak var highlighted: ReviewPhotoDropAnchor?
    private struct Proposal {
        let anchor: ReviewPhotoDropAnchor
        let sequence: Int
        let pasteboardChange: Int
        let operation: NSDragOperation
        let destination: URL?
        let isOpeningTarget: Bool
        let opensFolders: Bool
        var folderDrop: ReviewFolderDrop?
    }
    private var proposal: Proposal?
    private var cachedFolderDrop: (sequence: Int, pasteboardChange: Int, destination: URL,
                                   workspace: ObjectIdentifier, drop: ReviewFolderDrop)?
    var currentModifierFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    private static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    private static let imageTypes = Set(NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) })

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL] + Self.promiseTypes + Array(Self.imageTypes))
    }

    required init?(coder: NSCoder) { nil }

    fileprivate func add(_ anchor: ReviewPhotoDropAnchor) { anchors.add(anchor) }

    fileprivate func remove(_ anchor: ReviewPhotoDropAnchor) {
        if highlighted === anchor { setHighlight(nil) }
        anchors.remove(anchor)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        proposal = nil
        guard let anchor = target(at: sender.draggingLocation) else {
            setHighlight(nil)
            return []
        }
        proposal = proposedDrop(for: sender, at: anchor)
        setHighlight(proposal == nil ? nil : anchor)
        return proposal?.operation ?? []
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        proposal = nil
        cachedFolderDrop = nil
        setHighlight(nil)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        proposal = nil
        cachedFolderDrop = nil
        setHighlight(nil)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptedProposal(for: sender) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            proposal = nil
            cachedFolderDrop = nil
            setHighlight(nil)
        }
        guard let proposal = acceptedProposal(for: sender), let workspace = proposal.anchor.workspace else { return false }
        if let drop = proposal.folderDrop { return workspace.moveDroppedFolders(drop) }
        let anchor = proposal.anchor
        return workspace.receiveNativePhotoDrop(sender, into: anchor.destination,
                                                opensFolders: proposal.opensFolders, move: proposal.operation == .move)
    }

    private func acceptedProposal(for sender: any NSDraggingInfo) -> Proposal? {
        guard let proposal, proposal.sequence == sender.draggingSequenceNumber,
              proposal.pasteboardChange == sender.draggingPasteboard.changeCount,
              sender.draggingSourceOperationMask.contains(proposal.operation),
              proposal.anchor.destination == proposal.destination,
              proposal.anchor.opensFolders == proposal.isOpeningTarget,
              target(at: sender.draggingLocation) === proposal.anchor else { return nil }
        return proposal
    }

    private func proposedDrop(for sender: any NSDraggingInfo, at anchor: ReviewPhotoDropAnchor) -> Proposal? {
        let types = Set(sender.draggingPasteboard.types ?? [])
        let files = types.contains(.fileURL)
        let promises = !types.isDisjoint(with: Self.promiseTypes)
        let images = !types.isDisjoint(with: Self.imageTypes)
        guard (anchor.destination != nil && (files || promises || images)) || (anchor.opensFolders && files) else {
            return nil
        }
        let mask = sender.draggingSourceOperationMask
        let command = currentModifierFlags().contains(.command)
        let urls = files && !promises ? (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []) : []
        let containsFolder = urls.contains {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        var operation: NSDragOperation = []
        var folderDrop: ReviewFolderDrop?
        if containsFolder, command, !anchor.opensFolders {
            guard mask.contains(.move) || mask.contains(.generic),
                  let drop = self.folderDrop(for: urls, sender: sender, anchor: anchor) else { return nil }
            folderDrop = drop
            // AppKit can filter an external source's Command mask to .generic.
            operation = mask.contains(.move) ? .move : .generic
        } else if !containsFolder, !anchor.opensFolders, files, !promises, command, mask.contains(.move) {
            operation = .move
        } else if mask.contains(.copy) {
            operation = .copy
        } else if containsFolder, mask.contains(.generic) {
            operation = .generic
        }
        guard !operation.isEmpty else { return nil }
        return Proposal(anchor: anchor, sequence: sender.draggingSequenceNumber,
                        pasteboardChange: sender.draggingPasteboard.changeCount, operation: operation,
                        destination: anchor.destination, isOpeningTarget: anchor.opensFolders,
                        opensFolders: anchor.opensFolders || (containsFolder && folderDrop == nil), folderDrop: folderDrop)
    }

    private func folderDrop(for urls: [URL], sender: any NSDraggingInfo,
                            anchor: ReviewPhotoDropAnchor) -> ReviewFolderDrop? {
        guard let destination = anchor.destination, let workspace = anchor.workspace,
              workspace.canAcceptFolderMove else { return nil }
        if let cached = cachedFolderDrop, cached.sequence == sender.draggingSequenceNumber,
           cached.pasteboardChange == sender.draggingPasteboard.changeCount, cached.destination == destination,
           cached.workspace == ObjectIdentifier(workspace), cached.drop.moves.allSatisfy(\.isCurrent),
           workspace.folderMoveBlock(cached.drop.moves) == nil {
            return cached.drop
        }
        cachedFolderDrop = nil
        guard let drop = workspace.previewFolderDrop(urls, into: destination) else { return nil }
        cachedFolderDrop = (sender.draggingSequenceNumber, sender.draggingPasteboard.changeCount,
                            destination, ObjectIdentifier(workspace), drop)
        return drop
    }

    private func target(at point: NSPoint) -> ReviewPhotoDropAnchor? {
        anchors.allObjects.first { anchor in
            guard anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor,
                  let workspace = anchor.workspace, workspace.canAcceptPhotoDrop,
                  anchor.destination != nil || anchor.opensFolders else { return false }
            return anchor.visibleRect.contains(anchor.convert(point, from: nil))
        }
    }

    private func setHighlight(_ target: ReviewPhotoDropAnchor?) {
        guard highlighted !== target else { return }
        highlighted?.highlight(false)
        highlighted = target
        target?.highlight(true)
    }
}
