import Foundation
import FrameReviewCore

struct ReviewCustomSortPreset: Codable, Equatable, Identifiable, Sendable {
    let slot: Int
    var name: String
    var primary: String
    var secondary = ""
    var reverseSecondary = false

    var id: Int { slot }

    static let fileSize = Self(slot: 4, name: "File Size", primary: "{filesize}")

    static let defaults = [
        Self(slot: 1, name: "File Type", primary: "{type}"),
        Self(slot: 2, name: "Camera Serial Number", primary: "{serial}"),
        Self(slot: 3, name: "Tag and Color Class", primary: "{tag}", secondary: "{colorclass}"),
        fileSize,
        Self(slot: 5, name: "Sound", primary: "{sound}"),
        Self(slot: 6, name: "Crop", primary: "{hascrop}"),
        Self(slot: 7, name: "Width", primary: "{width}"),
        Self(slot: 8, name: "Height", primary: "{height}"),
        Self(slot: 9, name: "Lens", primary: "{lens}"),
        Self(slot: 10, name: "ISO", primary: "{iso}")
    ]

    func hasSameOrdering(as other: Self) -> Bool {
        slot == other.slot && primary == other.primary && secondary == other.secondary &&
            reverseSecondary == other.reverseSecondary
    }

    func compiled() throws -> ReviewCustomSort {
        guard (1...Self.defaults.count).contains(slot) else { throw ReviewCustomSortError.invalidSlot }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ReviewCustomSortError.invalidName
        }
        let secondaryPattern = secondary.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ReviewCustomSort(
            primary: ReviewSortPattern(primary),
            secondary: secondaryPattern.isEmpty ? nil : ReviewSortPattern(secondaryPattern),
            reverseSecondary: reverseSecondary,
            stockSlot: hasSameOrdering(as: Self.defaults[slot - 1]) ? slot : nil
        )
    }
}

enum ReviewCustomSortError: LocalizedError, Equatable {
    case invalidSlot, invalidName, invalidPattern
    case unknownVariable(String), unsupportedModifier(String)

    var errorDescription: String? {
        switch self {
        case .invalidSlot: "Choose one of the ten sort slots."
        case .invalidName: "Enter a sort name without line breaks or control characters."
        case .invalidPattern: "Enter at least one sort variable in braces."
        case .unknownVariable(let variable): "Unknown sort variable {\(variable)}."
        case .unsupportedModifier(let modifier): "Unsupported sort variable modifier \(modifier)."
        }
    }
}

struct ReviewCustomSort: Sendable {
    struct Keys: Equatable, Sendable {
        fileprivate let primary: ReviewSortValue?
        fileprivate let secondary: ReviewSortValue?
    }

    struct Row: Sendable {
        let id: String
        let filename: String
        let keys: Keys

        init(capture: PhotoCapture, keys: Keys) {
            id = capture.id
            filename = capture.filename
            self.keys = keys
        }
    }

    private let primary: ReviewSortPattern
    private let secondary: ReviewSortPattern?
    private let reverseSecondary: Bool
    private let variables: Set<ReviewSortVariable>
    private let stockSlot: Int?
    private var serverPath: [String]?

    /// The shared folder is / in the server browser. Capture URLs contain
    /// opaque keys, and the host's filesystem path stays on the host.
    func inServerFolder(_ path: [String]) -> Self {
        var sort = self
        sort.serverPath = path
        return sort
    }

    fileprivate init(primary: ReviewSortPattern, secondary: ReviewSortPattern?, reverseSecondary: Bool, stockSlot: Int?) {
        self.primary = primary
        self.secondary = secondary
        self.reverseSecondary = reverseSecondary
        self.stockSlot = stockSlot
        variables = primary.variables.union(secondary?.variables ?? [])
    }

    var needsCaptureDate: Bool {
        variables.contains(.file(.captureDate)) || variables.contains(.file(.captureTime)) ||
            variables.contains(.file(.captureDaySortable))
    }

    var needsCameraFacts: Bool { variables.contains { if case .camera = $0 { true } else { false } } }
    var needsEditorialMetadata: Bool { variables.contains { if case .editorial = $0 { true } else { false } } }
    var needsMarks: Bool { variables.contains { if case .mark = $0 { true } else { false } } }
    var needsCrop: Bool { variables.contains(.crop) }

