import Foundation

public enum PairedJPEGMetadataImportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fillMissing = "Fill Missing Fields"
    case overwritePopulated = "Overwrite from JPEG"

    public var id: Self { self }

    public static let destinationWarning = "Choose \(MetadataReadOrder.Source.sidecar.title) or \(MetadataReadOrder.Source.raw.title) as the destination. The paired \(MetadataReadOrder.Source.developedImage.title) file is the source."
}

public struct PairedJPEGMetadataChange: Codable, Equatable, Sendable {
    public let field: String
    public let before: String?
    public let after: String
}

extension MetadataRules {
    /// Only stored JPEG fields may be imported. Compare against the RAW and
    /// its sidecar, including explicit clears and partially completed edits.
    package static func pairedJPEGImport(
        _ mode: PairedJPEGMetadataImportMode, source: XMPPacket?, stored: XMPMetadata,
        legacy: XMPMetadata, imageCreators: [String], destination: XMPPacket, sidecar: XMPSnapshot,
        rawPacket: XMPPacket, raw: XMPSnapshot, rawValues: XMPMetadata, portableLabel: String?,
        rawFirst: Bool, writesSidecar: Bool, embedsRAW: Bool
    ) throws -> (recipe: MetadataProjectionRecipe, changes: [PairedJPEGMetadataChange]) {
        // An absent XMP field inherits the RAW value. An explicit clear owns the
        // field even when its display value is nil.
        let savedValues = destination.overlay(sidecar, on: rawValues)
        let existing = rawFirst
            ? rawPacket.overlay(XMPSnapshot(metadata: rawValues, version: raw.version,
                                            hasExplicitKeywords: raw.hasExplicitKeywords, hasExplicitLabel: raw.hasExplicitLabel),
                                on: sidecar.metadata)
            : savedValues

        let imageLanguages = try source?.languagesForEmbedding() ?? []
        let destinationLanguages = try destination.languagesForEmbedding()
        let primaryLanguages = (try? rawPacket.languagesForEmbedding()) ?? []
        try Task.checkCancellation()

        var patch = XMPPatch()
        var changes: [PairedJPEGMetadataChange] = []
        var creators: [String]?
        var fractionalRating: String?
        var languages: [SavedLanguageProperty] = []

        func permits(_ key: XMPProperty, before: String?) -> Bool {
            mode == .overwritePopulated || (before == nil && !destination.owns(key) && !rawPacket.owns(key))
        }
        func select<T>(_ key: XMPProperty, _ storedValue: T?, _ legacyValue: T?) -> T? {
            source?.owns(key) == true ? storedValue : legacyValue
        }
        // A higher-priority file can already match after a partial save. Show
        // the outstanding difference instead of suppressing the remaining write.
        func previous<T>(visible: T?, saved: T?, embedded: T?, matches: (T?) -> Bool) -> T? {
            if !embedsRAW, writesSidecar, matches(saved) { return saved }
            if embedsRAW, !writesSidecar, matches(embedded) { return embedded }
            guard matches(visible) else { return visible }
            if embedsRAW, !matches(embedded) { return embedded }
            if writesSidecar, !matches(saved) { return saved }
            return visible
        }
        func priorValue<T: Equatable>(_ candidate: T?, _ read: (XMPMetadata) -> T?) -> T? {
            previous(visible: read(existing), saved: read(savedValues), embedded: read(rawValues)) { $0 == candidate }
        }
        func priorList<T>(saved: T?, embedded: T?, matches: (T?) -> Bool) -> T? {
            let inherited = saved ?? embedded
            return previous(visible: rawFirst ? embedded ?? inherited : inherited,
                            saved: inherited, embedded: embedded, matches: matches)
        }
        func accept(_ field: String, before: String?, after: String?, includeEqual: Bool = false) -> Bool {
            guard let after, !after.isEmpty, includeEqual || before != after else { return false }
            changes.append(.init(field: field, before: before, after: after))
            return true
        }
        func localizedText(_ field: SavedLanguageProperty) -> String {
            field.entries.map { $0.identifier == "x-default" ? $0.value : "[\($0.language)] \($0.value)" }.joined(separator: "\n")
        }
        func importLanguages(
            _ field: SavedLanguageProperty.Field, title: String, defaultText: (XMPMetadata) -> String?
        ) -> Bool {
            guard let stored = imageLanguages.first(where: { $0.field == field }) else { return false }
            var entries = stored.entries.filter { !$0.value.isEmpty }
            guard !entries.isEmpty else { return true }
            let saved = destinationLanguages.first { $0.field == field }
            let embedded = primaryLanguages.first { $0.field == field } ?? defaultText(rawValues).map {
                SavedLanguageProperty(field: field, entries: [.init(language: "x-default", value: $0)])
            }
            let prior = priorList(saved: saved, embedded: embedded) { property in
                entries.allSatisfy { entry in
                    property?.entries.contains { $0.identifier == entry.identifier && $0.value == entry.value } == true
                }
            }
            let previousEntries = prior?.entries ?? []
            var updatedEntries = previousEntries
            for entry in entries {
                if let index = updatedEntries.firstIndex(where: { $0.identifier == entry.identifier }) {
                    updatedEntries[index] = .init(language: updatedEntries[index].language, value: entry.value)
                } else {
                    updatedEntries.append(entry)
                }
            }
            guard previousEntries != updatedEntries else { return true }
            if !destination.owns(field.key), !entries.contains(where: { $0.identifier == "x-default" }),
               let originalDefault = previousEntries.first(where: { $0.identifier == "x-default" }) {
                // Adding an XMP language alternative takes ownership of the field. Preserve the
                // inherited default so the new sidecar does not hide it.
                entries.insert(originalDefault, at: 0)
            }
            let previousText = prior.map(localizedText)
            let updatedText = localizedText(.init(field: field, entries: updatedEntries))
            if accept(title, before: previousText, after: updatedText, includeEqual: true) {
                languages.append(.init(field: field, entries: entries, preservesDefault: true))
            }
            return true
        }

        if permits(.rating, before: existing.ratingText),
           accept("Rating", before: priorValue(stored.ratingText, \.ratingText), after: stored.ratingText) {
            if let rating = stored.rating { patch.rating = .set(rating) }
            fractionalRating = stored.fractionalRating
        }
        if permits(.label, before: existing.label ?? portableLabel),
           accept("Color Label", before: priorValue(stored.label, \.label), after: stored.label), let label = stored.label {
            patch.label = .set(label)
        }
        if permits(.creator, before: existing.creator), !imageCreators.isEmpty {
            let saved = try destination.editorialCreators()
            let embedded = try rawPacket.editorialCreators() ?? rawValues.creator.map { [$0] }
            let oldCreators = priorList(saved: saved, embedded: embedded) { $0 == imageCreators }
            if oldCreators != imageCreators,
               accept("Byline", before: oldCreators?.joined(separator: ", "), after: imageCreators.joined(separator: ", "),
                      includeEqual: true) {
                creators = imageCreators
            }
        }
        if permits(.keywords, before: existing.keywords.isEmpty ? nil : existing.keywords.joined(separator: ", ")) {
            let keywords = source?.owns(.keywords) == true ? stored.keywords : legacy.keywords
            let prior = priorValue(keywords) { $0.keywords.isEmpty ? nil : $0.keywords }
            if !keywords.isEmpty, keywords != prior,
               accept("Keywords", before: prior?.joined(separator: ", "),
                      after: keywords.joined(separator: ", "), includeEqual: true) {
                patch.keywords = .replace(keywords)
            }
        }
        let textFields: [(String, XMPProperty, KeyPath<XMPMetadata, String?>, WritableKeyPath<XMPPatch, XMPChange<String>>, SavedLanguageProperty.Field?)] = [
            ("Caption", .caption, \.caption, \.caption, .caption),
            ("Headline", .headline, \.headline, \.headline, nil),
            ("Credit", .credit, \.credit, \.credit, nil),
            ("Copyright", .copyright, \.copyright, \.copyright, .copyright)
        ]
        for (title, key, path, field, languageField) in textFields {
            let before = existing[keyPath: path]
            guard permits(key, before: before) else { continue }
            if let languageField, importLanguages(languageField, title: title, defaultText: { $0[keyPath: path] }) { continue }
            if let value = select(key, stored[keyPath: path], legacy[keyPath: path]),
               accept(title, before: priorValue(value) { $0[keyPath: path] }, after: value) {
                patch[keyPath: field] = .set(value)
            }
        }
        for field in IPTCField.allCases {
            let before = existing.iptc[field]
            let owns = destination.ownsEditorialField(field) || rawPacket.ownsEditorialField(field)
            guard mode == .overwritePopulated || (before == nil && !owns) else { continue }
            if field == .photoMechanicColorClass, mode == .fillMissing,
               existing.label != nil || destination.owns(.label) || rawPacket.owns(.label)
                || portableLabel != nil { continue }
            if field.kind == .localizedText,
               importLanguages(.editorial(field), title: field.title, defaultText: { $0.iptc[field].map(Self.pairedImportText) }) { continue }
            let candidate = source?.ownsEditorialField(field) == true ? stored.iptc[field] : legacy.iptc[field]
            let prior = priorValue(candidate) { $0.iptc[field] }
            if let candidate, candidate != prior,
               accept(field.title, before: prior.map(Self.pairedImportText),
                      after: Self.pairedImportText(candidate), includeEqual: true) {
                patch.iptc[field] = .set(candidate)
            }
        }

        let recipe = MetadataProjectionRecipe(patch: patch, creatorSequence: creators, readerVersion: .current,
                                              fractionalRating: fractionalRating, localized: languages)
        return (recipe, changes)
    }

    private static func pairedImportText(_ value: IPTCValue) -> String {
        switch value {
        case .text(let text): text
        case .list(let entries): entries.filter { !$0.isEmpty }.joined(separator: ", ")
        case .records(let records):
            records.map { record in
                record.fields.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { key, value in
                    let text = pairedImportText(value)
                    return text.isEmpty ? nil : "\(key.title): \(text)"
                }.joined(separator: " · ")
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }
}
