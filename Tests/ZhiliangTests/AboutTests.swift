import XCTest
@testable import Zhiliang

/// 关于页：中文界面显示「知量」和家族一行，其他语言显示 Zhiliang、不显示家族一行；不出现任何出处。
final class AboutTests: XCTestCase {
    private var saved: String?

    override func setUp() { saved = UserDefaults.standard.string(forKey: "language") }
    override func tearDown() {
        if let saved { UserDefaults.standard.set(saved, forKey: "language") }
        else { UserDefaults.standard.removeObject(forKey: "language") }
    }

    private func use(_ lang: Lang) { UserDefaults.standard.set(lang.rawValue, forKey: "language") }

    func testSimplifiedChinese() {
        use(.zh)
        XCTAssertEqual(AboutInfo.verse, "随众生心，应所知量；\n循业发现。")
        XCTAssertEqual(AboutInfo.displayName, "知量")
        XCTAssertEqual(AboutInfo.meaning, "知道用了多少、还剩多少，取用有度、不透支。")
        XCTAssertEqual(AboutInfo.family, "海印家族：海印 · 微信流 · 知量 · 指月 · 总持（筹备中）")
        XCTAssertFalse(AboutInfo.subtitle.contains("Zhiliang"))
        XCTAssertTrue(AboutInfo.subtitle == "开发版" || AboutInfo.subtitle.hasPrefix("版本 "))
    }

    func testTraditionalChinese() {
        use(.zhHant)
        XCTAssertEqual(AboutInfo.verse, "隨眾生心，應所知量；\n循業發現。")
        XCTAssertEqual(AboutInfo.displayName, "知量")
        XCTAssertEqual(AboutInfo.meaning, "知道用了多少、還剩多少，取用有度、不透支。")
        XCTAssertEqual(AboutInfo.family, "海印家族：海印 · 微信流 · 知量 · 指月 · 總持（籌備中）")
        XCTAssertFalse(AboutInfo.subtitle.contains("Zhiliang"))
        XCTAssertTrue(AboutInfo.subtitle == "開發版" || AboutInfo.subtitle.hasPrefix("版本 "))
    }

    func testOtherLanguagesShowZhiliangWithoutFamilyLine() {
        for lang in [Lang.en, .ja, .ko] {
            use(lang)
            XCTAssertEqual(AboutInfo.displayName, "Zhiliang", "\(lang)")
            XCTAssertNil(AboutInfo.verse, "\(lang)")
            XCTAssertNil(AboutInfo.family, "\(lang)")
            XCTAssertFalse(AboutInfo.meaning.isEmpty)
            XCTAssertFalse(AboutInfo.meaning.contains("知量"))
        }
    }

    /// 不写出处、不出现经名
    func testNoSourceOrScriptureNames() {
        for lang in Lang.allCases {
            use(lang)
            let all = [AboutInfo.displayName, AboutInfo.subtitle, AboutInfo.meaning, AboutInfo.verse ?? "", AboutInfo.family ?? ""].joined()
            for word in ["经", "經", "出自", "出处", "出處", "Sutra", "sutra", "《"] {
                XCTAssertFalse(all.contains(word), "\(lang) 含有 \(word)")
            }
        }
    }
}

extension AboutTests {
    func testChineseMeaningBreaksAfterComma() {
        use(.zh)
        XCTAssertEqual(AboutInfo.meaningDisplay, "知道用了多少、还剩多少，\n取用有度、不透支。")
        use(.en)
        XCTAssertEqual(AboutInfo.meaningDisplay, AboutInfo.meaning)
    }
}
