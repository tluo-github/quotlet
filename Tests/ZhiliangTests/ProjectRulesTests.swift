import XCTest
@testable import Zhiliang

final class ProjectRulesTests: XCTestCase {

    func testGlobMatchingAndCaseInsensitivity() {
        XCTAssertTrue(ProjectRuleResolver.matches(project: "zaiyinwen-zhen-codex", pattern: "zaiyinwen-zhen-*"))
        XCTAssertTrue(ProjectRuleResolver.matches(project: "zaiyinwen-zhen-agy", pattern: "zaiyinwen-zhen-*"))
        XCTAssertTrue(ProjectRuleResolver.matches(project: "ZaiYinWen-Zhen-Opus", pattern: "zaiyinwen-zhen-*"))
        XCTAssertFalse(ProjectRuleResolver.matches(project: "zaiyinwen-zhen", pattern: "zaiyinwen-zhen-*"))
        XCTAssertTrue(ProjectRuleResolver.matches(project: "zaiyinwen-zhen", pattern: "zaiyinwen-zhen*"))
        XCTAssertTrue(ProjectRuleResolver.matches(project: "proj-1", pattern: "proj-?"))
        XCTAssertFalse(ProjectRuleResolver.matches(project: "proj-12", pattern: "proj-?"))
        // 空项目名永不匹配通配符
        XCTAssertFalse(ProjectRuleResolver.matches(project: "", pattern: "*"))
        XCTAssertFalse(ProjectRuleResolver.matches(project: "   ", pattern: "*"))
    }

    func testFirstMatchingRuleWinsAndPreservesTargetCase() {
        let rules = [
            ProjectRule(pattern: "zaiyinwen-zhen-codex*", target: "Zhen-Codex"),
            ProjectRule(pattern: "zaiyinwen-zhen-*", target: "zaiyinwen-zhen"),
        ]
        XCTAssertEqual(ProjectRuleResolver.resolve("zaiyinwen-zhen-codex2", rules: rules), "Zhen-Codex")
        XCTAssertEqual(ProjectRuleResolver.resolve("zaiyinwen-zhen-claude", rules: rules), "zaiyinwen-zhen")
        XCTAssertEqual(ProjectRuleResolver.resolve("zhiliang", rules: rules), "zhiliang")
        XCTAssertEqual(ProjectRuleResolver.resolve("", rules: rules), "")
    }

    func testNormalizationRejectsEmptyAndNoOpRules() {
        XCTAssertNil(ProjectRule(pattern: "   ", target: "a").normalized)
        XCTAssertNil(ProjectRule(pattern: "a", target: "   ").normalized)
        XCTAssertNil(ProjectRule(pattern: "proj", target: "proj").normalized)
        let valid = ProjectRule(pattern: "  zaiyinwen-zhen-* ", target: " zaiyinwen-zhen ").normalized
        XCTAssertEqual(valid?.pattern, "zaiyinwen-zhen-*")
        XCTAssertEqual(valid?.target, "zaiyinwen-zhen")
    }

    func testSuggestionsDiscoverSamePrefixFoldersAndClearOnceApplied() {
        let projects = [
            "zhiliang",
            "zaiyinwen",
            "zaiyinwen-cut",
            "zaiyinwen-zhen",
            "zaiyinwen-zhen-agy",
            "zaiyinwen-zhen-claude",
            "zaiyinwen-zhen-codex",
            "zaiyinwen-zhen-codex2",
            "zaiyinwen-zhen-opus",
        ]
        let initial = ProjectRuleResolver.suggest(projects: projects, existingRules: [])
        XCTAssertTrue(initial.contains { $0.pattern == "zaiyinwen-zhen-*" && $0.target == "zaiyinwen-zhen" })

        // 应用后不再重复建议
        let applied = [ProjectRule(pattern: "zaiyinwen-zhen-*", target: "zaiyinwen-zhen")]
        let after = ProjectRuleResolver.suggest(projects: projects, existingRules: applied)
        XCTAssertFalse(after.contains { $0.pattern == "zaiyinwen-zhen-*" })
    }

    @MainActor
    func testStorePersistsAndDeduplicatesByPattern() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("project-rules-v1.json")

        let store1 = ProjectRulesStore(fileURL: file, readOnly: false)
        XCTAssertTrue(store1.add(pattern: "zaiyinwen-zhen-*", target: "zaiyinwen-zhen"))
        XCTAssertTrue(store1.add(pattern: "ZAIYINWEN-ZHEN-*", target: "zhen"))
        XCTAssertEqual(store1.rules.count, 1)
        XCTAssertEqual(store1.rules.first?.target, "zhen")

        let store2 = ProjectRulesStore(fileURL: file, readOnly: false)
        XCTAssertEqual(store2.rules.count, 1)
        XCTAssertEqual(store2.resolve("zaiyinwen-zhen-codex"), "zhen")
        XCTAssertEqual(store2.resolve("zhiliang"), "zhiliang")

