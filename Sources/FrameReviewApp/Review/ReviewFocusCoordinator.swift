import AppKit
import Observation
import SwiftUI

enum ReviewFieldIdentity: Hashable {
    case metadata(InspectorMetadataField)
    case iptc(IPTCEditTarget)
}

enum ReviewFocusTarget: Equatable {
    case grid, canvas, filmstrip, folders, find, toolbar
    case metadata(ReviewFieldIdentity)
}

/// Logical focus is window-scoped. Native responders remain the authority for actual ownership.
@MainActor @Observable
final class ReviewFocusCoordinator {
    private struct Field {
        let owner: UUID
        let order: [Int]
        let isVisible: Bool
        let focus: () -> Void
        weak var control: NSView?
    }
    private(set) var target: ReviewFocusTarget
    private let photoTarget: ReviewFocusTarget
    @ObservationIgnored private var fields: [ReviewFieldIdentity: Field] = [:]
    @ObservationIgnored private var photoNavigation: Field?
    @ObservationIgnored weak var folderNavigation: FolderListFocus?
    @ObservationIgnored var focusPhoto: (() -> Void)?
    @ObservationIgnored weak var pendingPasteApply: EditorialMetadataDraft?
    @ObservationIgnored var deferLeavingMetadata: ((@escaping @MainActor () -> Void) -> Bool)?

    private var navigationTarget: ReviewFocusTarget { photoTarget == .grid ? .grid : .filmstrip }

    init(target: ReviewFocusTarget) { self.target = target; photoTarget = target }

    func record(_ target: ReviewFocusTarget) { if self.target != target { self.target = target } }

    func register(_ id: ReviewFieldIdentity, owner: UUID, order: [Int], isVisible: Bool = true, focus: @escaping () -> Void) {
        let control = fields[id].flatMap { $0.owner == owner ? $0.control : nil }
        fields[id] = Field(owner: owner, order: order, isVisible: isVisible, focus: focus, control: control)
    }

    func attach(_ control: NSView, to id: ReviewFieldIdentity, owner: UUID) {
        guard fields[id]?.owner == owner else { return }
        fields[id]?.control = control
    }

    func unregister(_ id: ReviewFieldIdentity, owner: UUID) {
        if fields[id]?.owner == owner { fields[id] = nil }
    }

    func registerPhotoNavigation(owner: UUID, isVisible: Bool = true, focus: @escaping () -> Void) {
        let control = photoNavigation.flatMap { $0.owner == owner ? $0.control : nil }
        photoNavigation = Field(owner: owner, order: [], isVisible: isVisible, focus: focus, control: control)
    }

    func attachPhotoNavigation(_ control: NSView, owner: UUID) {
        guard photoNavigation?.owner == owner else { return }
        photoNavigation?.control = control
    }

    func unregisterPhotoNavigation(owner: UUID) {
        if photoNavigation?.owner == owner { photoNavigation = nil }
    }

    func actualTarget(in window: NSWindow) -> ReviewFocusTarget? {
        guard let responder = window.firstResponder as? NSView else { return nil }
        if let field = fields.first(where: { owns($0.value.control, responder: responder) }) {
            return .metadata(field.key)
        }
        if owns(photoNavigation?.control, responder: responder) { return navigationTarget }
        var view: NSView? = Self.owner(of: responder)
        while let current = view {
            // AppKit can pick a mounted but collapsed outline when opening Preview.
            // Only the visible sidebar can own folder navigation.
            if current is NSOutlineView { return current === availableFolders(in: window) ? .folders : nil }
            if current is GridSurface { return .grid }
            if current is FilenameFindTextField { return .find }
            view = current.superview
        }
        if responder is NSTextView || responder is NSControl {
            return .toolbar
        }
        return target
    }

    private static func owner(of responder: NSView) -> NSView {
        guard let editor = responder as? NSTextView, editor.isFieldEditor else { return responder }
        return editor.delegate as? NSView ?? responder
    }

    func handleTab(_ event: NSEvent, in window: NSWindow, template: IngestTabNavigation? = nil) -> Bool {
        Self.routeTab(event, in: window) { backwards in
            advanceField(backwards: backwards, in: window, template: template)
        }
    }

