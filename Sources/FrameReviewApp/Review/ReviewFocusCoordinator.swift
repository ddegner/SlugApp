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
        let focus: () -> Void
        weak var control: NSView?
    }
    private(set) var target: ReviewFocusTarget
    private let photoTarget: ReviewFocusTarget
    @ObservationIgnored private var fields: [ReviewFieldIdentity: Field] = [:]
    @ObservationIgnored var focusPhoto: (() -> Void)?

    init(target: ReviewFocusTarget) { self.target = target; photoTarget = target }

    func record(_ target: ReviewFocusTarget) { if self.target != target { self.target = target } }

    func register(_ id: ReviewFieldIdentity, owner: UUID, order: [Int], focus: @escaping () -> Void) {
        let control = fields[id].flatMap { $0.owner == owner ? $0.control : nil }
        fields[id] = Field(owner: owner, order: order, focus: focus, control: control)
    }

    func attach(_ control: NSView, to id: ReviewFieldIdentity, owner: UUID) {
        guard fields[id]?.owner == owner else { return }
        fields[id]?.control = control
    }

    func unregister(_ id: ReviewFieldIdentity, owner: UUID) {
        if fields[id]?.owner == owner { fields[id] = nil }
    }

    func actualTarget(in window: NSWindow) -> ReviewFocusTarget? {
        guard let responder = window.firstResponder as? NSView else { return nil }
        if let field = fields.first(where: { owns($0.value.control, responder: responder) }) {
            return .metadata(field.key)
        }
        var view: NSView? = (responder as? NSTextView).flatMap {
            $0.isFieldEditor ? $0.delegate as? NSView : nil
        } ?? responder
        while let current = view {
            if current is NSOutlineView { return .folders }
            if current is GridSurface { return .grid }
            if current is FilenameFindTextField { return .find }
            view = current.superview
        }
        if responder is NSTextView || responder is NSControl {
            return .toolbar
        }
        return target
    }

    func advanceField(backwards: Bool, in window: NSWindow) -> Bool {
        guard case .metadata(let current) = actualTarget(in: window) else { return false }
        let ordered = fields.filter { _, field in
            guard let control = field.control, control.window === window, !control.isHiddenOrHasHiddenAncestor else {
                return false
            }
            if let control = control as? NSControl { return control.isEnabled }
            if let editor = control as? NSTextView { return editor.isEditable }
            return control.acceptsFirstResponder
        }.sorted { $0.value.order.lexicographicallyPrecedes($1.value.order) }
        guard let index = ordered.firstIndex(where: { $0.key == current }), !ordered.isEmpty else { return false }
        let next = ordered[(index + (backwards ? -1 : 1) + ordered.count) % ordered.count]
        guard let control = next.value.control, window.makeFirstResponder(control) else { return false }
        next.value.focus()
        record(.metadata(next.key))
        control.scrollToVisible(control.bounds)
        return true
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
        if result == .intent(.focusPhoto) { returnToPhoto(in: window); return true }
        return result == .consumed
    }

    func returnToPhoto(in window: NSWindow) {
        guard case .metadata = actualTarget(in: window) else { return }
        // Ending editing commits the current binding; it does not discard a draft or save a batch.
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
                MetadataNativeFieldAttachment(coordinator: coordinator, id: id, owner: owner)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: Key(id: id, scope: scope, order: order), initial: true) { _, key in
                coordinator?.register(id, owner: owner, order: key.order, focus: focus)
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
    }
}

/// SwiftUI retains the editor and its IME. This attachment associates the underlying native
/// responder with a field identity; field order always comes from the displayed metadata model.
private struct MetadataNativeFieldAttachment: NSViewRepresentable {
    let coordinator: ReviewFocusCoordinator?
    let id: ReviewFieldIdentity
    let owner: UUID

    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) {
        view.connect = { [weak coordinator] control in coordinator?.attach(control, to: id, owner: owner) }
        view.needsLayout = true
    }

    final class Attachment: NSView {
        var connect: ((NSView) -> Void)?
        override func layout() {
            super.layout()
            guard window != nil, !bounds.isEmpty else { return }
            let area = convert(bounds, to: nil)
            func find(_ view: NSView) -> NSView? {
                guard view !== self, !view.isHiddenOrHasHiddenAncestor else { return nil }
                let isEditor = (view as? NSTextView).map { !$0.isFieldEditor && $0.isEditable } == true
                // SwiftUI choice controls expose a focusable NSView proxy, rather than an NSControl.
                let isControl = !(view is NSTextView) && view.acceptsFirstResponder
                if isEditor || isControl {
                    let frame = view.convert(view.bounds, to: nil)
                    if !frame.isEmpty, area.insetBy(dx: -3, dy: -3).contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        return view
                    }
                }
                return view.subviews.lazy.compactMap(find).first
            }
            var ancestor = superview
            while let parent = ancestor {
                if let control = find(parent) { connect?(control); return }
                ancestor = parent.superview
            }
        }
    }
}
