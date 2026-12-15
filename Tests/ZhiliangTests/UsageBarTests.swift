import XCTest
@testable import Zhiliang

final class UsageBarTests: XCTestCase {
    func testFilledSegmentCountRoundsAndClampsUsage() {
        let cases: [(percent: Double, expected: Int)] = [
            (-10, 0),
            (0, 0),
            (2, 1),
            (2.5, 1),
            (9.6, 2),
            (12.5, 3),
            (31, 6),
            (82, 16),
            (99, 20),
            (100, 20),
            (120, 20),
        ]

        for (percent, expected) in cases {
            XCTAssertEqual(UsageBar.filledSegmentCount(for: percent / 100), expected, "用量 \(percent)%")
        }
    }
}
