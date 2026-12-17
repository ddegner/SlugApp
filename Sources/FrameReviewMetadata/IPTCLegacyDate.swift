package enum IPTCLegacyDate {
    package enum Projection: Equatable {
        case clear
        case set(String)
        case unrepresentable
    }

    /// Project XMP Date Created to the separate IIM date and time datasets.
    /// Preserve unknown calendar components and never invent a time zone.
    package static func project(_ xmp: String?) -> (date: Projection, time: Projection) {
        guard let xmp, !xmp.isEmpty else { return (.clear, .clear) }
        guard let parts = xmp.wholeMatch(of: /([0-9]{4})(?:-([0-9]{2})(?:-([0-9]{2}))?)?(?:T(.+))?/),
              validDate(year: parts.1, month: parts.2, day: parts.3) else {
            return (.unrepresentable, .unrepresentable)
        }
        let date = Projection.set("\(parts.1)\(parts.2 ?? "00")\(parts.3 ?? "00")")
        guard let time = parts.4 else { return (date, .clear) }
        guard parts.3 != nil,
              let clock = time.wholeMatch(of: /([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:\.[0-9]+)?)?(Z|[+-][0-9]{2}:[0-9]{2})?/),
              validClock(hour: clock.1, minute: clock.2, second: clock.3) else {
            return (.unrepresentable, .unrepresentable)
        }
        guard let timeZone = clock.4 else { return (date, .unrepresentable) }
        let legacyZone: String
        if timeZone == "Z" {
            legacyZone = "+0000"
        } else {
            guard validHourAndMinute(hour: timeZone.dropFirst().prefix(2), minute: timeZone.suffix(2)) else {
                return (.unrepresentable, .unrepresentable)
            }
            legacyZone = "\(timeZone.prefix(3))\(timeZone.suffix(2))"
        }
        // IIM has whole-second precision. Use the start of the minute for an XMP value at minute precision.
        return (date, .set("\(clock.1)\(clock.2)\(clock.3 ?? "00")\(legacyZone)"))
    }

    /// Combine IIM datasets read by ImageIO. ImageIO may supply an already formatted XMP date.
    package static func xmpValue(date input: String, time: String?) -> String? {
        guard !input.isEmpty else { return nil }
        guard input.wholeMatch(of: /[0-9]{8}/) != nil else { return input }
        return read(date: input, time: time)
    }

    /// Decode physical IIM datasets without interpreting other textual forms as a legacy date.
    package static func read(date input: String, time: String?) -> String? {
        guard let parts = input.wholeMatch(of: /([0-9]{4})([0-9]{2})([0-9]{2})/) else { return nil }
        let month = parts.2 == "00" ? nil : parts.2
        let day = parts.3 == "00" ? nil : parts.3
        guard validDate(year: parts.1, month: month, day: day) else { return nil }
        guard let month else { return String(parts.1) }
        let yearAndMonth = "\(parts.1)-\(month)"
        guard let day else { return yearAndMonth }
        let date = "\(yearAndMonth)-\(day)"
        guard let time,
              let clock = time.wholeMatch(of: /([0-9]{2})([0-9]{2})([0-9]{2})(?:([+-])([0-9]{2})([0-9]{2}))?/),
              validClock(hour: clock.1, minute: clock.2, second: clock.3) else { return date }
        var result = "\(date)T\(clock.1):\(clock.2):\(clock.3)"
        if let sign = clock.4, let hour = clock.5, let minute = clock.6 {
            guard validHourAndMinute(hour: hour, minute: minute) else { return date }
            result += "\(sign)\(hour):\(minute)"
        }
        return result
    }

    package static func validDate(year: Substring, month: Substring?, day: Substring?) -> Bool {
        guard let year = Int(year), year > 0 else { return false }
        guard let month else { return day == nil }
        guard let month = Int(month), (1...12).contains(month) else { return false }
        guard let day else { return true }
        let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return Int(day).map { (1...days[month - 1]).contains($0) } == true
    }

    package static func validClock(hour: Substring, minute: Substring, second: Substring?) -> Bool {
        guard validHourAndMinute(hour: hour, minute: minute) else { return false }
        guard let second else { return true }
        return Int(second).map { (0...59).contains($0) } == true
    }

    private static func validHourAndMinute(hour: Substring, minute: Substring) -> Bool {
        Int(hour).map { (0...23).contains($0) } == true && Int(minute).map { (0...59).contains($0) } == true
    }
}
