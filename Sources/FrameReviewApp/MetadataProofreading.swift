import AppKit
import SwiftUI

enum MetadataProofreading {
    case spelling
    case spellingAndGrammar

    var checksGrammar: Bool { self == .spellingAndGrammar }

    var checkingTypes: NSTextCheckingTypes {
        NSTextCheckingResult.CheckingType.spelling.rawValue
            | (checksGrammar ? NSTextCheckingResult.CheckingType.grammar.rawValue : 0)
    }
}

extension View {
    @ViewBuilder func metadataProofreading(_ mode: MetadataProofreading?, text: String, advancesOnTab: Bool = false) -> some View {
        if let mode {
            background {
                MetadataProofreadingAttachment(mode: mode, text: text, advancesOnTab: advancesOnTab)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            self
        }
    }
}

private struct MetadataProofreadingAttachment: NSViewRepresentable {
    let mode: MetadataProofreading
    let text: String
    let advancesOnTab: Bool

    func makeNSView(context: Context) -> AttachmentView { AttachmentView() }

    func updateNSView(_ view: AttachmentView, context: Context) {
        view.update(mode: mode, text: text, advancesOnTab: advancesOnTab)
    }

    static func dismantleNSView(_ view: AttachmentView, coordinator: ()) { view.disconnect() }

    final class AttachmentView: NSView {
        private struct Mark: Sendable {
            let range: NSRange
            let isGrammar: Bool

            static func from(_ result: NSTextCheckingResult) -> [Mark] {
                if result.resultType == .spelling { return [Mark(range: result.range, isGrammar: false)] }
                guard result.resultType == .grammar else { return [] }
                let details = result.grammarDetails?.compactMap { detail -> Mark? in
                    guard let relative = (detail["NSGrammarRange"] as? NSValue)?.rangeValue,
                          relative.location != NSNotFound, NSMaxRange(relative) <= result.range.length else { return nil }
                    return Mark(range: NSRange(location: result.range.location + relative.location,
                                               length: relative.length), isGrammar: true)
                } ?? []
                return details.isEmpty ? [Mark(range: result.range, isGrammar: true)] : details
            }
        }

        @MainActor private struct FieldEditorSettings {
            let spelling: Bool
            let grammar: Bool
            let correction: Bool

            init(_ editor: NSTextView) {
                spelling = editor.isContinuousSpellCheckingEnabled
                grammar = editor.isGrammarCheckingEnabled
                correction = editor.isAutomaticSpellingCorrectionEnabled
            }

            func restore(on editor: NSTextView) {
                editor.isContinuousSpellCheckingEnabled = spelling
                editor.isGrammarCheckingEnabled = grammar
                editor.isAutomaticSpellingCorrectionEnabled = correction
            }
        }

        private var mode: MetadataProofreading = .spelling
        private var advancesOnTab = false
        private var keys: Any?
        private var persistentMarks: [Mark] = []
        private var text: String?
        private var lastChecked: String?
        private weak var editor: NSTextView?
        private weak var field: NSTextField?
        private var fieldEditorSettings: FieldEditorSettings?
        private var checkTask: Task<Void, Never>?
        private var inactiveText: String?
        private var inactiveMisspellings: [NSRange] = []
        private var unmarkedDisplay: NSAttributedString?
        private var markedDisplay: NSAttributedString?
        private static let displayMark = NSAttributedString.Key("FrameReviewSpellingUnderline")

        func update(mode: MetadataProofreading, text: String, advancesOnTab: Bool) {
            self.advancesOnTab = advancesOnTab
            installKeyMonitor()
            guard self.mode != mode || self.text != text else { return }
            self.mode = mode
            self.text = text
            scheduleCheck()
        }

        private func installKeyMonitor() {
            guard advancesOnTab, window != nil, keys == nil else { return }
            keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, let editor, editor === window.firstResponder,
                      event.window === window, event.keyCode == 48, !editor.hasMarkedText() else { return event }
                let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
                switch modifiers {
                case []: window.selectNextKeyView(nil)
                case .shift: window.selectPreviousKeyView(nil)
                default: return event
                }
                return nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { disconnect() }
            else {
                installKeyMonitor()
                scheduleCheck()
            }
        }

