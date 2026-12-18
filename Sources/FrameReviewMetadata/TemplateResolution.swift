import Foundation

package struct EmbeddedTemplateInheritance {
    package let caption: Bool
    package let keywords: Bool
    package let editorial: Set<IPTCField>
    package let creatorIdentityAppend: IPTCValue?
    package let supplementalCategoryPositions: Bool
    package let protectedAppends: [IPTCField: IPTCValue]

    package init(caption: Bool, keywords: Bool, editorial: Set<IPTCField>, creatorIdentityAppend: IPTCValue?,
                 supplementalCategoryPositions: Bool, protectedAppends: [IPTCField: IPTCValue]) {
        self.caption = caption
        self.keywords = keywords
        self.editorial = editorial
        self.creatorIdentityAppend = creatorIdentityAppend
        self.supplementalCategoryPositions = supplementalCategoryPositions
        self.protectedAppends = protectedAppends
    }

    package var requiresReadablePacket: Bool { supplementalCategoryPositions || !protectedAppends.isEmpty }
}

/// Synchronous, operation-scoped facts. No file URL or descriptor crosses this boundary.
package struct TemplateImageSource {
    let filenameBase: String
    let isJPEG: Bool
    let isNEF: Bool
    let captureTime: () -> String?
    let editorialDate: () -> IPTCValue?
    let readValues: (EmbeddedTemplateInheritance) throws -> XMPMetadata
    let availableValues: () throws -> XMPMetadata?
    let reviewCaption: () throws -> String?

    package init(
        filenameBase: String, isJPEG: Bool, isNEF: Bool, captureTime: @escaping () -> String?,
        editorialDate: @escaping () -> IPTCValue?,
        readValues: @escaping (EmbeddedTemplateInheritance) throws -> XMPMetadata,
        availableValues: @escaping () throws -> XMPMetadata?, reviewCaption: @escaping () throws -> String?
    ) {
        self.filenameBase = filenameBase
        self.isJPEG = isJPEG
        self.isNEF = isNEF
        self.captureTime = captureTime
        self.editorialDate = editorialDate
        self.readValues = readValues
        self.availableValues = availableValues
        self.reviewCaption = reviewCaption
    }
}

