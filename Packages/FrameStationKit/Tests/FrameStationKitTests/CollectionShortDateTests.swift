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
        XCTAssertEqual(short("Augusta, Georgia · March 3, 2020 · with Greg"), "MAR 3, 2020")
    }

    func testNoDateSaysNothing() {
        XCTAssertNil(short(nil))
        XCTAssertNil(short(""))
        XCTAssertNil(short("Last there in 2019"))
        XCTAssertNil(short("Last 30 days"))
        XCTAssertNil(short("Dranesville, Virginia · with Greg"))
        XCTAssertNil(short("12 years"))
        XCTAssertNil(short("Summer 2024"))
        // Days with no year aren't a date anyone can place.
        XCTAssertNil(short("December 24–25"))
        XCTAssertNil(short("December 45, 2024"))
    }
}
