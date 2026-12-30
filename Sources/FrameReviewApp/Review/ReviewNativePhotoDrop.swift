import AppKit
import Darwin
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
                .environment(\.appearsActive, environment.appearsActive)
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

enum ReviewFileDrag {
    static func sourceOperations(in context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move, .generic] : [.copy, .generic]
    }

    static func transfer(
        offered: NSDragOperation, modifiers: NSEvent.ModifierFlags, sameVolume: Bool, hasOriginals: Bool
    ) -> (action: FileTransferAction, cursor: NSDragOperation)? {
        let copyRequested = modifiers.contains(.option)
        let moveRequested = modifiers.contains(.command)
        // Finder uses Option-Command for aliases.
        guard !copyRequested || !moveRequested else { return nil }
        if hasOriginals, moveRequested || (sameVolume && !copyRequested) {
            if offered.contains(.move) { return (.move, .move) }
            // Some external file sources advertise a Command move as .generic.
            if moveRequested, offered.contains(.generic) { return (.move, .generic) }
        }
        guard !moveRequested, offered.contains(.copy) else { return nil }
        return (.copy, .copy)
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
        let cursor: NSDragOperation
        let action: FileTransferAction
        let destination: PhotoDropDestination
        let isOpeningTarget: Bool
        let opensFolders: Bool
        var folderDrop: ReviewFolderDrop?
    }
    private var proposal: Proposal?
    private struct Payload {
        let sequence: Int
        let pasteboardChange: Int
        let urls: [URL]
        let sourceParents: Set<String>
        let folderCount: Int
        let sourceDevice: Int32?
        let hasOriginals: Bool
        let canImport: Bool
    }
    private var cachedPayload: Payload?
    private var cachedDestination: (workspace: ObjectIdentifier, destination: PhotoDropDestination)?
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

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        clearDrag()
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        proposal = nil
        guard let anchor = target(at: sender.draggingLocation) else {
            setHighlight(nil)
            return []
        }
        proposal = proposedDrop(for: sender, at: anchor)
        setHighlight(proposal == nil ? nil : anchor)
        return proposal?.cursor ?? []
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        clearDrag()
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        clearDrag()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptedProposal(for: sender) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearDrag() }
        guard let proposal = acceptedProposal(for: sender), let workspace = proposal.anchor.workspace else { return false }
        if let drop = proposal.folderDrop { return workspace.transferDroppedFolders(drop) }
        return workspace.receiveNativePhotoDrop(sender, into: proposal.destination,
                                                opensFolders: proposal.opensFolders, move: proposal.action == .move)
    }

    private func acceptedProposal(for sender: any NSDraggingInfo) -> Proposal? {
        guard let proposal, proposal.sequence == sender.draggingSequenceNumber,
              proposal.pasteboardChange == sender.draggingPasteboard.changeCount,
              sender.draggingSourceOperationMask.contains(proposal.cursor),
              proposal.anchor.destination == proposal.destination.requestedURL,
              proposal.destination.remote?.current != false,
              proposal.destination.lease.flatMap({ FolderScanRootIdentity.identity(at: $0.url) }) == proposal.destination.identity,
              proposal.anchor.opensFolders == proposal.isOpeningTarget,
              target(at: sender.draggingLocation) === proposal.anchor else { return nil }
        return proposal
    }

    private func proposedDrop(for sender: any NSDraggingInfo, at anchor: ReviewPhotoDropAnchor) -> Proposal? {
        let payload = payload(for: sender)
        let offered = sender.draggingSourceOperationMask
        guard let workspace = anchor.workspace else { return nil }
        let destination = dropDestination(at: anchor.destination, workspace: workspace)
        let openingFolders = payload.folderCount > 0 && anchor.opensFolders
        let action: FileTransferAction
        let cursor: NSDragOperation
        var folderDrop: ReviewFolderDrop?
        if destination.remote != nil && !openingFolders {
            guard payload.canImport, payload.folderCount == 0,
                  let transfer = ReviewFileDrag.transfer(offered: offered, modifiers: currentModifierFlags(),
                                                         sameVolume: false, hasOriginals: false) else { return nil }
            (action, cursor) = transfer
        } else if openingFolders {
            guard destination.remote == nil || payload.folderCount == payload.urls.count else { return nil }
            // Dropping a folder on the Contact Sheet opens it. A drop on a folder row transfers files.
            if offered.contains(.copy) { cursor = .copy }
            else if offered.contains(.generic) { cursor = .generic }
            else { return nil }
            action = .copy
        } else {
            guard let folder = destination.lease?.url, destination.identity != nil, payload.canImport else { return nil }
            let sameVolume = payload.sourceDevice != nil && payload.sourceDevice == Self.fileInfo(at: folder)?.device
            guard let transfer = ReviewFileDrag.transfer(offered: offered, modifiers: currentModifierFlags(), sameVolume: sameVolume,
                                                         hasOriginals: payload.hasOriginals) else { return nil }
            (action, cursor) = transfer
            if payload.folderCount > 0 {
                guard payload.hasOriginals, payload.folderCount == payload.urls.count,
                      let drop = self.folderDrop(for: payload.urls, sender: sender, anchor: anchor, action: action) else { return nil }
                folderDrop = drop
            } else if action == .move, payload.sourceParents.count == 1,
                      payload.sourceParents.first == folder.resolvingSymlinksInPath().path {
                return nil
            }
        }
        return Proposal(anchor: anchor, sequence: payload.sequence, pasteboardChange: payload.pasteboardChange, cursor: cursor,
                        action: action, destination: destination,
                        isOpeningTarget: anchor.opensFolders, opensFolders: openingFolders, folderDrop: folderDrop)
    }

    private func dropDestination(at url: URL?, workspace: Workspace) -> PhotoDropDestination {
        let owner = ObjectIdentifier(workspace)
        if let cachedDestination, cachedDestination.workspace == owner, cachedDestination.destination.requestedURL == url {
            return cachedDestination.destination
        }
        let destination = PhotoDropDestination(url, workspace: workspace)
        cachedDestination = (owner, destination)
        return destination
    }

    private func payload(for sender: any NSDraggingInfo) -> Payload {
        let sequence = sender.draggingSequenceNumber
        let change = sender.draggingPasteboard.changeCount
        if let cachedPayload, cachedPayload.sequence == sequence, cachedPayload.pasteboardChange == change { return cachedPayload }
        let types = Set(sender.draggingPasteboard.types ?? [])
        let files = types.contains(.fileURL)
        let promises = !types.isDisjoint(with: Self.promiseTypes)
        let images = !types.isDisjoint(with: Self.imageTypes)
        let urls = files && !promises ? (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []) : []
        var parents = Set<URL>()
        var folderCount = 0
        var sameDevice: Int32?
        for (index, url) in urls.enumerated() {
            let info = Self.fileInfo(at: url)
            if index == 0 { sameDevice = info?.device }
            else if info?.device != sameDevice { sameDevice = nil }
            if info?.isDirectory ?? url.hasDirectoryPath { folderCount += 1 }
            parents.insert(url.deletingLastPathComponent())
        }
        let hasOriginals = !urls.isEmpty && urls.count >= (sender.draggingPasteboard.pasteboardItems?.count ?? 0)
        let payload = Payload(sequence: sequence, pasteboardChange: change, urls: urls,
                              sourceParents: Set(parents.map { $0.resolvingSymlinksInPath().path }), folderCount: folderCount,
                              sourceDevice: sameDevice, hasOriginals: hasOriginals, canImport: files || promises || images)
        cachedPayload = payload
        return payload
    }

    private static func fileInfo(at url: URL) -> (device: Int32, isDirectory: Bool)? {
        var state = stat()
        guard url.isFileURL, stat(url.path, &state) == 0 else { return nil }
        return (state.st_dev, state.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR))
    }

    private func folderDrop(for urls: [URL], sender: any NSDraggingInfo,
                            anchor: ReviewPhotoDropAnchor, action: FileTransferAction) -> ReviewFolderDrop? {
        guard let destination = anchor.destination, let workspace = anchor.workspace,
              workspace.canAcceptFolderTransfer else { return nil }
        if let cached = cachedFolderDrop, cached.sequence == sender.draggingSequenceNumber,
           cached.pasteboardChange == sender.draggingPasteboard.changeCount, cached.destination == destination,
           cached.workspace == ObjectIdentifier(workspace), cached.drop.action == action, cached.drop.transfers.allSatisfy(\.isCurrent) {
            return cached.drop
        }
        cachedFolderDrop = nil
        guard let drop = workspace.previewFolderDrop(urls, into: destination, action: action) else { return nil }
        cachedFolderDrop = (sender.draggingSequenceNumber, sender.draggingPasteboard.changeCount,
                            destination, ObjectIdentifier(workspace), drop)
        return drop
    }

    private func clearDrag() {
        proposal = nil
        cachedPayload = nil
        cachedDestination = nil
        cachedFolderDrop = nil
        setHighlight(nil)
    }

    private func target(at point: NSPoint) -> ReviewPhotoDropAnchor? {
        anchors.allObjects.first { anchor in
            guard anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor,
                  let workspace = anchor.workspace, workspace.canReceiveDrop(at: anchor.destination),
                  anchor.destination != nil || anchor.opensFolders else { return false }
            // AppKit's visible rect can extend past an unclipped view's bounds.
            let dropArea = anchor.bounds.intersection(anchor.visibleRect)
            return dropArea.contains(anchor.convert(point, from: nil))
        }
    }

    private func setHighlight(_ target: ReviewPhotoDropAnchor?) {
        guard highlighted !== target else { return }
        highlighted?.highlight(false)
        highlighted = target
        target?.highlight(true)
    }
}