    func remoteSortProblem(cameraInfo: Bool, cropInfo: Bool) -> String? {
        if !cameraInfo && (needsCameraFacts || needsCaptureDate) {
            return "Update Slug Server to sort by camera data, dimensions or capture time."
        }
        if needsCrop && !cropInfo { return "Update Slug Server to sort by crop." }
        return nil
    }

    func readCameraFacts(for capture: PhotoCapture) async -> ReviewSortCameraFacts? {
        guard needsCameraFacts else { return nil }
        let source = imageFactsSource(for: capture)
        return await ReviewSortCameraFacts.read(from: source.url, usesEXIFOrientation: stockSlot == 7 || stockSlot == 8)
    }

    func cameraFacts(from remote: RemoteCameraFacts) -> ReviewSortCameraFacts? {
        ReviewSortCameraFacts.make(from: CaptureImageFacts(remote: remote), usesEXIFOrientation: stockSlot == 7 || stockSlot == 8)
    }

    func imageFactsSource(for capture: PhotoCapture) -> PhotoFile {
        let primary = capture.primary
        guard primary.kind == .raw else { return primary }
        return stockJPEG(for: capture) ?? primary
    }

    var prefersPairedJPEG: Bool {
        // User expressions always address the primary image.
        switch stockSlot {
        case 1, 2, 4, 7, 8, 9, 10: true
        default: false
        }
    }

    private func stockJPEG(for capture: PhotoCapture) -> PhotoFile? {
        guard prefersPairedJPEG, let raster = capture.raster else { return nil }
        return PhotoFile.Kind.isJPEGExtension(raster.url.pathExtension) ? raster : nil
    }

    func keys(
        for capture: PhotoCapture,
        metadata: XMPMetadata? = nil,
        camera: ReviewSortCameraFacts? = nil,
        captureDate: Date? = nil,
        rating: Int? = 0,
        label: LocalLabel? = LocalLabel.none,
        tagged: Bool? = false,
        hasCrop: Bool? = nil,
        portableLabel: String? = nil
    ) -> Keys {
        func value(for variable: ReviewSortVariable) -> ReviewSortValue? {
            switch variable {
            case .file(.type) where stockSlot == 1 && stockJPEG(for: capture) != nil: .text("JPEG")
            case .file(.fileSize) where stockSlot == 4: .number(Decimal(imageFactsSource(for: capture).bytes))
            case .file(let field): field.value(for: capture, captureDate: captureDate, serverPath: serverPath)
            case .camera(let field): camera?[field]
            case .editorial(let field): field.value(in: metadata)
            case .mark(.rating): rating.map { .number(Decimal($0)) }
            case .mark(.className): label.flatMap { $0 == .none ? nil : .text($0.title) }
            case .mark(.label): .textValue(portableLabel ?? label?.portableValue)
            case .mark(.classNumber): label.map { .number(Decimal($0.photoMechanicClass)) }
            case .mark(.tag): tagged.map { .number(Decimal($0 ? 1 : 0)) }
            case .crop: hasCrop.map { .number(Decimal($0 ? 1 : 0)) }
            }
        }
        return Keys(primary: primary.value(for: value), secondary: secondary?.value(for: value))
    }

    func ordered(_ rows: [Row]) -> [String] {
        rows.sorted { lhs, rhs in
            let primary = ReviewSortValue.compare(lhs.keys.primary, rhs.keys.primary)
            if primary != .orderedSame { return primary == .orderedAscending }
            let secondary = ReviewSortValue.compare(lhs.keys.secondary, rhs.keys.secondary)
            if secondary != .orderedSame {
                return secondary == (reverseSecondary ? .orderedDescending : .orderedAscending)
            }
            let filename = lhs.filename.localizedStandardCompare(rhs.filename)
            if filename != .orderedSame { return filename == .orderedAscending }
            if lhs.filename != rhs.filename { return lhs.filename < rhs.filename }
            return lhs.id < rhs.id
        }.map(\.id)
    }
}

private enum ReviewSortValue: Equatable, Sendable {
    case number(Decimal)
    case text(String)
    case day(Date)

