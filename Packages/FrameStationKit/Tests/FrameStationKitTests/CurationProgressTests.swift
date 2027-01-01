import FrameStationAPI
import FrameStationKit
import XCTest

/// When the Curated Albums settings may say a library is up to date.
final class CurationProgressTests: XCTestCase {
    private func nas(
        analyzed: Int = 100, total: Int = 100, screenshots: (Int, Int)? = (40, 40), shared: Int? = 0
    ) -> NASAnalysisStatus {
        NASAnalysisStatus(
            state: "shadow", analyzed: analyzed, total: total, preview: false, people: true,
            screenshots: screenshots != nil, screenshotsRead: screenshots?.0, screenshotsTotal: screenshots?.1,
            sharedWaiting: shared
        )
    }

    private func progress(
        _ analyzed: Int = 100, of total: Int = 100, nas: NASAnalysisStatus?,
        device: CurationProgress.Device = .idle
    ) -> CurationProgress? {
        CurationProgress(
            CurationStatus(
                settings: CurationSettings(enabled: true, holidays: true),
                analyzed: analyzed, total: total, nas: nas
            ),
            device: device
        )
    }

    func testUpToDateOnceNeitherHasAnythingLeft() {
        XCTAssertEqual(progress(nas: nas()), .upToDate)
        XCTAssertEqual(progress(nas: nas(), device: .finished), .upToDate)
    }

    /// The NAS's bar is full in all three of these.
    func testAFullBarIsNotEnough() {
        XCTAssertEqual(progress(nas: nas(screenshots: (6, 40))), .analyzing)
        XCTAssertEqual(progress(nas: nas(shared: 3)), .analyzing)
        XCTAssertEqual(progress(nas: nas(), device: .reading), .analyzing)
    }

    func testEitherReaderStillGoing() {
        XCTAssertEqual(progress(nas: nas(analyzed: 99)), .analyzing)
        XCTAssertEqual(progress(20, nas: nas()), .analyzing)
    }

    /// Someone with nothing of their own still sees what the family shares.
    func testAnEmptyLibrary() {
        XCTAssertNil(progress(0, of: 0, nas: nas(analyzed: 0, total: 0, screenshots: (0, 0))))
        XCTAssertEqual(
            progress(0, of: 0, nas: nas(analyzed: 0, total: 0, screenshots: (0, 0), shared: 12)), .analyzing)
    }

    /// An older NAS can show that there's more to do, never that there isn't.
    func testAnOlderNASIsNeverCalledUpToDate() {
        let older = nas(screenshots: nil, shared: nil)
        XCTAssertNil(progress(nas: older))
        XCTAssertNil(progress(nas: older, device: .finished))
        XCTAssertEqual(progress(20, nas: older), .analyzing)
    }

    /// Without the NAS reading screenshots, only the device knows.
    func testScreenshotsLeftToTheDevice() {
        XCTAssertNil(progress(nas: nas(screenshots: nil)))
        XCTAssertEqual(progress(nas: nas(screenshots: nil), device: .finished), .upToDate)
        XCTAssertNil(progress(nas: nil))
        XCTAssertEqual(progress(nas: nil, device: .finished), .upToDate)
        XCTAssertEqual(progress(50, nas: nil), .analyzing)
    }

    func testADeviceThatCannotAnalyzeMakesNoPromise() {
        XCTAssertNil(progress(20, nas: nas(), device: .unsupported))
        XCTAssertEqual(progress(nas: nas(analyzed: 5), device: .unsupported), .analyzing)
        XCTAssertEqual(progress(nas: nas(), device: .unsupported), .upToDate)
    }

    /// What a server from before these counts sends.
    func testAnOlderAnswerStillDecodes() throws {
        let json = #"{"settings":{"enabled":true,"holidays":true},"analyzed":5,"total":9,"nas":{"state":"shadow","analyzed":9,"total":9,"preview":false}}"#
        let status = try JSONDecoder().decode(CurationStatus.self, from: Data(json.utf8))
        XCTAssertNil(status.nas?.sharedWaiting)
        XCTAssertNil(status.nas?.screenshotsTotal)
        XCTAssertEqual(CurationProgress(status, device: .idle), .analyzing)
    }
}