    /// Ordinary Tab keeps the short editing route. Option-Tab traverses the
    /// native controls, including checkboxes, disclosure buttons and menus.
    static func routeTab(_ event: NSEvent, in window: NSWindow, advance: (Bool) -> Bool) -> Bool {
        guard event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control]),
              (event.window ?? window) === window, window.attachedSheet == nil, NSApp.modalWindow == nil,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let backwards = event.modifierFlags.contains(.shift)
        guard event.modifierFlags.contains(.option) else { return advance(backwards) }
        guard let responder = window.firstResponder as? NSView else { return false }
        let control = owner(of: responder)
        if backwards { window.selectKeyView(preceding: control) }
        else { window.selectKeyView(following: control) }
        return true
    }

    func advanceField(backwards: Bool, in window: NSWindow, template: IngestTabNavigation? = nil) -> Bool {
        let folders = availableFolders(in: window)
        var current = actualTarget(in: window)
        var ordered = fields.filter { isAvailable($0.value, in: window) }
            .sorted { $0.value.order.lexicographicallyPrecedes($1.value.order) }
            .map { (target: ReviewFocusTarget.metadata($0.key), control: $0.value.control, focus: $0.value.focus) }
        if let photoNavigation, isAvailable(photoNavigation, in: window) {
            ordered.insert((navigationTarget, photoNavigation.control, photoNavigation.focus), at: 0)
            // Moving from Preview's canvas back to Folders should take a single Shift-Tab.
            if current == .canvas, folders != nil { current = navigationTarget }
        } else if folders != nil, photoTarget == .canvas, photoNavigation?.isVisible == false, let focusPhoto {
            // Without a filmstrip, Tab must still let the user leave Folders for the photo.
            ordered.insert((.canvas, nil, focusPhoto), at: 0)
        }
        if let folders {
            ordered.insert((.folders, folders, {}), at: 0)
        }
        // Batch Edit contributes its visible text controls to the owning window’s
        // traversal. The native field editor identifies the current batch field.
        let batch = template?.orderedControls(in: window).map(\.control) ?? []
        let count = ordered.count + batch.count
        guard count > 0 else {
            if window.makeFirstResponder(nil) {
                record(photoTarget)
                focusPhoto?()
            }
            return true
        }
        let batchIndex = (window.firstResponder as? NSView).flatMap { responder in
            batch.firstIndex { template?.owns(responder, in: $0) == true }
        }
        let index = batchIndex.map { ordered.count + $0 } ?? ordered.firstIndex { $0.target == current }
        let nextIndex = index.map { ($0 + (backwards ? -1 : 1) + count) % count } ?? (backwards ? count - 1 : 0)
        if nextIndex >= ordered.count {
            let control = batch[nextIndex - ordered.count]
            if window.makeFirstResponder(control) { control.scrollToVisible(control.bounds) }
            return true
        }
        let next = ordered[nextIndex]
        let move: @MainActor () -> Void = { [weak self, weak window] in
            guard let self, let window else { return }
            if let control = next.control, control.window !== window { return }
            guard window.makeFirstResponder(next.control) else { return }
            next.focus()
            record(next.target)
            if case .metadata = next.target, let control = next.control { control.scrollToVisible(control.bounds) }
        }
        if case .metadata = current {
            switch next.target {
            case .metadata: break
            default: if deferLeavingMetadata?(move) == true { return true }
            }
        }
        move()
        return true
    }

    private func availableFolders(in window: NSWindow) -> NSOutlineView? {
        guard let folderNavigation, folderNavigation.hasNavigableRows,
              let outline = folderNavigation.outline, outline.window === window,
              !outline.isHiddenOrHasHiddenAncestor, outline.isEnabled else { return nil }
        return outline
    }

    func focusFoldersOnOpen(in window: NSWindow) {
        guard window.attachedSheet == nil, NSApp.modalWindow == nil,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSControl),
              let outline = availableFolders(in: window), window.makeFirstResponder(outline) else { return }
        record(.folders)
    }

    func returnFromFolders(in window: NSWindow) {
        // Authorization may have taken long enough for the photographer to move elsewhere.
        guard actualTarget(in: window) == .folders else { return }
        moveToPhoto(in: window)
    }

    private func isAvailable(_ field: Field, in window: NSWindow) -> Bool {
        guard field.isVisible, let control = field.control, control.window === window,
              !control.isHiddenOrHasHiddenAncestor else { return false }
        if let control = control as? NSControl { return control.isEnabled }
        if let editor = control as? NSTextView { return editor.isEditable }
        return control.acceptsFirstResponder
    }

    private func owns(_ control: NSView?, responder: NSView) -> Bool {
        guard let control else { return false }
        return responder === control || (control as? NSTextField)?.currentEditor() === responder
            || responder.isDescendant(of: control)
    }

    /// The native text responder handles composition/completion before this fallback is invoked.
    @discardableResult
    func handleMetadataEscape(in window: NSWindow, repeating: Bool = false) -> Bool {
        guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        let result = ReviewKeyRouter.route(
            ReviewKeyEvent(chord: .init(key: "escape"), repeating: repeating),
            in: ReviewKeyContext(surface: .metadata,
                composing: (window.firstResponder as? NSTextView)?.hasMarkedText() == true, bindings: [:]))
        if result == .intent(.focusPhoto) {
            // The editor received Escape. Its buttons and checkboxes don't have field identities.
            leaveMetadata(in: window)
            return true
        }
        return result == .consumed
    }

    func returnToPhoto(in window: NSWindow, stagingPaste: Bool = false) {
        guard case .metadata = actualTarget(in: window) else { return }
        if stagingPaste { moveToPhoto(in: window) }
        else { leaveMetadata(in: window) }
    }

    private func leaveMetadata(in window: NSWindow) {
        if deferLeavingMetadata?({ [weak self, weak window] in
            if let window { self?.moveToPhoto(in: window) }
        }) == true { return }
        moveToPhoto(in: window)
    }

    private func moveToPhoto(in window: NSWindow) {
        guard window.makeFirstResponder(nil) else { return }
        record(photoTarget)
        focusPhoto?()
    }
}