    var text: String {
        switch self {
        case .number(let value): value.description
        case .text(let value): value
        case .day(let value): value.formatted(
            Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash)
        )
        }
    }

    static func compare(_ lhs: Self?, _ rhs: Self?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedAscending
        case (_, nil): .orderedDescending
        case (.number(let a)?, .number(let b)?): compareComparable(a, b)
        case (.day(let a)?, .day(let b)?): compareComparable(a, b)
        case (let a?, let b?): a.text.localizedStandardCompare(b.text)
        }
    }

    static func textValue(_ raw: String?) -> Self? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return .text(value)
    }

    private static func compareComparable<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs < rhs { return .orderedAscending }
        return rhs < lhs ? .orderedDescending : .orderedSame
    }
}

private struct ReviewSortPattern: Sendable {
    private enum Part: Sendable {
        case literal(String)
        case variable(ReviewSortVariable, PhotoMechanicVariableSubstring)
    }

    private let parts: [Part]
    let variables: Set<ReviewSortVariable>

    init(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ReviewCustomSortError.invalidPattern
        }
        var parts: [Part] = []
        var variables = Set<ReviewSortVariable>()
        var cursor = text.startIndex
        for match in text.matches(of: #/\{([^{}\r\n]+)\}|[{}]/#) {
            guard let spelling = match.1 else { throw ReviewCustomSortError.invalidPattern }
            if cursor < match.range.lowerBound {
                parts.append(.literal(String(text[cursor..<match.range.lowerBound])))
            }
            let separator = spelling.firstIndex(of: ":") ?? spelling.endIndex
            let name = spelling[..<separator].lowercased()
            guard let variable = ReviewSortVariable.aliases[name] else { throw ReviewCustomSortError.unknownVariable(name) }
            let suffix = spelling[separator...]
            guard let modifier = PhotoMechanicVariableSubstring(suffix: suffix) else {
                throw ReviewCustomSortError.unsupportedModifier(String(suffix))
            }
            parts.append(.variable(variable, modifier))
            variables.insert(variable)
            cursor = match.range.upperBound
        }
        guard !variables.isEmpty else { throw ReviewCustomSortError.invalidPattern }
        if cursor < text.endIndex { parts.append(.literal(String(text[cursor...]))) }
        self.parts = parts
        self.variables = variables
    }

    func value(for resolve: (ReviewSortVariable) -> ReviewSortValue?) -> ReviewSortValue? {
        if parts.count == 1, case .variable(let variable, let modifier) = parts[0] {
            return resolve(variable).flatMap(modifier.applying)
        }
        var foundValue = false
        var text = ""
        for part in parts {
            switch part {
            case .literal(let piece): text += piece
            case .variable(let variable, let modifier):
                if let value = resolve(variable).flatMap(modifier.applying) {
                    text += value.text
                    foundValue = true
                }
            }
        }
        return foundValue ? ReviewSortValue.textValue(text) : nil
    }
}

private extension PhotoMechanicVariableSubstring {
    func applying(to value: ReviewSortValue) -> ReviewSortValue? {
        isIdentity ? value : .textValue(applying(to: value.text))
    }
}

private enum ReviewSortVariable: Hashable, Sendable {
    case file(File)
    case camera(Camera)
    case editorial(Editorial)
    case mark(Mark)
    case crop

    enum File: Hashable, Sendable {
        case filename, filenameBase, type, fileSize, modifiedDate, modifiedTime
        case captureDate, captureTime, captureDaySortable, sound, folder, folderPath, path

        func value(for capture: PhotoCapture, captureDate: Date?, serverPath: [String]?) -> ReviewSortValue? {
            switch self {
            case .filename: .text(capture.filename)
            case .filenameBase: .text(capture.storageStem)
            case .type: .text(capture.formatLabel)
            case .fileSize: .number(Decimal(capture.primary.bytes))
            case .modifiedDate: capture.primary.modified.map { .day(Calendar.current.startOfDay(for: $0)) }
            case .modifiedTime: capture.primary.modified.map(Self.timeOfDay)
            case .captureDate, .captureDaySortable:
                captureDate.map { .day(Calendar.current.startOfDay(for: $0)) }
            case .captureTime: captureDate.map(Self.timeOfDay)
            case .sound: .number(Decimal(capture.files.contains { $0.kind == .audio } ? 1 : 0))
            case .folder: .text(serverPath.map { $0.last ?? "/" } ?? capture.directory.lastPathComponent)
            case .folderPath: .text(serverPath.map(ServerFolder.pathText) ?? capture.directory.path)
            case .path: .text(serverPath.map { ServerFolder.pathText($0 + [capture.filename]) } ?? capture.primary.url.path)
            }
        }

