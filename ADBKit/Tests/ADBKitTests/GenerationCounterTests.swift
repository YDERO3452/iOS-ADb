import XCTest
@testable import ADBKit

final class GenerationCounterTests: XCTestCase {
    func testNextAndInvalidate() {
        var counter = GenerationCounter()
        let first = counter.next()
        XCTAssertTrue(counter.isCurrent(first))
        counter.invalidate()
        XCTAssertFalse(counter.isCurrent(first))
        let second = counter.next()
        XCTAssertTrue(counter.isCurrent(second))
        XCTAssertFalse(second == first)
    }
}
