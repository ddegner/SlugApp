import Foundation

/// Resolve edits once per capture. Core supplies native readback for the final comparison.
package enum MetadataRules {
    /// Only literal edits can use the newest packet after an outside change.
    /// Compare stored values and explicit clears, never rounded or inherited display values.
    package static func matchesEditedFields(
        _ patch: XMPPatch, baseline snapshot: XMPSnapshot, packet: XMPPacket, current: XMPSnapshot
    ) -> Bool {
        let latest = current.metadata
        let old = snapshot.metadata
        if patch.rating != .unchanged && old.ratingText != latest.ratingText { return false }
        if patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil {
            guard snapshot.hasExplicitLabel == current.hasExplicitLabel, old.label == latest.label,
                  old.iptc[.photoMechanicColorClass] == latest.iptc[.photoMechanicColorClass] else { return false }
        }
        if patch.caption != .unchanged && old.caption != latest.caption { return false }
        if patch.headline != .unchanged && old.headline != latest.headline { return false }
        if patch.credit != .unchanged && old.credit != latest.credit { return false }
        if patch.copyright != .unchanged && old.copyright != latest.copyright { return false }
        if patch.keywords != .unchanged && (snapshot.hasExplicitKeywords != current.hasExplicitKeywords
            || old.keywords != latest.keywords) { return false }
        for field in patch.iptc.keys {
            // A packed tag or an unreadable field needs an exact baseline.
            guard old.iptc[field] == latest.iptc[field],
                  old.iptc[field] != nil || (!packet.ownsEditorialField(field) && field != .photoMechanicTag)
            else { return false }
        }
        return true
    }

    package static func validateEmbeddedAuthority(_ recipe: MetadataProjectionRecipe, sidecar: XMPPacket) throws {
        if ownsEditedFields(recipe, packet: sidecar) { throw XMPStoreError.sidecarOverridesEmbeddedMetadata }
    }

    package static func ownsEditedFields(
        _ recipe: MetadataProjectionRecipe, packet: XMPPacket, values: XMPMetadata = XMPMetadata()
    ) -> Bool {
        let patch = recipe.patch
        let fields: [(edited: Bool, key: XMPProperty, present: Bool)] = [
            (patch.rating != .unchanged || recipe.fractionalRating != nil, .rating, values.hasExplicitRating),
            (patch.label != .unchanged, .label, values.label != nil),
            (patch.caption != .unchanged, .caption, values.caption != nil),
            (patch.headline != .unchanged, .headline, values.headline != nil),
            (patch.keywords != .unchanged, .keywords, !values.keywords.isEmpty),
            (patch.creator != .unchanged || recipe.creatorSequence != nil, .creator, values.creator != nil),
            (patch.credit != .unchanged, .credit, values.credit != nil),
            (patch.copyright != .unchanged, .copyright, values.copyright != nil),
        ]
        let ownsLocalizedField = recipe.localized?.contains { property in
            switch property.field {
            case .caption: packet.owns(.caption) || values.caption != nil
            case .copyright: packet.owns(.copyright) || values.copyright != nil
            case .editorial(let field): packet.ownsEditorialField(field) || values.iptc[field] != nil
            }
        } == true
        return fields.contains { $0.edited && ($0.present || packet.owns($0.key)) }
            || patch.iptc.keys.contains { packet.ownsEditorialField($0) || values.iptc[$0] != nil }
            || (patch.iptc[.photoMechanicColorClass] != nil && (packet.owns(.label) || values.label != nil))
            || (patch.iptc[.photoMechanicTag] != nil && packet.photoMechanicReviewTag() != nil)
            || ownsLocalizedField
    }

    package static func captureClears(in patch: XMPPatch) -> XMPPatch {
        var normalized = patch
        if patch.rating == .clear { normalized.rating = .set(0) }
        if patch.keywords == .clear { normalized.keywords = .replace([]) }
        for field in [\XMPPatch.caption, \.headline, \.creator, \.credit, \.copyright] where patch[keyPath: field] == .clear {
            normalized[keyPath: field] = .set("")
        }
        return normalized
    }

    package static func resolvedProjection(
        _ authored: XMPPatch, snapshot: XMPSnapshot, creatorSequence: [String]?, readerVersion: ImageMetadataReaderVersion,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = []
    ) -> MetadataProjectionRecipe {
        let values = snapshot.metadata
        // Only project fields owned by this edit. Existing metadata elsewhere in the sidecar is
        // independent of the operation, and append must not run separately against every image.
        var literal = XMPPatch()
        if authored.rating != .unchanged { literal.rating = .set(values.rating ?? 0) }
        if authored.keywords != .unchanged, snapshot.hasExplicitKeywords { literal.keywords = .replace(values.keywords) }
        if authored.label != .unchanged { literal.label = values.label.map(XMPChange.set) ?? .clear }
        let textFields: [(WritableKeyPath<XMPPatch, XMPChange<String>>, KeyPath<XMPMetadata, String?>)] = [
            (\.caption, \.caption), (\.headline, \.headline), (\.creator, \.creator),
            (\.credit, \.credit), (\.copyright, \.copyright)
        ]
        for (edit, value) in textFields where authored[keyPath: edit] != .unchanged {
            literal[keyPath: edit] = .set(values[keyPath: value] ?? "")
        }
        for field in Set(authored.iptc.keys).union(authored.iptcAppends.keys) {
            literal.iptc[field] = values.iptc[field].map(XMPChange.set) ?? .clear
        }
        return MetadataProjectionRecipe(patch: literal, creatorSequence: creatorSequence, readerVersion: readerVersion,
                                        fractionalRating: fractionalRating, localized: localized)
    }

    package static func supplementalCategoryChanges(
        _ edits: [SupplementalCategorySlot: XMPChange<String>], after existing: IPTCValue?
    ) throws -> XMPChange<IPTCValue> {
        let field = IPTCField.supplementalCategories
        let key = XMPProperty(field.descriptor.property)
        guard case .list(let stored) = existing ?? .list([]) else { throw key.unsupported }
        // A legacy blank must keep its position when the resulting list is written to XMP.
        let original = stored.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? SupplementalCategorySlot.blank : $0
        }
        var values = original
        var newlyCleared = Set<Int>()
        for slot in SupplementalCategorySlot.allCases {
            let index = slot.rawValue - 1
            switch edits[slot] ?? .unchanged {
            case .unchanged:
                break
            case .clear:
                if values.indices.contains(index), values[index] != SupplementalCategorySlot.blank {
                    values[index] = SupplementalCategorySlot.blank
                    newlyCleared.insert(index)
                }
            case .set(let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw key.unsupported }
                if values.count <= index {
                    values.append(contentsOf: repeatElement(SupplementalCategorySlot.blank, count: index + 1 - values.count))
                }
                values[index] = text
            }
        }
        // Drop a newly cleared suffix, while preserving every slot before an untouched later value.
        while newlyCleared.contains(values.count - 1) { values.removeLast() }
        return values == original ? .unchanged : .set(.list(values))
    }

    package static func templateVariableValues(
        _ variables: Set<PhotoMechanicTemplateVariables.Variable>, replacements: [IPTCField: XMPChange<IPTCValue>],
        sidecar: XMPMetadata, embedded: XMPMetadata?, canInheritEditorial: (IPTCField) -> Bool,
        captureDay: String?, shortCaptureDate: String?,
        editorialDate: String?, filenameBase: String?, credit: String?
    ) -> [PhotoMechanicTemplateVariables.Variable: String] {
        let dayParts: [Substring] = if let day = captureDay, XMPDateCreatedSource.isValidFixedDay(day) {
            day.split(separator: "-")
        } else {
            []
        }
        return variables.reduce(into: [:]) { values, variable in
            if let field = variable.iptcField {
                let persisted = sidecar.iptc[field] ?? (canInheritEditorial(field) ? embedded?.iptc[field] : nil)
                let value = (replacements[field] ?? .unchanged).apply(to: persisted)
                if case .text(let text)? = value { values[variable] = text }
                return
            }
            switch variable {
            case .credit: values[variable] = credit
            case .captureYear where dayParts.count == 3: values[variable] = String(dayParts[0])
            case .captureMonth where dayParts.count == 3: values[variable] = String(dayParts[1])
            case .captureDay where dayParts.count == 3: values[variable] = String(dayParts[2])
            case .captureShortDate: values[variable] = shortCaptureDate
            case .captureDate: values[variable] = captureDay
            case .dateSort: values[variable] = captureDay?.replacingOccurrences(of: "-", with: "")
            case .editorialDate(let part): values[variable] = editorialComponent(part, in: editorialDate)
            case .filenameBase: values[variable] = filenameBase
            default: break
            }
        }
    }

    package static func expandFrameReviewTemplateVariables(
        in patch: inout XMPPatch, variables: Set<PhotoMechanicTemplateVariables.Variable>,
        inherited: [PhotoMechanicTemplateVariables.Variable: String], capturePlace: XMPChange<IPTCValue>? = nil,
        capturePlaceFallback: [IPTCField: String]? = nil,
        version: ImageMetadataReaderVersion
    ) throws {
        typealias Variable = PhotoMechanicTemplateVariables.Variable
        guard let style = patch.templateVariableStyle else { return }
        let authored = patch
        var resolved: [Variable: String?] = [:]
        var visiting: [Variable] = []
        var resolvedEditorialFields: [IPTCField: String] = [:]
        var resolvedCredit: String?

        func resolve(_ variable: Variable) throws -> String? {
            if let value = resolved[variable] { return value }
            if let cycle = visiting.firstIndex(of: variable) {
                if authored.usesCaptureLocationForVariables == true || capturePlaceFallback != nil {
                    let fields = visiting[cycle...].compactMap { member -> String? in
                        if member == .credit { return "Credit" }
                        if member.usesEditorialDate { return IPTCField.dateCreated.title }
                        return member.iptcField?.title
                    }
                    throw XMPStoreError.circularIngestFields(Array(Set(fields)).sorted())
                }
                throw XMPStoreError.recursiveTemplateVariable
            }
            visiting.append(variable)
            defer { visiting.removeLast() }

            func expand(_ text: String, field: String) throws -> String {
                try PhotoMechanicTemplateVariables.expand(text, field: field, style: style) { dependency in
                    // A field referring to itself uses its original value, including other parts of the same date.
                    if dependency == variable || (variable.usesEditorialDate && dependency.usesEditorialDate) {
                        return inherited[dependency]
                    }
                    return try resolve(dependency)
                }
            }

            var value = inherited[variable]
            if let field = variable.iptcField, let change = authored.iptc[field] {
                switch change {
                case .set(.text(let text)):
                    value = try expand(text, field: field.title)
                    resolvedEditorialFields[field] = value
                case .clear: value = nil
                default: break
                }
            } else if let member = variable.iptcField?.capturePlaceMember, let capturePlace {
                switch capturePlace {
                case .set(let place):
                    if let text = place.capturePlaceText(member) {
                        value = try expand(text, field: IPTCField.locationCreated.title)
                    } else if let capturePlaceFallback, let field = variable.iptcField {
                        value = capturePlaceFallback[field]
                    }
                case .clear: value = nil
                case .unchanged: break
                }
            } else if variable == .credit {
                switch authored.credit {
                case .set(let text):
                    value = try expand(text, field: "Credit")
                    resolvedCredit = value
                case .clear: value = nil
                case .unchanged: break
                }
            } else if case .editorialDate(let part) = variable, let change = authored.iptc[.dateCreated] {
                switch change {
                case .set(.text(let text)):
                    let date = try resolvedEditorialFields[.dateCreated] ?? expand(text, field: IPTCField.dateCreated.title)
                    resolvedEditorialFields[.dateCreated] = date
                    value = editorialComponent(part, in: date)
                case .clear: value = nil
                default: break
                }
            }
            resolved.updateValue(value, forKey: variable)
            return value
        }

        for variable in variables { _ = try resolve(variable) }
        try patch.expandTemplateVariables(resolved.compactMapValues { $0 }, version: version)
        // Keep the exact values used by other fields, without reinterpreting their substitutions.
        if let resolvedCredit { patch.credit = .set(resolvedCredit) }
        var replacements = patch.iptc
        for (field, value) in resolvedEditorialFields {
            replacements[field] = .set(.text(value))
        }
        patch.iptc = replacements
    }

    static func editorialComponent(
        _ part: PhotoMechanicTemplateVariables.EditorialDatePart, in date: String?
    ) -> String? {
        guard case .set(let compact) = IPTCLegacyDate.project(date).date else { return nil }
        let year = compact.prefix(4)
        let month = compact.dropFirst(4).prefix(2)
        let day = compact.suffix(2)
        switch part {
        case .date: return month == "00" || day == "00" ? nil : compact
        case .day: return day == "00" ? nil : Int(day).map(String.init)
        case .dayPadded: return day == "00" ? nil : String(day)
        case .month: return month == "00" ? nil : Int(month).map(String.init)
        case .monthPadded: return month == "00" ? nil : String(month)
        case .monthName, .monthNameShort:
            guard let index = Int(month), (1...12).contains(index) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: "en_US_POSIX")
            return (part == .monthName ? calendar.monthSymbols : calendar.shortMonthSymbols)[index - 1]
        case .yearShort: return String(year.suffix(2))
        case .year: return String(year)
        }
    }

    package static func verifyEffectiveEmbedding(
        _ recipe: MetadataProjectionRecipe, embedded: XMPMetadata, effective: XMPMetadata
    ) throws {
        let patch = recipe.patch
        let textFields: [(Bool, KeyPath<XMPMetadata, String?>)] = [
            (patch.label != .unchanged, \.label),
            (patch.caption != .unchanged, \.caption), (patch.headline != .unchanged, \.headline),
            (patch.creator != .unchanged || recipe.creatorSequence != nil, \.creator),
            (patch.credit != .unchanged, \.credit), (patch.copyright != .unchanged, \.copyright),
        ]
        let textMatches = textFields.allSatisfy { changed, path in
            !changed || (embedded[keyPath: path] ?? "") == (effective[keyPath: path] ?? "")
        }
        func normalized(_ value: IPTCValue?) -> IPTCValue? {
            switch value {
            case .text(let text) where text.isEmpty: nil
            case .list(let values) where values.isEmpty: nil
            case .records(let values) where values.isEmpty: nil
            default: value
            }
        }
        guard textMatches,
              patch.iptc.keys.allSatisfy({ normalized(embedded.iptc[$0]) == normalized(effective.iptc[$0]) }),
              patch.keywords == .unchanged || embedded.keywords == effective.keywords,
              patch.rating == .unchanged || embedded.rating == effective.rating,
              recipe.fractionalRating == nil || embedded.fractionalRating == effective.fractionalRating else {
            throw XMPStoreError.ineffectiveEmbeddedMetadata
        }
    }

    package static func validateLiteralRecipe(_ recipe: MetadataProjectionRecipe) throws {
        let patch = recipe.patch
        guard patch.captionPlacement == nil, patch.dateCreatedSource == nil, patch.templateVariableStyle == nil,
              patch.iptcAppends.isEmpty, patch.supplementalCategoryEdits.isEmpty else { throw XMPStoreError.invalidPacket }
        if case .append = patch.keywords { throw XMPStoreError.invalidPacket }
    }
}
