package struct ReviewMarks {
    package var rating: XMPPacket.ImageRating?
    package var label: String?
    package var classLabel: String?
    package var tagged: Bool?
    package var blocksLabelFallback = false
    package var blocksRatingFallback = false
    package var blocksTagFallback = false

    package var portableLabel: String? { label ?? (blocksLabelFallback ? nil : classLabel) }

    package var result: XMPReviewMarks {
        var unreadable = Set<XMPReviewMarks.Field>()
        if blocksRatingFallback && rating == nil { unreadable.insert(.rating) }
        if blocksLabelFallback && label == nil { unreadable.insert(.label) }
        if blocksTagFallback && tagged == nil { unreadable.insert(.tag) }
        return XMPReviewMarks(rating: rating?.integer, label: portableLabel, tagged: tagged, unreadable: unreadable)
    }

    package func applyRating(to values: inout XMPMetadata) {
        values.rating = rating?.integer
        if case .fractional(let text) = rating {
            values.fractionalRating = text
        } else {
            values.fractionalRating = nil
        }
    }

    package func apply(to values: inout XMPMetadata) {
        applyRating(to: &values)
        values.label = label.flatMap { $0.isEmpty ? nil : $0 }
    }

    package init(rating: XMPPacket.ImageRating? = nil, label: String? = nil, classLabel: String? = nil,
                 tagged: Bool? = nil, blocksLabelFallback: Bool = false,
                 blocksRatingFallback: Bool = false, blocksTagFallback: Bool = false) {
        self.rating = rating
        self.label = label
        self.classLabel = classLabel
        self.tagged = tagged
        self.blocksLabelFallback = blocksLabelFallback
        self.blocksRatingFallback = blocksRatingFallback
        self.blocksTagFallback = blocksTagFallback
    }

    package init(_ packet: XMPPacket, rating: Bool = true, label: Bool = true,
                 tag: Bool = true, allowPartial: Bool = false) throws {
        func read<T>(_ value: () throws -> T?) throws -> T? {
            if allowPartial { return try? value() }
            return try value()
        }
        try self.init(rating: rating ? read(packet.imageRating) : nil,
                      label: label ? read(packet.labelText) : nil,
                      classLabel: label ? packet.photoMechanicReviewLabel() : nil,
                      tagged: tag ? packet.photoMechanicReviewTag() : nil,
                      blocksLabelFallback: label && packet.owns(.label),
                      blocksRatingFallback: rating && packet.owns(.rating),
                      blocksTagFallback: tag && packet.owns(.photoMechanicTag))
    }

    /// Visit sources in read order. Numeric classes are a last resort, even
    /// when they occur earlier than an explicit label or an intentional clear.
    package mutating func inherit(_ marks: Self) {
        if !blocksRatingFallback {
            rating = marks.rating
            blocksRatingFallback = marks.rating != nil || marks.blocksRatingFallback
        }
        if !blocksLabelFallback {
            label = marks.label
            classLabel = classLabel ?? marks.classLabel
            blocksLabelFallback = marks.label != nil || marks.blocksLabelFallback
        }
        if !blocksTagFallback {
            tagged = marks.tagged
            blocksTagFallback = marks.tagged != nil || marks.blocksTagFallback
        }
    }
}

extension MetadataRules {
    package static func orderedValues(_ layers: [(XMPPacket, XMPSnapshot)]) -> XMPMetadata {
        layers.reversed().reduce(XMPMetadata()) { $1.0.overlay($1.1, on: $0) }
    }
}

extension XMPPacket {
    package func reviewSnapshot(version: XMPVersion) throws -> (XMPSnapshot, XMPStoreError?) {
        do { return (try snapshot(version: version), nil) }
        catch let error as XMPStoreError {
            return (XMPSnapshot(metadata: readableAuthoritativeFields(), version: version,
                                hasExplicitKeywords: owns(.keywords), hasExplicitLabel: owns(.label)), error)
        }
    }
}
