import Foundation

/// A calendar date in UTC, as an inventory's `reviewBy` writes one.
///
/// Computed by arithmetic rather than through `Calendar`, so the answer does not move with the
/// machine's time zone or locale: an entry expires on the same instant everywhere.
struct InventoryDate: Sendable, Equatable, Comparable {

    /// Seconds in a UTC day.
    private static let secondsPerDay = 86_400.0

    /// Days since 1970-01-01 in the proleptic Gregorian calendar.
    let dayNumber: Int

    /// The date as `YYYY-MM-DD`.
    let text: String

    /// Parses `YYYY-MM-DD`, failing on any other shape and on a day the month does not have.
    ///
    /// - Parameter text: The date as written in the inventory.
    init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(Self.isASCIIDigit) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), day >= 1, day <= Self.daysIn(month: month, year: year)
        else { return nil }
        self.text = text
        self.dayNumber = Self.dayNumber(year: year, month: month, day: day)
    }

    /// The UTC calendar date `instant` falls on.
    ///
    /// - Parameter instant: Any instant; one too far from the epoch to count in days, or not
    ///   finite, is read as the epoch.
    init(utcDateOf instant: Date) {
        let wholeDays = (instant.timeIntervalSince1970 / Self.secondsPerDay).rounded(.down)
        // `Int(exactly:)` is nil for NaN, an infinity and a magnitude `Int` cannot hold.
        let days = Int(exactly: wholeDays) ?? 0
        self.dayNumber = days
        self.text = Self.text(forDayNumber: days)
    }

    static func < (lhs: InventoryDate, rhs: InventoryDate) -> Bool { lhs.dayNumber < rhs.dayNumber }

    static func == (lhs: InventoryDate, rhs: InventoryDate) -> Bool { lhs.dayNumber == rhs.dayNumber }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    private static func isLeap(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days from the civil date to the epoch — Howard Hinnant's `days_from_civil`.
    private static func dayNumber(year: Int, month: Int, day: Int) -> Int {
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The civil date for a day number — the inverse, `civil_from_days`.
    private static func text(forDayNumber days: Int) -> String {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return "\(padded(year, to: 4))-\(padded(month, to: 2))-\(padded(day, to: 2))"
    }

    private static func padded(_ value: Int, to width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