        override func layout() {
            super.layout()
            if editor == nil, checkTask == nil { scheduleCheck() }
            if let editor, editor.string == lastChecked { applyPersistentUnderlines(to: editor) }
        }

        private func scheduleCheck() {
            checkTask?.cancel()
            guard window != nil else { return }
            checkTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                self?.checkTask = nil
                self?.checkEditor()
            }
        }

        private func checkEditor() {
            guard let window, !bounds.isEmpty else { return }
            if editor?.window !== window, field?.window !== window {
                connect(to: matchingControl())
            }
            if let field {
                let active = field.currentEditor() as? NSTextView
                if editor !== active { useFieldEditor(active) }
                if active == nil {
                    checkInactiveField(field)
                    return
                }
            }
            guard let editor else { return }
            editor.isContinuousSpellCheckingEnabled = true
            editor.isGrammarCheckingEnabled = mode.checksGrammar
            editor.isAutomaticSpellingCorrectionEnabled = false
            let actual = editor.string
            guard !editor.hasMarkedText() else { return }
            if actual == lastChecked {
                applyPersistentUnderlines(to: editor)
                return
            }
            let range = NSRange(location: 0, length: actual.utf16.count)
            if advancesOnTab {
                let layout = editor.layoutManager
                layout?.removeTemporaryAttribute(.underlineStyle, forCharacterRange: range)
                layout?.removeTemporaryAttribute(.underlineColor, forCharacterRange: range)
            }
            persistentMarks = []
            lastChecked = actual
            guard range.length > 0 else { return }
            NSSpellChecker.shared.requestChecking(of: actual, range: range, types: mode.checkingTypes,
                options: nil, inSpellDocumentWithTag: editor.spellCheckerDocumentTag) {
                @Sendable [weak self, weak editor] _, results, _, _ in
                let marks = results.flatMap(Mark.from)
                Task { @MainActor [weak self, weak editor] in
                    guard let self, let editor, self.editor === editor, editor.string == actual,
                          field == nil || field?.currentEditor() === editor,
                          !editor.hasMarkedText() else { return }
                    persistentMarks = marks.filter { $0.range.location != NSNotFound && NSMaxRange($0.range) <= range.length }
                        .sorted { $0.isGrammar && !$1.isGrammar }
                    editor.setSpellingState(0, range: range)
                    for mark in persistentMarks {
                        let flag: NSAttributedString.SpellingState = mark.isGrammar ? .grammar : .spelling
                        editor.setSpellingState(flag.rawValue, range: mark.range)
                    }
                    applyPersistentUnderlines(to: editor)
                }
            }
        }

        private func applyPersistentUnderlines(to editor: NSTextView) {
            guard advancesOnTab, !persistentMarks.isEmpty, let layout = editor.layoutManager else { return }
            for mark in persistentMarks {
                layout.addTemporaryAttributes([
                    .underlineStyle: NSUnderlineStyle.single.union(.patternDot).rawValue,
                    .underlineColor: mark.isGrammar ? NSColor.systemGreen : NSColor.systemRed,
                ], forCharacterRange: mark.range)
            }
        }

        private func matchingControl() -> NSView? {
            let area = convert(bounds, to: nil)
            guard area.width > 0, area.height > 0 else { return nil }

            func match(_ view: NSView) -> NSView? {
                guard view !== self, !view.isHidden else { return nil }
                let control: NSView?
                if let scroll = view as? NSScrollView, let textView = scroll.documentView as? NSTextView {
                    control = textView
                } else if let textView = view as? NSTextView, !textView.isFieldEditor {
                    control = textView
                } else {
                    control = view as? NSTextField
                }
                if let control {
                    let frame = view.convert(view.bounds, to: nil)
                    let overlap = frame.intersection(area)
                    if !overlap.isNull, overlap.width >= area.width * 0.75, overlap.height >= area.height * 0.65,
                       area.insetBy(dx: -3, dy: -3).contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        return control
                    }
                }
                return view.subviews.lazy.compactMap(match).first
            }

            var ancestor = superview
            while let view = ancestor {
                if let control = match(view) { return control }
                ancestor = view.superview
            }
            return nil
        }