extension MetadataRules {
    package static func resolvingTemplateActions(
        in patch: XMPPatch, packet: XMPPacket, before: XMPMetadata, sourceImage: TemplateImageSource?,
        fixedDateBirthClock: () -> String?, variableCaptureDayFallback: () -> String?,
        variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current,
        locale: Locale = .current, calendar: Calendar = .current,
        prefersNikonReviewCaption: Bool = false, hasOrderedBase: Bool = false
    ) throws -> XMPPatch {
        var output = patch
        output.captionPlacement = nil
        let replacements = patch.iptc
        let captureContext = metadataReaderVersion.usesSharedCaptureTemplates ? patch.captureTemplateContext : nil
        let variables = try patch.templateVariableReferences(version: metadataReaderVersion)
        let usesNativeVariables = patch.templateVariableStyle?.expandsAllMetadataFields == true
        let context = usesNativeVariables ? patch.templateVariableValues ?? [:] : [:]
        for name in variables.compactMap(\.requiredContextName).sorted() {
            guard let value = context[name], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw XMPStoreError.missingTemplateVariable(name)
            }
        }
        let usesSidecarOwnership = metadataReaderVersion.usesAuthoritativeSidecarFields
            || (metadataReaderVersion.usesAuthoritativeJPEGFields && sourceImage?.isJPEG == true)
        func canInheritEditorial(_ field: IPTCField) -> Bool {
            !hasOrderedBase && (!usesSidecarOwnership || !packet.ownsEditorialField(field))
        }
        // A template can ask for both date modes and capture variables. Read the clock at most once.
        var cachedCaptureTime: String??
        func captureTime() -> String? {
            if let clock = captureContext?.clock { return clock.captureTime }
            if let cachedCaptureTime { return cachedCaptureTime }
            let value = sourceImage?.captureTime()
            cachedCaptureTime = .some(value)
            return value
        }
        func photoDay() -> String? {
            captureContext?.clock?.captureDay ?? captureTime().map { String($0.prefix(10)) } ?? variableCaptureDayFallback()
        }
        if let dateSource = patch.dateCreatedSource {
            let field = IPTCField.dateCreated
            guard replacements[field] == nil, patch.iptcAppends[field] == nil else {
                throw XMPProperty(field.descriptor.property).unsupported
            }
            output.dateCreatedSource = nil
            switch dateSource {
            case .captureTime:
                if let clock = captureTime() {
                    output.iptc[field] = .set(.text(clock))
                }
            case .fixedDay(let day):
                guard XMPDateCreatedSource.isValidFixedDay(day) else { throw XMPProperty(field.descriptor.property).unsupported }
                let inheritsDate = !metadataReaderVersion.usesAuthoritativeSidecarFields || canInheritEditorial(field)
                let editorial = before.iptc[field] ?? (inheritsDate ? sourceImage?.editorialDate() : nil)
                let editorialText: String? = if case .text(let text)? = editorial { text } else { nil }
                let fallbackClock = if let clock = captureContext?.clock { clock.birthClock } else { fixedDateBirthClock() }
                let clock = XMPDateCreatedSource.clock(in: editorialText)
                    ?? XMPDateCreatedSource.clock(in: captureTime())
                    ?? fallbackClock
                output.iptc[field] = .set(.text(clock.map { day + "T" + $0 } ?? day))
            case .today:
                // An accepted transfer must carry a calendar day, so replay never depends on the current clock.
                throw XMPProperty(field.descriptor.property).unsupported
            }
        }
        func discardUnchangedAppends(_ template: inout XMPPatch) throws {
            var appends = template.iptcAppends
            for (field, value) in appends {
                let key = XMPProperty(field.descriptor.property)
                guard replacements[field] == nil else { throw key.unsupported }
                let previous = try before.iptc[field] ?? (hasOrderedBase ? nil : packet.editorialValue(field))
                let next = try XMPPacket.mergedEditorialAppend(
                    value, field: field, after: previous, metadataReaderVersion: metadataReaderVersion
                )
                if next == previous {
                    appends[field] = nil
                } else if hasOrderedBase, let next {
                    template.iptc[field] = .set(next)
                    appends[field] = nil
                }
            }
            template.iptcAppends = appends
        }
        if !usesNativeVariables {
            try discardUnchangedAppends(&output)
        }
        let addsCaption: Bool = if case .set(let text) = patch.caption { patch.captionPlacement != nil && !text.isEmpty }
                               else { false }
        let inheritsCaption = !hasOrderedBase && addsCaption && before.caption == nil && (!usesSidecarOwnership || !packet.owns(.caption))
        let inheritsNikonReviewCaption = inheritsCaption && prefersNikonReviewCaption &&
            sourceImage?.isNEF == true
        let inheritsKeywords: Bool
        if !hasOrderedBase, case .append = patch.keywords, sourceImage != nil {
            inheritsKeywords = try !packet.hasExplicitKeywords()
        } else {
            inheritsKeywords = false
        }
        let supplementalField = IPTCField.supplementalCategories
        let supplementalEdits = patch.supplementalCategoryEdits
        let currentSupplemental: IPTCValue?
        if supplementalEdits.isEmpty {
            currentSupplemental = nil
        } else {
            guard metadataReaderVersion.preservesSupplementalCategoryPositions,
                  replacements[supplementalField] == nil, patch.iptcAppends[supplementalField] == nil
            else { throw XMPProperty(supplementalField.descriptor.property).unsupported }
            currentSupplemental = hasOrderedBase ? before.iptc[supplementalField]
                : try packet.editorialValue(supplementalField, forEmbedding: true)
        }
        let inheritsSupplemental = !supplementalEdits.isEmpty && currentSupplemental == nil && canInheritEditorial(supplementalField)
        let embedded: XMPMetadata?
        var inheritedIPTC = Set(output.iptcAppends.keys.filter {
            before.iptc[$0] == nil && canInheritEditorial($0)
        })
        let usesCapturePlace = captureContext == nil && patch.usesCaptureLocationForVariables == true && variables.contains {
            $0.iptcField?.capturePlaceMember != nil
        }
        if usesCapturePlace, before.iptc[.locationCreated] == nil, canInheritEditorial(.locationCreated) {
            inheritedIPTC.insert(.locationCreated)
            for field in variables.compactMap(\.iptcField) where before.iptc[field] == nil && canInheritEditorial(field) {
                inheritedIPTC.insert(field)
            }
        }
        if inheritsSupplemental { inheritedIPTC.insert(supplementalField) }
        let needsEmbeddedVariableIPTC = variables.compactMap(\.iptcField).contains {
            if captureContext?.place != nil, $0.capturePlaceMember != nil { return false }
            guard before.iptc[$0] == nil, canInheritEditorial($0) else { return false }
            if replacements[$0] == nil { return true }
            if usesNativeVariables, case .set(.text(let text)) = replacements[$0] {
                return XMPPatch.containsTemplateVariable(text)
            }
            return false
        }
        let usesExistingCredit = if usesNativeVariables, case .set(let credit) = patch.credit {
            XMPPatch.containsTemplateVariable(credit)
        } else { patch.credit == .unchanged }
        let inheritsCredit = !hasOrderedBase && variables.contains(.credit) && usesExistingCredit && before.credit == nil
            && (!usesSidecarOwnership || !packet.owns(.credit))
        if let sourceImage, (inheritsCaption && !inheritsNikonReviewCaption) || inheritsKeywords || !inheritedIPTC.isEmpty {
            let protectsCreatorIdentity = metadataReaderVersion.protectsInheritedCreatorIdentityAppend
            // Accepted plans using readers 11–13 keep their original Creator Identity lookup.
            let creatorIdentityAppend = metadataReaderVersion.deduplicatesCreatorIdentityAppend &&
                !protectsCreatorIdentity && inheritedIPTC.contains(.creatorIdentity) ? output.iptcAppends[.creatorIdentity] : nil
            let protectedAppends = metadataReaderVersion.protectsInheritedEditorialAppends
                ? output.iptcAppends.filter { inheritedIPTC.contains($0.key) && (protectsCreatorIdentity || $0.key != .creatorIdentity) }
                : [:]
            let inheritance = EmbeddedTemplateInheritance(
                caption: inheritsCaption, keywords: inheritsKeywords, editorial: inheritedIPTC,
                creatorIdentityAppend: creatorIdentityAppend, supplementalCategoryPositions: inheritsSupplemental,
                protectedAppends: protectedAppends
            )
            embedded = try sourceImage.readValues(inheritance)
        } else if let sourceImage, needsEmbeddedVariableIPTC || inheritsCredit {
            embedded = try sourceImage.availableValues()
        } else {
            embedded = nil
        }
        if output.templateVariableStyle != nil {
            let needsCaptureDay = variables.contains {
                switch $0 {
                case .captureDay, .captureMonth, .captureYear, .captureDate, .dateSort: true
                case .captureShortDate: variableCaptureShortDate == nil
                default: false
                }
            }
            let day = needsCaptureDay ? context["capturedate"] ?? photoDay() : nil
            let shortDate = captureContext?.clock?.shortCaptureDay ?? variableCaptureShortDate
                ?? (variables.contains(.captureShortDate) ? XMPDateCreatedSource.shortCaptureDay(day, locale: locale, calendar: calendar) : nil)
            let editorialDate: String?
            if variables.contains(where: \.usesEditorialDate) {
                let field = IPTCField.dateCreated
                let change = usesNativeVariables ? .unchanged : output.iptc[field] ?? .unchanged
                switch change {
                case .set(.text(let date)): editorialDate = date
                case .unchanged:
                    let stored = before.iptc[field] ?? (canInheritEditorial(field) ? sourceImage?.editorialDate() : nil)
                    if case .text(let date)? = stored { editorialDate = date }
                    else { editorialDate = day ?? photoDay() }
                default: editorialDate = nil
                }
            } else {
                editorialDate = nil
            }
            let inheritedCredit = before.credit ?? (inheritsCredit ? embedded?.credit : nil)
            let existingPlace = usesCapturePlace ? before.iptc[.locationCreated] ?? (canInheritEditorial(.locationCreated)
                ? embedded?.iptc[.locationCreated] : nil) : nil
            let authoredPlace = usesCapturePlace || captureContext != nil ? output.iptc[.locationCreated] : nil
            var values = MetadataRules.templateVariableValues(
                variables, replacements: usesNativeVariables ? [:] : replacements, sidecar: before, embedded: embedded,
                canInheritEditorial: canInheritEditorial, captureDay: day, shortCaptureDate: shortDate, editorialDate: editorialDate,
                filenameBase: captureContext?.filenameBase ?? sourceImage?.filenameBase,
                credit: usesNativeVariables ? inheritedCredit : patch.credit.apply(to: inheritedCredit)
            )
            for variable in variables {
                guard let field = variable.iptcField, let member = field.capturePlaceMember else { continue }
                if let captureContext, captureContext.place != nil {
                    values[variable] = captureContext.locationValue(for: field, replacement: usesNativeVariables ? nil : replacements[field],
                                                                    replacementPlace: usesNativeVariables ? nil : authoredPlace)
                } else if usesNativeVariables {
                    if let text = existingPlace?.capturePlaceText(member) { values[variable] = text }
                } else if usesCapturePlace, replacements[field] == nil {
                    let place = (authoredPlace ?? .unchanged).apply(to: existingPlace)
                    if let text = place?.capturePlaceText(member) { values[variable] = text }
                    else if authoredPlace == .clear { values[variable] = nil }
                }
            }
            if usesNativeVariables {
                for variable in variables {
                    if let name = variable.contextName, let value = context[name] { values[variable] = value }
                }
                try MetadataRules.expandFrameReviewTemplateVariables(
                    in: &output, variables: variables, inherited: values, capturePlace: authoredPlace,
                    capturePlaceFallback: captureContext.map { $0.place?.legacy ?? [:] }, version: metadataReaderVersion
                )
            } else {
                try output.expandTemplateVariables(values, version: metadataReaderVersion)
            }
        }
        if usesNativeVariables {
            try discardUnchangedAppends(&output)
        }
        if !supplementalEdits.isEmpty {
            let existing = currentSupplemental ?? (inheritsSupplemental ? embedded?.iptc[supplementalField] : nil)
            output.iptc[supplementalField] = try MetadataRules.supplementalCategoryChanges(output.supplementalCategoryEdits, after: existing)
            output.supplementalCategoryEdits = [:]
        }
        if let placement = patch.captionPlacement, case .set(let text) = output.caption {
            if text.isEmpty {
                output.caption = .unchanged
            } else {
                let inheritedCaption: String? = if inheritsNikonReviewCaption, let sourceImage {
                    try sourceImage.reviewCaption()
                } else if inheritsCaption {
                    embedded?.caption
                } else {
                    nil
                }
                let oldCaption = before.caption ?? inheritedCaption ?? ""
                output.caption = .set(placement == .prefix ? text + oldCaption : oldCaption + text)
            }
        }
        if hasOrderedBase, case .append(let additions) = output.keywords {
            output.keywords = .replace(before.keywords + additions)
        } else if inheritsKeywords, let embedded, case .append(let appendedKeywords) = output.keywords {
            output.keywords = .replace(embedded.keywords + appendedKeywords)
        }
        if let embedded, !inheritedIPTC.isEmpty {
            for (field, addition) in output.iptcAppends where inheritedIPTC.contains(field) {
                guard let inherited = embedded.iptc[field] else { continue }
                let joined = try XMPPacket.mergedEditorialAppend(
                    addition, field: field, after: inherited, metadataReaderVersion: metadataReaderVersion
                )
                if joined != inherited { output.iptcAppends[field] = joined }
                else { output.iptcAppends[field] = nil }
            }
        }
        if let captureContext {
            let withGPS = output.iptc.merging(captureContext.gps) { authored, _ in authored }
            output.iptc = CaptureTemplatePlace.projecting(withGPS, authored: Set(replacements.keys), in: captureContext)
        }
        output.captureTemplateContext = nil
        output.usesCaptureLocationForVariables = nil
        return output
    }
}
