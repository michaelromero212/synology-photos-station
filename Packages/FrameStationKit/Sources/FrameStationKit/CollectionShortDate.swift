import Foundation
import FrameStationAPI

extension CollectionSummary {
    /// The card's dates as Apple Photos writes them under a memory's name:
    /// "DEC 24–25, 2024", "AUG 28 – SEP 2, 2026", "MAY 17, 2025".
    ///
    /// Read from the server's own line under the title rather than a field of
    /// its own, so it works with the NAS as it is. The server writes its
    /// dates one way only (`CollectionsController.dateRange`, full American
    /// month names), so the first part of that line that is a date and
    /// nothing else is the card's date. A line with no such part ("Last there
    /// in 2019", "Last 30 days") gives nil, and the card says nothing rather
    /// than something wrong.
    public var shortDate: String? { Self.shortDate(fromSubtitle: subtitle) }

    public static func shortDate(fromSubtitle subtitle: String?) -> String? {
        datePart(ofSubtitle: subtitle).flatMap(shortDate(part:))
    }

    /// The card's dates and nothing else: "December 24–25, 2026" out of
    /// "Jane · December 24–25, 2026 · 9 videos". Dates that run from one
    /// month into another are written "Aug 31 – Sep 1, 2025", since both
    /// months in full wrapped to a second line on a phone's card.
    ///
    /// What a trip's or an occasion's card says under its name. Where it was,
    /// who was there and how many videos covered too much of the picture (his
    /// ask, 2026-12-28); the album still says all of it at the top once it's
    /// open. Nil where the line has no date, which is where the name already
    /// is one ("April 5, 2025" over "Saturday").
    public var dateLine: String? {
        guard let date = Self.datePart(ofSubtitle: subtitle) else { return nil }
        guard date.contains(" – ") else { return date }
        return date.split(separator: " ")
            .map { Self.months.contains(String($0)) ? $0.prefix(3) : $0 }
            .joined(separator: " ")
    }

    /// The first part of the line that is a date and nothing else.
    static func datePart(ofSubtitle subtitle: String?) -> String? {
        subtitle?.components(separatedBy: " · ").first { shortDate(part: $0) != nil }
    }

    /// One part of the line, shortened, or nil if it holds anything but a
    /// date: a month, days, years, and the dash between two ends of a range.
    static func shortDate(part: String) -> String? {
        let words = part.split(separator: " ")
        guard !words.isEmpty else { return nil }
        var short: [String] = []
        var hasYear = false
        for word in words {
            if let month = months.firstIndex(of: String(word)) {
                short.append(abbreviations[month])
            } else if word == "–" {
                short.append("–")
            } else if isYears(word) {
                hasYear = true
                short.append(String(word))
            } else if isDays(word) {
                short.append(String(word))
            } else {
                return nil
            }
        }
        return hasYear ? short.joined(separator: " ") : nil
    }

    private static let months = [
        "January", "February", "March", "April", "May", "June", "July",
        "August", "September", "October", "November", "December",
    ]
    private static let abbreviations = [
        "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
    ]

    /// "2024", or "2012–2024" as Over the Years writes its span.
    private static func isYears(_ word: Substring) -> Bool {
        let ends = word.split(separator: "–", omittingEmptySubsequences: false)
        return (1...2).contains(ends.count)
            && ends.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isASCIIDigit) }
    }

    /// "24,", "24–25," or "28" (before " – September 2").
    private static func isDays(_ word: Substring) -> Bool {
        let bare = word.hasSuffix(",") ? word.dropLast() : word
        let ends = bare.split(separator: "–", omittingEmptySubsequences: false)
        return (1...2).contains(ends.count) && ends.allSatisfy {
            (1...2).contains($0.count) && $0.allSatisfy(\.isASCIIDigit)
                && (1...31).contains(Int($0) ?? 0)
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