        private static func timeOfDay(_ date: Date) -> ReviewSortValue {
            .text(date.formatted(Date.ISO8601FormatStyle(timeZone: .current)
                .time(includingFractionalSeconds: true).timeSeparator(.colon)))
        }
    }

    enum Camera: Hashable, Sendable {
        case serial, width, height, iso, focalLength, lensModel, aperture, shutter
        case make, model, exposureBias, pixels, maxDimension, aspectRatio
    }

    enum Editorial: Hashable, Sendable {
        case caption, headline, keywords, creator, credit, copyright, iptc(IPTCField)

        func value(in metadata: XMPMetadata?) -> ReviewSortValue? {
            guard let metadata else { return nil }
            switch self {
            case .caption: return .textValue(metadata.caption)
            case .headline: return .textValue(metadata.headline)
            case .keywords: return .textValue(metadata.keywords.joined(separator: ", "))
            case .creator: return .textValue(metadata.creator)
            case .credit: return .textValue(metadata.credit)
            case .copyright: return .textValue(metadata.copyright)
            case .iptc(let field):
                guard let value = metadata.iptc[field] else { return nil }
                if field.kind == .integer, case .text(let text) = value, let number = Int64(text) {
                    return .number(Decimal(number))
                }
                return .textValue(Self.flatten(value))
            }
        }

        private static func flatten(_ value: IPTCValue) -> String {
            switch value {
            case .text(let value): value
            case .list(let values): values.joined(separator: ", ")
            case .records(let records): records.map { record in
                record.fields.sorted { $0.key.rawValue < $1.key.rawValue }
                    .map { flatten($0.value) }.joined(separator: " · ")
            }.joined(separator: " / ")
            }
        }
    }

    enum Mark: Hashable, Sendable {
        case rating, label, className, classNumber, tag
    }

