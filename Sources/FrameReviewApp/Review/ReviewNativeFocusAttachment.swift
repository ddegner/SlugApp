import AppKit
import SwiftUI

/// Associates SwiftUI's native responder with a logical focus stop without replacing its editor.
struct ReviewNativeFocusAttachment: NSViewRepresentable {
    var isPhotoNavigation = false
    let connect: (NSView) -> Void

    func makeNSView(context: Context) -> Attachment { Attachment() }

    func updateNSView(_ view: Attachment, context: Context) {
        view.connect = connect
        view.isPhotoNavigation = isPhotoNavigation
        view.needsLayout = true
    }

    final class Attachment: NSView {
        var connect: ((NSView) -> Void)?
        var isPhotoNavigation = false
        override var acceptsFirstResponder: Bool { isPhotoNavigation }

        override func layout() {
            super.layout()
            guard window != nil, !bounds.isEmpty else { return }
            let area = convert(bounds, to: nil)
            func find(_ view: NSView) -> NSView? {
                guard view !== self, !view.isHiddenOrHasHiddenAncestor else { return nil }
                if isPhotoNavigation, view is NSTextView || view is NSTextField { return nil }
                let isEditor = (view as? NSTextView).map { !$0.isFieldEditor && $0.isEditable } == true
                // SwiftUI choice controls and focusable containers use an NSView proxy.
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
            // SwiftUI can hide its focus proxy while the outline is active. Give the filmstrip
            // a native responder until its FocusState takes over. Editors need their real control.
            if isPhotoNavigation { connect?(self) }
        }
    }
}
