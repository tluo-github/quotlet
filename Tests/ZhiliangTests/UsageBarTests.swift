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

    func testLimitItemIsExhausted() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let future = now.addingTimeInterval(3600)
        let past = now.addingTimeInterval(-60)

        func makeItem(percent: Double, resetsAt: Date?) -> LimitItem {
            LimitItem(id: "w", kind: "weekly_all", title: "本周", percent: percent, severity: nil, resetsAt: resetsAt)
        }

        XCTAssertFalse(makeItem(percent: 99.9, resetsAt: future).isExhausted(now: now))
        XCTAssertTrue(makeItem(percent: 100, resetsAt: future).isExhausted(now: now))
        XCTAssertTrue(makeItem(percent: 105, resetsAt: future).isExhausted(now: now))
        XCTAssertTrue(makeItem(percent: 100, resetsAt: nil).isExhausted(now: now))
        XCTAssertFalse(makeItem(percent: 100, resetsAt: past).isExhausted(now: now))
    }
}