    static let aliases: [String: Self] = {
        var aliases: [String: Self] = [:]
        for field in IPTCField.allCases {
            aliases[field.rawValue.lowercased()] = .editorial(.iptc(field))
        }
        let entries: [(Self, String)] = [
            (.file(.filename), "filename file"), (.file(.filenameBase), "filenamebase fbas"),
            (.file(.type), "type"), (.file(.fileSize), "filesize size"),
            (.file(.modifiedDate), "moddate mdat moddatesort mdts"),
            (.file(.modifiedTime), "modtime mtim modtimesort mtms"),
            (.file(.captureDate), "date shot"), (.file(.captureTime), "time timesort tims timesortdash tmsd timesortlong tmsl"),
            (.file(.captureDaySortable), "datesort dats datesortdash dtsd"),
            (.file(.sound), "sound snd"), (.file(.folder), "folder fldr"),
            (.file(.folderPath), "folderpath fpth"), (.file(.path), "path"),
            (.camera(.serial), "serialnum serial snum"), (.camera(.width), "width w x"),
            (.camera(.height), "height h y"), (.camera(.iso), "iso"),
            (.camera(.focalLength), "lens focallength"), (.camera(.lensModel), "lenstype lt"),
            (.camera(.aperture), "aperture f"), (.camera(.shutter), "shutter ss"),
            (.camera(.make), "make"), (.camera(.model), "model modl"),
            (.camera(.exposureBias), "comp"), (.camera(.pixels), "pixels pxls"),
            (.camera(.maxDimension), "maxdim maxd"), (.camera(.aspectRatio), "aspect aspt"),
            (.mark(.rating), "rating stars rate numstars num*"), (.mark(.label), "label labl"),
            (.mark(.className), "colorclass color colr"),
            (.mark(.classNumber), "colorclassval colorval clrv"), (.mark(.tag), "tag"),
            (.crop, "hascrop hc"),
            (.editorial(.caption), "caption capt"), (.editorial(.headline), "headline head"),
            (.editorial(.keywords), "keywords keyw"), (.editorial(.creator), "creator byline name photog"),
            (.editorial(.credit), "credit cred"), (.editorial(.copyright), "copyright copy"),
            (.editorial(.iptc(.objectTitle)), "title object objt"),
            (.editorial(.iptc(.captionWriter)), "captionwriter cwrt"),
            (.editorial(.iptc(.creatorJobTitle)), "bylinetitle position post"),
            (.editorial(.iptc(.category)), "category cat"),
            (.editorial(.iptc(.supplementalCategories)), "suppcat scat"),
            (.editorial(.iptc(.source)), "source srce"),
            (.editorial(.iptc(.jobIdentifier)), "transref tran jobid"),
            (.editorial(.iptc(.instructions)), "instructions inst"),
            (.editorial(.iptc(.dateCreated)), "iptcdate idat"),
            (.editorial(.iptc(.city)), "city"), (.editorial(.iptc(.sublocation)), "location loc"),
            (.editorial(.iptc(.stateOrProvince)), "state stat province prov"),
            (.editorial(.iptc(.country)), "country cnty"), (.editorial(.iptc(.countryCode)), "countrycode ccod"),
            (.editorial(.iptc(.event)), "event evnt"), (.editorial(.iptc(.altText)), "alttext alt"),
            (.editorial(.iptc(.copyrightURL)), "copyrighturl curl"),
            (.editorial(.iptc(.contactAddress)), "contactaddress ciad"),
            (.editorial(.iptc(.contactCity)), "contactcity cicy"),
            (.editorial(.iptc(.contactStateOrProvince)), "contactstate cist"),
            (.editorial(.iptc(.contactPostalCode)), "contactzip cizp"),
            (.editorial(.iptc(.contactCountry)), "contactcountry cicn"),
            (.editorial(.iptc(.contactEmail)), "contactemail ciem"),
            (.editorial(.iptc(.contactPhone)), "contactphone ciph"),
            (.editorial(.iptc(.contactWebsite)), "contactweb ciwb")
        ]
        for (field, names) in entries {
            for name in names.split(separator: " ") { aliases[String(name)] = field }
        }
        return aliases
    }()
}

struct ReviewSortCameraFacts: Sendable {
    private let values: [ReviewSortVariable.Camera: ReviewSortValue]

    fileprivate subscript(field: ReviewSortVariable.Camera) -> ReviewSortValue? { values[field] }

    fileprivate static func read(from url: URL, usesEXIFOrientation: Bool) async -> Self? {
        guard let facts = await XMPStore.loadCameraFacts(for: url) else { return nil }
        return make(from: facts, usesEXIFOrientation: usesEXIFOrientation)
    }

    fileprivate static func make(from facts: CaptureImageFacts, usesEXIFOrientation: Bool) -> Self? {
        let (width, height) = usesEXIFOrientation && facts.swapsDimensions ? (facts.height, facts.width) : (facts.width, facts.height)
        var values: [ReviewSortVariable.Camera: ReviewSortValue] = [:]
        values[.width] = width.map(ReviewSortValue.number)
        values[.height] = height.map(ReviewSortValue.number)
        values[.serial] = facts.serial.map(ReviewSortValue.text)
        values[.iso] = facts.iso.map(ReviewSortValue.number)
        values[.focalLength] = facts.focalLength?.decimal.map(ReviewSortValue.number)
        values[.lensModel] = facts.lens.map(ReviewSortValue.text)
        values[.aperture] = facts.aperture?.decimal.map(ReviewSortValue.number)
        values[.shutter] = facts.exposureTime?.decimal.map(ReviewSortValue.number)
        values[.exposureBias] = facts.exposureBias?.decimal.map(ReviewSortValue.number)
        values[.make] = facts.make.map(ReviewSortValue.text)
        values[.model] = facts.model.map(ReviewSortValue.text)
        if let width, let height, width > 0, height > 0 {
            values[.pixels] = .number(width * height)
            values[.maxDimension] = .number(max(width, height))
            values[.aspectRatio] = .number(width / height)
        }
        return Task.isCancelled ? nil : Self(values: values)
    }
}
