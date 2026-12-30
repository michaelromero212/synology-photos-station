import FrameStationAPI
@testable import FrameStationKit
import XCTest

/// The date under a Memories card's name, Apple Photos' way, read from the
/// server's longer line. Every shape `CollectionsController` writes, and the
/// lines that hold no date and must give none.
final class CollectionShortDateTests: XCTestCase {
    private func short(_ subtitle: String?) -> String? {
        CollectionSummary.shortDate(fromSubtitle: subtitle)
    }

    func testOneDay() {
        XCTAssertEqual(short("December 15, 2012"), "DEC 15, 2012")
        XCTAssertEqual(short("May 17, 2025"), "MAY 17, 2025")
    }

    func testDaysInOneMonth() {
        XCTAssertEqual(
            short("December 24–25, 2024 · Dranesville, Virginia · 2 videos"),
            "DEC 24–25, 2024"
        )
    }

    func testAcrossTwoMonths() {
        XCTAssertEqual(short("August 28 – September 2, 2026"), "AUG 28 – SEP 2, 2026")
    }

    func testAcrossNewYear() {
        XCTAssertEqual(
            short("December 30, 2024 – January 2, 2025 · Orlando, Florida"),
            "DEC 30, 2024 – JAN 2, 2025"
        )
    }

    /// Over the Years: the span of years, not the count before it.
    func testSpanOfYears() {
        XCTAssertEqual(short("Every year · 12 years · 2012–2024"), "2012–2024")
    }

    /// The date wherever it sits in the line, once a place moved ahead of it.
    func testDateAfterAPlace() {
        XCTAssertEqual(short("Augusta, Georgia · March 3, 2020 · with Gavin"), "MAR 3, 2020")
    }

    func testNoDateSaysNothing() {
        XCTAssertNil(short(nil))
        XCTAssertNil(short(""))
        XCTAssertNil(short("Last there in 2019"))
        XCTAssertNil(short("Last 30 days"))
        XCTAssertNil(short("Dranesville, Virginia · with Gavin"))
        XCTAssertNil(short("12 years"))
        XCTAssertNil(short("Summer 2024"))
        // Days with no year aren't a date anyone can place.
        XCTAssertNil(short("December 24–25"))
        XCTAssertNil(short("December 45, 2024"))
    }

    // MARK: Under a trip's or an occasion's name

    private func line(_ subtitle: String?) -> String? {
        CollectionSummary(
            kind: .day, key: "2026-12-24", title: "Christmas 2026", subtitle: subtitle,
            count: 12, coverAssetIDs: []
        ).dateLine
    }

    /// Who took it, where it was, who it's of and its videos all go, and the
    /// date stays, its month in full.
    func testDateLineKeepsOnlyTheDate() {
        XCTAssertEqual(
            line("December 24–25, 2026 · Asheville, North Carolina · 9 videos"),
            "December 24–25, 2026"
        )
        XCTAssertEqual(line("Jane · December 4–6, 2026"), "December 4–6, 2026")
        XCTAssertEqual(
            line("Augusta, Georgia · March 3, 2020 · with Jane and Sam"), "March 3, 2020"
        )
        XCTAssertEqual(line("November 26, 2026"), "November 26, 2026")
    }

    /// Short months only where there are two of them, to stay on one line.
    func testDateLineAcrossTwoMonths() {
        XCTAssertEqual(
            line("October 31 – November 5, 2024 · 3 videos"), "Oct 31 – Nov 5, 2024"
        )
        XCTAssertEqual(line("May 30 – June 2, 2025 · Duck, North Carolina"), "May 30 – Jun 2, 2025")
        XCTAssertEqual(
            line("December 30, 2024 – January 2, 2025 · with Jane"),
            "Dec 30, 2024 – Jan 2, 2025"
        )
    }

    /// A card named for its date has a line with none, and shows nothing
    /// rather than a weekday, a place or a count.
    func testDateLineIsNothingWithoutADate() {
        XCTAssertNil(line(nil))
        XCTAssertNil(line(""))
        XCTAssertNil(line("Saturday · Asheville, North Carolina · 2 videos"))
        XCTAssertNil(line("Jane"))
        XCTAssertNil(line("Last there in July 2019"))
    }
}