        private func connect(to control: NSView?) {
            NotificationCenter.default.removeObserver(self)
            if let control = control as? NSTextField {
                field = control
                NotificationCenter.default.addObserver(self, selector: #selector(fieldDidBeginEditing),
                    name: NSControl.textDidBeginEditingNotification, object: control)
                NotificationCenter.default.addObserver(self, selector: #selector(fieldDidEndEditing),
                    name: NSControl.textDidEndEditingNotification, object: control)
            } else {
                editor = control as? NSTextView
            }
            editor?.focusRingType = .none
            field?.focusRingType = .none
            lastChecked = nil
            persistentMarks = []
        }

        @objc private func fieldDidBeginEditing() { checkEditor() }
        @objc private func fieldDidEndEditing() {
            useFieldEditor(nil)
            scheduleCheck()
        }

        private func useFieldEditor(_ next: NSTextView?) {
            if let editor, let fieldEditorSettings { fieldEditorSettings.restore(on: editor) }
            editor = next
            fieldEditorSettings = next.map(FieldEditorSettings.init)
            if next != nil {
                inactiveText = nil
                inactiveMisspellings = []
            }
            if let next, let storage = next.textStorage {
                let fullRange = NSRange(location: 0, length: storage.length)
                storage.enumerateAttribute(Self.displayMark, in: fullRange) { mark, range, _ in
                    guard mark != nil else { return }
                    storage.removeAttribute(Self.displayMark, range: range)
                    storage.removeAttribute(.underlineColor, range: range)
                    storage.removeAttribute(.underlineStyle, range: range)
                }
                var attributes = next.typingAttributes
                if attributes.removeValue(forKey: Self.displayMark) != nil {
                    attributes.removeValue(forKey: .underlineColor)
                    attributes.removeValue(forKey: .underlineStyle)
                    next.typingAttributes = attributes
                }
            }
            lastChecked = nil
        }

        // An unfocused NSTextField is drawn by its cell, without the window's shared text editor.
        private func checkInactiveField(_ field: NSTextField) {
            let value = field.stringValue
            if inactiveText == value {
                applyInactiveUnderlines(to: field)
                return
            }
            inactiveText = value
            inactiveMisspellings = []
            guard !value.isEmpty else { return }
            NSSpellChecker.shared.requestChecking(of: value, range: NSRange(location: 0, length: value.utf16.count),
                types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil, inSpellDocumentWithTag: 0) {
                @Sendable [weak self, weak field] _, results, _, _ in
                let ranges = results.map(\.range)
                Task { @MainActor [weak self, weak field] in
                    guard let self, inactiveText == value, let field, field.stringValue == value,
                          field.currentEditor() == nil else { return }
                    inactiveMisspellings = ranges
                    applyInactiveUnderlines(to: field)
                }
            }
        }

        private func applyInactiveUnderlines(to field: NSTextField) {
            guard !inactiveMisspellings.isEmpty else { return }
            let original = field.attributedStringValue
            if let markedDisplay, original.isEqual(to: markedDisplay) { return }
            let marked = NSMutableAttributedString(attributedString: original)
            for range in inactiveMisspellings where NSMaxRange(range) <= marked.length {
                marked.addAttributes([
                    Self.displayMark: true,
                    .underlineStyle: NSUnderlineStyle.single.union(.patternDot).rawValue,
                    .underlineColor: NSColor.systemRed,
                ], range: range)
            }
            unmarkedDisplay = original
            markedDisplay = marked
            field.attributedStringValue = marked
        }

        func disconnect() {
            if let keys { NSEvent.removeMonitor(keys) }
            keys = nil
            persistentMarks = []
            checkTask?.cancel()
            checkTask = nil
            if let field {
                useFieldEditor(nil)
                if let markedDisplay, let unmarkedDisplay, field.currentEditor() == nil,
                   field.attributedStringValue.isEqual(to: markedDisplay) {
                    field.attributedStringValue = unmarkedDisplay
                }
            }
            field = nil
            editor = nil
            lastChecked = nil
            inactiveText = nil
            inactiveMisspellings = []
            markedDisplay = nil
            unmarkedDisplay = nil
            NotificationCenter.default.removeObserver(self)
        }
    }
}
