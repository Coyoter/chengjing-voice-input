import XCTest
@testable import ChengjingCore

final class SmokeTests: XCTestCase {
    func testMetadata() {
        XCTAssertEqual(AppMetadata.displayName, "澄境語音輸入法")
    }
}
