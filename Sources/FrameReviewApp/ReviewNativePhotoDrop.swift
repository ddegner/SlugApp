import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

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
final class ReviewPhotoDropContainer: NSView {
    private let anchors = NSHashTable<ReviewPhotoDropAnchor>.weakObjects()
    private weak var highlighted: ReviewPhotoDropAnchor?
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
        guard let anchor = target(at: sender.draggingLocation) else {
            setHighlight(nil)
            return []
        }
        let operation = operation(for: sender, at: anchor)
        setHighlight(operation.isEmpty ? nil : anchor)
        return operation
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { setHighlight(nil) }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let anchor = target(at: sender.draggingLocation) else { return false }
        return !operation(for: sender, at: anchor).isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { setHighlight(nil) }
        guard let anchor = target(at: sender.draggingLocation), let workspace = anchor.workspace else { return false }
        let operation = operation(for: sender, at: anchor)
        guard !operation.isEmpty else { return false }
        return workspace.receiveNativePhotoDrop(sender, into: anchor.destination,
                                                opensFolders: anchor.opensFolders, move: operation == .move)
    }

    private func operation(for sender: any NSDraggingInfo, at anchor: ReviewPhotoDropAnchor) -> NSDragOperation {
        let types = Set(sender.draggingPasteboard.types ?? [])
        let files = types.contains(.fileURL)
        let promises = !types.isDisjoint(with: Self.promiseTypes)
        let images = !types.isDisjoint(with: Self.imageTypes)
        guard (anchor.destination != nil && (files || promises || images)) || (anchor.opensFolders && files) else {
            return []
        }
        if !anchor.opensFolders, files, !promises, NSEvent.modifierFlags.contains(.command),
           sender.draggingSourceOperationMask.contains(.move) {
            return .move
        }
        return sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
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