        store2.remove(id: store2.rules[0].id)
        let store3 = ProjectRulesStore(fileURL: file, readOnly: false)
        XCTAssertTrue(store3.rules.isEmpty)
        XCTAssertEqual(store3.resolve("zaiyinwen-zhen-codex"), "zaiyinwen-zhen-codex")
    }

    func testLocalSnapshotProjectsMergesTokensAndTracksMembers() {
        let now = Date()
        let msgs = [
            MessageUsage(ts: now, model: "claude-opus-4-6", tokens: TokenCount(input: 100, output: 50), project: "zaiyinwen-zhen", source: .claude),
            MessageUsage(ts: now, model: "gpt-5.4", tokens: TokenCount(input: 200, output: 100), project: "zaiyinwen-zhen-codex", source: .codex),
            MessageUsage(ts: now, model: "claude-sonnet-4-6", tokens: TokenCount(input: 300, output: 100), project: "zaiyinwen-zhen-claude", source: .claude),
            MessageUsage(ts: now, model: "claude-opus-4-6", tokens: TokenCount(input: 50, output: 25), project: "zhiliang", source: .claude),
        ]
        let snap = LocalSnapshot(sessions: [], messages: msgs)
        let rules = [ProjectRule(pattern: "zaiyinwen-zhen-*", target: "zaiyinwen-zhen")]

        let merged = snap.projects(since: now.addingTimeInterval(-60)) {
            ProjectRuleResolver.resolve($0, rules: rules)
        }
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].project, "zaiyinwen-zhen")
        XCTAssertEqual(merged[0].tokens, 850)
        XCTAssertEqual(merged[0].members["zaiyinwen-zhen"], 150)
        XCTAssertEqual(merged[0].members["zaiyinwen-zhen-codex"], 300)
        XCTAssertEqual(merged[0].members["zaiyinwen-zhen-claude"], 400)
        XCTAssertEqual(merged[1].project, "zhiliang")
        XCTAssertEqual(merged[1].tokens, 75)
    }

    func testHistoryDataMergesDailyRowsAndHourlyMessagesLosslessly() {
        let now = Date()
        let todayKey = HistoryStore.dayKey(now)
        let rows = [
            HistoryStore.DayRow(day: todayKey, source: "claude", model: "claude-opus-4-6", project: "zaiyinwen-zhen", input: 500, output: 200),
            HistoryStore.DayRow(day: todayKey, source: "codex", model: "gpt-5.4", project: "zaiyinwen-zhen-codex", input: 300, output: 100),
            HistoryStore.DayRow(day: todayKey, source: "gemini", model: "gemini-3-pro", project: "zaiyinwen-zhen-agy", input: 200, output: 50),
            HistoryStore.DayRow(day: todayKey, source: "claude", model: "claude-opus-4-6", project: "zhiliang", input: 100, output: 50),
        ]
        let rules = [ProjectRule(pattern: "zaiyinwen-zhen-*", target: "zaiyinwen-zhen")]

        let d7 = HistoryData.build(range: .d7, source: .all, rows: rows, messages: [], now: now) {
            ProjectRuleResolver.resolve($0, rules: rules)
        }
        XCTAssertEqual(d7.projects.count, 2)
        XCTAssertEqual(d7.projects[0].name, "zaiyinwen-zhen")
        XCTAssertEqual(d7.projects[0].tokens, 1350)
        XCTAssertEqual(d7.projectMembers["zaiyinwen-zhen"]?.count, 3)
        // rawProjectUsage 保留每个子目录的独立每日序列，支持拆分查看曲线
        XCTAssertEqual(d7.rawProjectUsage["zaiyinwen-zhen-codex"]?.values.flatMap(\.values).reduce(0) { $0 + $1.total }, 400)
        XCTAssertEqual(d7.rawProjectUsage["zaiyinwen-zhen-agy"]?.values.flatMap(\.values).reduce(0) { $0 + $1.total }, 250)
        XCTAssertEqual(d7.projects[1].name, "zhiliang")
        XCTAssertEqual(d7.projects[1].tokens, 150)

        // 撤销规则后，同一份历史 rows 无损还原为 4 个独立项目
        let unmerged = HistoryData.build(range: .d7, source: .all, rows: rows, messages: [], now: now)
        XCTAssertEqual(unmerged.projects.count, 4)

        // 小时粒度（今天）同样生效
        let msgs = [
            MessageUsage(ts: now, model: "claude-opus-4-6", tokens: TokenCount(input: 100, output: 20), project: "zaiyinwen-zhen-opus", source: .claude),
            MessageUsage(ts: now, model: "claude-opus-4-6", tokens: TokenCount(input: 80, output: 20), project: "zaiyinwen-zhen", source: .claude),
        ]
        let today = HistoryData.build(range: .today, source: .all, rows: [], messages: msgs, now: now) {
            ProjectRuleResolver.resolve($0, rules: rules)
        }
        XCTAssertEqual(today.projects.count, 1)
        XCTAssertEqual(today.projects[0].name, "zaiyinwen-zhen")
        XCTAssertEqual(today.projects[0].tokens, 220)
    }
}
