import FrameReviewCore
import SwiftUI

/// The checkbox controls inclusion, the globe chooses the source, and a prompt is never an input.
struct MetadataLocationField: View {
    let field: IPTCField
    let state: LocationFieldState
    let lookupEnabled: Bool
    let allowsGPS: Bool
    let keepsIncoming: Bool
    var availability: IngestGPSAvailability? = nil
    var examples = IngestLocationExamples()
    var lookingUp = false
    var lookupError: String? = nil
    var sample: String? = nil
    let edit: (LocationFieldState.Edit) -> Void

    private var title: String { field == .stateOrProvince ? "State/Province" : field.title }
    private var canUseGPS: Bool { lookupEnabled && allowsGPS }
    private var automatic: Bool {
        canUseGPS && !keepsIncoming && (state.requestsGPS || (state == .followDefault && availability == .available))
    }
    private var applied: Bool { automatic || state.change != .unchanged && !keepsIncoming }
    private var clears: Bool { applied && state == .clear }
    private var text: String { state.inputText }
    private var suggestions: [String] { examples.values[field] ?? [] }
    private var matches: Int { examples.matches[field] ?? 0 }
    private var coverage: String { "\(matches) of \(examples.total) photos" }
    private var preview: String {
        suggestions.prefix(3).joined(separator: " · ") + (suggestions.count > 3 ? " · …" : "")
    }

    private var prompt: String {
        if clears { return "Clear field" }
        if keepsIncoming { return "Keep incoming" }
        if state.requestsGPS && !canUseGPS { return lookupEnabled ? "GPS paused" : "GPS off in Settings" }
        guard automatic else { return "" }
        if matches > 0 { return preview }
        switch availability {
        case nil, .noSources: return "From GPS"
        case .checking, .unchecked: return "Checking GPS…"
        case .unavailable: return "No GPS"
        case .available:
            if lookingUp { return "Looking up…" }
            return lookupError == nil ? "No changes" : "Lookup failed"
        }
    }

    private var availabilityHelp: String {
        if !lookupEnabled { return "To use GPS, turn on “\(CommandOption.autoLocation.title)” in Settings → Location Data." }
        if !allowsGPS { return "The Location Created rule takes precedence over GPS." }
        switch availability {
        case nil: return "GPS is checked for each selected photo when you apply the template."
        case .noSources: return "Choose a source to preview GPS values."
        case .checking: return "Checking photos for GPS coordinates."
        case .unchecked: return "GPS coordinates haven’t been checked."
        case .unavailable: return "No GPS coordinates in the selected photos."
        case .available:
            if !automatic { return "GPS coordinates are available in the selected photos." }
            if matches > 0 {
                return examples.total == 1 ? "GPS found \(preview)." : "GPS matches for \(coverage) include \(preview)."
            }
            if lookingUp { return "Looking up \(title) from GPS." }
            if let lookupError { return lookupError }
            if examples.total == 0 { return "Checking GPS matches for the selected photos." }
            return "No missing \(title) values have a GPS match."
        }
    }

    private var globeHelp: String {
        guard canUseGPS else { return availabilityHelp }
        let action = if automatic {
            state.text.isEmpty ? "Turn off GPS and leave \(title) unchanged." : "Turn off GPS and restore “\(state.text)”."
        } else if !text.isEmpty {
            "Use GPS for missing \(title) values. Turn it off to restore “\(text)”."
        } else {
            "Fill missing \(title) values from each photo’s GPS."
        }
        return "\(action) \(availabilityHelp)"
    }

    private var applyHelp: String {
        if applied { return "Uncheck to leave \(title) unchanged on every photo." }
        if !text.isEmpty { return "Apply “\(text)” to every photo." }
        if !canUseGPS { return "Enter a value to apply \(title). \(availabilityHelp)" }
        return "Check to fill missing \(title) values from GPS. \(availabilityHelp)"
    }

    private var outcome: String {
        if automatic { return "Fill missing \(title) values per photo. \(availabilityHelp)" }
        if clears { return "Clear \(title) on every photo." }
        if applied { return "Use “\(text)” for \(title) on every photo." }
        return "Leave \(title) unchanged."
    }

    private var inputHelp: String {
        if automatic {
            let status = matches > 0 ? "Gray text previews GPS matches." : availabilityHelp
            return "\(status) Type a value to apply it to every photo."
        }
        if applied { return outcome }
        return "Type a value to apply \(title) to every photo."
    }

    var body: some View {
        MetadataApplyField(
            title: title, applies: Binding(get: { applied }, set: { edit(.include($0)) }),
            checkboxTint: Color(nsColor: .systemGray), checkboxEnabled: applied || !text.isEmpty || canUseGPS, applyHelp: applyHelp
        ) {
            HStack(spacing: 4) {
                Toggle(isOn: Binding(get: { automatic }, set: { edit(.automatic($0)) })) {
                    Image(systemName: automatic ? "globe.fill" : "globe")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(automatic ? Color.green : .secondary)
                        .frame(width: 22, height: 20)
                        .background(automatic ? Color.green.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .toggleStyle(.button)
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(!canUseGPS)
                .accessibilityLabel("\(title) from GPS")
                .accessibilityHint(globeHelp)
                .help(globeHelp)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .help(outcome)
                if automatic && matches > 0 && matches < examples.total {
                    Text(coverage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(availabilityHelp)
                }
            }
        } input: {
            TextField(title, text: Binding(get: { text }, set: { edit(.text($0)) }), prompt: Text(verbatim: prompt))
                .metadataTemplateTextFieldStyle()
                .foregroundStyle(applied ? Color.primary : .secondary)
                .textInputSuggestions {
                    if canUseGPS {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Text(verbatim: suggestion)
                                .textInputCompletion(suggestion)
                                .help("Use “\(suggestion)” on every photo.")
                        }
                    }
                }
                .accessibilityLabel(title)
                .accessibilityHint(outcome)
                .help(inputHelp)
            if applied, !automatic, !clears, let sample, sample != text {
                Text(verbatim: sample).font(.caption).foregroundStyle(.secondary)
                    .help("Value for the sample photo after expanding template variables.")
            }
        }
    }

    @ViewBuilder var actions: some View {
        Button("Use GPS") { edit(.automatic(true)) }.disabled(!canUseGPS)
        if keepsIncoming, !state.text.isEmpty {
            Button("Use Assignment Value") { edit(.include(true)) }
        } else {
            Button("Keep Incoming") { edit(.keepIncoming) }
        }
        Button("Clear") { edit(.clear) }
    }
}
