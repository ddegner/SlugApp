import Foundation
import Observation

@MainActor @Observable
final class CaptionTemplateLibrary {
    private(set) var current: CaptionTemplate
    private(set) var storedPresets: [CaptionTemplatePreset]?
    @ObservationIgnored var changed: (() -> Void)?

    init(current: CaptionTemplate, presets: [CaptionTemplatePreset]?) {
        self.current = current
        storedPresets = presets
    }

    var namedPresets: [CaptionTemplatePreset] { storedPresets ?? [] }

    func containsNamedPreset(named name: String) -> Bool {
        namedPresets.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func resolveCaptionTemplate(id: UUID?) throws -> CaptionTemplate {
        guard let id else { return current }
        guard let preset = namedPresets.first(where: { $0.id == id }) else { throw CaptionTemplateLibraryError.missing }
        return preset.template
    }

    func captionTemplateName(id: UUID?) -> String {
        guard let id else { return "Current Template" }
        return namedPresets.first(where: { $0.id == id })?.name ?? "Unavailable Template"
    }

    @discardableResult
    func saveNamedCaptionTemplate(
        _ template: CaptionTemplate, named name: String, ingestLayout: MetadataTemplateLayout? = nil,
        ingestReverseGeocodesGPS: Bool? = nil
    ) throws -> CaptionTemplatePreset {
        let name = try checkedCaptionTemplateName(name)
        if let invalid = template.validationError { throw invalid }
        guard template.hasStoredValues || ingestLayout != nil else { throw CaptionTemplateLibraryError.emptyTemplate }

        var templates = namedPresets
        let existing = templates.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let id = existing.map { templates[$0].id } ?? UUID()
        let layout = ingestLayout ?? existing.flatMap { templates[$0].ingestLayout }
        let reverseGeocodesGPS = ingestReverseGeocodesGPS ?? existing.flatMap { templates[$0].ingestReverseGeocodesGPS }
        let preset = CaptionTemplatePreset(id: id, name: name, template: template, ingestLayout: layout,
                                          ingestReverseGeocodesGPS: reverseGeocodesGPS)
        if let existing { templates[existing] = preset }
        else { templates.append(preset) }
        storeNamedCaptionTemplates(templates)
        return preset
    }

    @discardableResult
    func renameNamedCaptionTemplate(_ id: UUID, to name: String) throws -> CaptionTemplatePreset {
        let name = try checkedCaptionTemplateName(name)
        var templates = namedPresets
        guard let index = templates.firstIndex(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        guard !templates.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CaptionTemplateLibraryError.duplicateName
        }
        templates[index].name = name
        let preset = templates[index]
        storeNamedCaptionTemplates(templates)
        return preset
    }

    func deleteNamedCaptionTemplate(_ id: UUID) throws {
        var templates = namedPresets
        guard let index = templates.firstIndex(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        templates.remove(at: index)
        storeNamedCaptionTemplates(templates)
    }

    func restore(_ preset: CaptionTemplatePreset) throws {
        guard !containsNamedPreset(named: preset.name), !namedPresets.contains(where: { $0.id == preset.id }) else {
            throw CaptionTemplateLibraryError.duplicateName
        }
        storeNamedCaptionTemplates(namedPresets + [preset])
    }

    private func checkedCaptionTemplateName(_ name: String) throws -> String {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw CaptionTemplateLibraryError.invalidName
        }
        return label
    }

    private func storeNamedCaptionTemplates(_ templates: [CaptionTemplatePreset]) {
        storedPresets = templates.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        changed?()
    }

    func saveCurrentCaptionTemplate(_ template: CaptionTemplate) -> Bool {
        guard template.validationError == nil else { return false }
        current = template
        changed?()
        return true
    }

}