extension EnvironmentValues {
    @Entry var reviewFocusCoordinator: ReviewFocusCoordinator?
    @Entry var reviewMetadataFieldOrder: [InspectorField] = []
}

extension View {
    func reviewMetadataFocus(_ id: ReviewFieldIdentity, scope: String? = nil,
                             isFocused: Bool, focus: @escaping () -> Void) -> some View {
        modifier(MetadataFieldRegistration(id: id, scope: scope, isFocused: isFocused, focus: focus))
    }
}

private struct MetadataFieldRegistration: ViewModifier {
    let id: ReviewFieldIdentity
    let scope: String?
    let isFocused: Bool
    let focus: () -> Void
    @Environment(\.reviewFocusCoordinator) private var coordinator
    @Environment(\.reviewMetadataFieldOrder) private var fieldOrder
    @Environment(\.reviewPaneIsVisible) private var isVisible
    @Environment(\.isEnabled) private var isEnabled
    @State private var owner = UUID()

    private var order: [Int] {
        switch id {
        case .metadata(let field): [fieldOrder.firstIndex(of: .metadata(field)) ?? Int.max, 0, 0]
        case .iptc(let target):
            [fieldOrder.firstIndex(of: .iptc(target.field)) ?? Int.max, target.row ?? 0,
             target.member.flatMap { target.field.recordFields.firstIndex(of: $0) } ?? 0]
        }
    }

    func body(content: Content) -> some View {
        content
            .onExitCommand {
                guard let window = NSApp.keyWindow else { return }
                coordinator?.handleMetadataEscape(in: window, repeating: NSApp.currentEvent?.isARepeat == true)
            }
            .background {
                ReviewNativeFocusAttachment { [weak coordinator] control in
                    coordinator?.attach(control, to: id, owner: owner)
                }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: Key(id: id, scope: scope, order: order, isVisible: isVisible && isEnabled), initial: true) { _, key in
                coordinator?.register(id, owner: owner, order: key.order, isVisible: key.isVisible, focus: focus)
            }
            .onChange(of: isFocused, initial: true) { _, focused in
                if focused { coordinator?.record(.metadata(id)) }
            }
            .onDisappear { coordinator?.unregister(id, owner: owner) }
    }

    private struct Key: Equatable {
        let id: ReviewFieldIdentity
        let scope: String?
        let order: [Int]
        let isVisible: Bool
    }
}
