import Combine
import Foundation
import SwiftUI

// MARK: - 数据模型与解析

/// 单条项目归并规则：将匹配 `pattern` 的原始目录名在统计视图中合并到 `target`。
/// 底层扫描、本地历史 `daily-v1.json` 与远程指令白名单均保持原始目录名不变，
/// 因此新增/修改/删除规则对历史与当下均无损可逆。
struct ProjectRule: Codable, Equatable, Hashable, Identifiable {
    var id: UUID
    /// 精确项目名或通配符（支持 `*` 匹配任意字符、`?` 匹配单个字符，大小写不敏感）
    var pattern: String
    /// 归并后的展示项目名
    var target: String

    init(id: UUID = UUID(), pattern: String, target: String) {
        self.id = id
        self.pattern = pattern
        self.target = target
    }

    /// 规范化去首尾空白；若任一字段为空、或非通配符且源与目标相同，则返回 nil。
    var normalized: ProjectRule? {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !t.isEmpty else { return nil }
        if !ProjectRuleResolver.hasWildcard(p) && p.lowercased() == t.lowercased() && p == t {
            return nil
        }
        return ProjectRule(id: id, pattern: p, target: t)
    }

    enum CodingKeys: String, CodingKey {
        case id, pattern, target
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        pattern = try c.decode(String.self, forKey: .pattern)
        target = try c.decode(String.self, forKey: .target)
    }
}

/// 纯函数匹配与建议引擎（零外部依赖、线程安全、方便单测与后续云端同步对齐）。
enum ProjectRuleResolver {
    static func hasWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?")
    }

    /// 通配符匹配（大小写不敏感）：`*` 匹配 0 个或多个字符，`?` 匹配任意单个字符。
    /// 空项目名永不匹配，避免“未知项目”被宽泛规则吞掉。
    static func matches(project: String, pattern: String) -> Bool {
        let raw = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let pat = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !pat.isEmpty else { return false }

        let s = Array(raw.lowercased())
        let p = Array(pat.lowercased())
        var si = 0, pi = 0
        var starIdx = -1
        var matchIdx = 0

        while si < s.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
                si += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = si
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                si = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// 按顺序应用第一条命中的规则；未命中则原样返回。
    static func resolve(_ project: String, rules: [ProjectRule]) -> String {
        guard !project.isEmpty, !rules.isEmpty else { return project }
        for rule in rules {
            if matches(project: project, pattern: rule.pattern) {
                return rule.target
            }
        }
        return project
    }

    /// 返回已知项目列表中命中指定 pattern 的项目（按字母序去重）。
    static func matchedProjects(pattern: String, in projects: [String]) -> [String] {
        let pat = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pat.isEmpty else { return [] }
        return Array(Set(projects.filter { matches(project: $0, pattern: pat) })).sorted()
    }

    /// 发现可合并的同前缀项目：若存在基础项目 `base`（长度 ≥ 3），且至少有 2 个尚未被归并的项目
    /// 以 `base-` 或 `base_` 开头，则建议 `base-* → base`（或 `base_* → base`）。
    /// 优先展示更具体（更长）的基础前缀，并过滤已被现有规则覆盖的建议。
    static func suggest(projects: [String], existingRules: [ProjectRule]) -> [ProjectRule] {
        let unique = Array(Set(projects.filter { !$0.isEmpty })).sorted()
        guard unique.count >= 3 else { return [] }

        // 仅考虑尚未被现有规则改名的项目
        let unmapped = unique.filter { resolve($0, rules: existingRules) == $0 }
        let existingKeys = Set(existingRules.map { "\($0.pattern.lowercased())|\($0.target.lowercased())" })

        var candidates: [(rule: ProjectRule, matchCount: Int, specificity: Int)] = []
        var claimed = Set<String>()

        // 先按基础项目名从长到短扫描，避免 `zaiyinwen-*` 盖过更具体的 `zaiyinwen-zhen-*`
        let bases = unique.filter { $0.count >= 3 }.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            return a < b
        }

        for base in bases {
            for sep in ["-", "_"] {
                let prefix = base.lowercased() + sep
                let hits = unmapped.filter { p in
                    let low = p.lowercased()
                    return low != base.lowercased() && low.hasPrefix(prefix) && !claimed.contains(low)
                }
                guard hits.count >= 2 else { continue }
                let pat = "\(base)\(sep)*"
                let key = "\(pat.lowercased())|\(base.lowercased())"
                guard !existingKeys.contains(key) else { continue }
                candidates.append((ProjectRule(pattern: pat, target: base), hits.count, base.count))
                for h in hits { claimed.insert(h.lowercased()) }
            }
        }

        return candidates
            .sorted { a, b in
                if a.matchCount != b.matchCount { return a.matchCount > b.matchCount }
                if a.specificity != b.specificity { return a.specificity > b.specificity }
                return a.rule.pattern < b.rule.pattern
            }
            .prefix(5)
            .map(\.rule)
    }
}

// MARK: - 持久化存储

/// 本地项目归并规则存储：~/Library/Application Support/Quotlet/project-rules-v1.json（保留旧目录名）
/// 登录后自动与 Zhiliang Cloud 的 `/api/project-rules` 双向同步，网页端与 Mac 保持一致。
@MainActor
final class ProjectRulesStore: ObservableObject {
    static let shared = ProjectRulesStore()

    struct FilePayload: Codable, Equatable {
        var version: Int = 1
        /// 毫秒时间戳（与云端一致），用于双端合并时保留较新的修改
        var updatedAt: Double? = nil
        var rules: [ProjectRule]
    }

    private struct CloudRuleDTO: Codable {
        let pattern: String
        let target: String
    }

    private struct CloudRulesResponse: Decodable {
        let rules: [CloudRuleDTO]
        let updated_at: Double?
    }

    @Published private(set) var rules: [ProjectRule] = []
    private(set) var updatedAt: Double? = nil

    private let fileURL: URL
    private let readOnly: Bool
    private var userWatch: AnyCancellable?
    private var syncing = false

    init(fileURL: URL? = nil, readOnly: Bool? = nil) {
        let isCustomStore = fileURL != nil
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.fileURL = base
                .appendingPathComponent("Quotlet", isDirectory: true)
                .appendingPathComponent("project-rules-v1.json")
        }
        let ro = readOnly ?? (Snapshot.directory != nil || Demo.enabled)
        self.readOnly = ro
        if !ro {
            load()
        }
        if !isCustomStore && !ro {
            userWatch = Cloud.shared.$user.map { $0?.id }.removeDuplicates().sink { [weak self] uid in
                guard uid != nil else { return }
                Task { @MainActor in self?.syncFromCloud() }
            }
            if Cloud.shared.isSignedIn {
                Task { @MainActor [weak self] in self?.syncFromCloud() }
            }
        }
    }

    /// SwiftUI 视图里直接传 `projectRules.resolve` 即可按当前规则映射。
    func resolve(_ project: String) -> String {
        ProjectRuleResolver.resolve(project, rules: rules)
    }

    @discardableResult
    func add(pattern: String, target: String) -> Bool {
        guard let rule = ProjectRule(pattern: pattern, target: target).normalized else { return false }
        // 若同 pattern 已存在，更新它的目标名，避免重复规则
        if let idx = rules.firstIndex(where: { $0.pattern.lowercased() == rule.pattern.lowercased() }) {
            rules[idx].pattern = rule.pattern
            rules[idx].target = rule.target
        } else {
            rules.append(rule)
        }
        markModifiedAndSync()
        return true
    }

    func remove(id: UUID) {
        let before = rules.count
        rules.removeAll { $0.id == id }
        if rules.count != before { markModifiedAndSync() }
    }

    func move(from offsets: IndexSet, to destination: Int) {
        rules.move(fromOffsets: offsets, toOffset: destination)
        markModifiedAndSync()
    }

    func replaceAll(_ newRules: [ProjectRule]) {
        rules = newRules.compactMap(\.normalized)
        markModifiedAndSync()
    }

    /// 汇总本机扫描与本地历史里出现过的所有原始项目名（按字母序去重）。
    func knownProjects(local: LocalSnapshot?, historyRows: [HistoryStore.DayRow]) -> [String] {
        var set = Set<String>()
        if let local {
            for m in local.messages where !m.project.isEmpty { set.insert(m.project) }
            for s in local.sessions where !s.project.isEmpty { set.insert(s.project) }
        }
        for r in historyRows where !r.project.isEmpty { set.insert(r.project) }
        return set.sorted()
    }

    /// 从 Zhiliang Cloud 拉取规则并按时间戳双向收敛；若云端为空而本机已有规则则自动上传。
    func syncFromCloud() {
        guard !readOnly, Cloud.shared.isSignedIn, let token = Cloud.shared.token, !syncing else { return }
        syncing = true
        Task {
            defer { syncing = false }
            guard let (data, status) = try? await Cloud.request("GET", "/api/project-rules", token: token),
                  status == 200,
                  let remote = try? JSONDecoder().decode(CloudRulesResponse.self, from: data) else { return }

            let remoteRules = remote.rules.compactMap { ProjectRule(pattern: $0.pattern, target: $0.target).normalized }
            let remoteUpdated = remote.updated_at

            // 云端从未写过规则，但本机已有规则 → 自动同步到云端，免去网页端重复配置
            if remoteUpdated == nil && !rules.isEmpty {
                await pushToCloudNow(token: token)
                return
            }

            if let remoteUpdated {
                let localUpdated = updatedAt ?? 0
                if remoteUpdated > localUpdated + 1000 {
                    applyRemote(remoteRules, updatedAt: remoteUpdated)
                } else if localUpdated > remoteUpdated + 1000 && !sameRulePairs(rules, remoteRules) {
                    await pushToCloudNow(token: token)
                }
            }
        }
    }

    private func sameRulePairs(_ a: [ProjectRule], _ b: [ProjectRule]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { $0.pattern == $1.pattern && $0.target == $1.target }
    }

    private func applyRemote(_ remoteRules: [ProjectRule], updatedAt remoteUpdated: Double) {
        let idByPattern = Dictionary(uniqueKeysWithValues: rules.map { ($0.pattern.lowercased(), $0.id) })
        let mapped = remoteRules.map { r in
            ProjectRule(id: idByPattern[r.pattern.lowercased()] ?? r.id, pattern: r.pattern, target: r.target)
        }
        let changed = !sameRulePairs(rules, mapped) || updatedAt != remoteUpdated
        rules = mapped
        updatedAt = remoteUpdated
        if changed { save() }
    }

    private func markModifiedAndSync() {
        updatedAt = Date().timeIntervalSince1970 * 1000
        save()
        guard !readOnly, Cloud.shared.isSignedIn, let token = Cloud.shared.token else { return }
        Task { await pushToCloudNow(token: token) }
    }

    private func pushToCloudNow(token: String) async {
        let body: [String: Any] = [
            "rules": rules.map { ["pattern": $0.pattern, "target": $0.target] },
        ]
        guard let (data, status) = try? await Cloud.request("PUT", "/api/project-rules", json: body, token: token),
              status == 200,
              let res = try? JSONDecoder().decode(CloudRulesResponse.self, from: data) else { return }
        if let ts = res.updated_at {
            updatedAt = ts
            save()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let payload = try? JSONDecoder().decode(FilePayload.self, from: data) {
            rules = payload.rules.compactMap(\.normalized)
            updatedAt = payload.updatedAt
        } else if let list = try? JSONDecoder().decode([ProjectRule].self, from: data) {
            rules = list.compactMap(\.normalized)
        }
    }

    private func save() {
        guard !readOnly else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(FilePayload(version: 1, updatedAt: updatedAt, rules: rules)) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - 合并成员说明格式化

enum ProjectGroupFormatting {
    /// 当一个展示项目由多个原始目录合并而成时，生成悬停说明文案。
    static func membersHelp(group: String, members: [String: Int]) -> String? {
        let sorted = members.filter { !$0.key.isEmpty }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }
        guard sorted.count > 1 || (sorted.count == 1 && sorted[0].key != group) else { return nil }
        let header = L("合并了 \(sorted.count) 个目录", "Merged \(sorted.count) folders",
                       ja: "\(sorted.count) 件のフォルダを統合", ko: "폴더 \(sorted.count)개 병합")
        let lines = sorted.prefix(8).map { "\($0.key) · \(Fmt.tokens($0.value))" }
        var result = header + "\n" + lines.joined(separator: "\n")
        if sorted.count > 8 {
            result += "\n" + L("等共 \(sorted.count) 个目录", "and \(sorted.count - 8) more",
                               ja: "ほか \(sorted.count - 8) 件", ko: "외 \(sorted.count - 8)개")
        }
        return result
    }
}

// MARK: - 规则编辑界面（复用于设置页与历史窗口弹窗）

struct ProjectRulesEditorView: View {
    @ObservedObject var rulesStore: ProjectRulesStore
    let knownProjects: [String]
    var compact: Bool = true

    @State private var pattern = ""
    @State private var target = ""

    private var previewMatches: [String] {
        ProjectRuleResolver.matchedProjects(pattern: pattern, in: knownProjects)
    }

    private var canAdd: Bool {
        ProjectRule(pattern: pattern, target: target).normalized != nil
    }

    private var suggestions: [ProjectRule] {
        ProjectRuleResolver.suggest(projects: knownProjects, existingRules: rulesStore.rules)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !rulesStore.rules.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(rulesStore.rules) { rule in
                        ruleRow(rule)
                    }
                }
            }

            addForm

            if !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                previewLine
            }

            if !suggestions.isEmpty {
                suggestionsSection
            }
        }
    }

    private func ruleRow(_ rule: ProjectRule) -> some View {
        let hits = ProjectRuleResolver.matchedProjects(pattern: rule.pattern, in: knownProjects)
        return HStack(spacing: 6) {
            Text(rule.pattern)
                .font(Theme.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text2)
            Text(rule.target)
                .font(Theme.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if !hits.isEmpty {
                Text("\(hits.count)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.text2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.divider))
                    .help(hits.joined(separator: "\n"))
            }
            Button {
                rulesStore.remove(id: rule.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("删除规则", "Delete rule", ja: "ルールを削除", ko: "규칙 삭제"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.group))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var addForm: some View {
        HStack(spacing: 5) {
            TextField(L("匹配规则，如 proj-*", "Pattern, e.g. proj-*", ja: "パターン（例: proj-*）", ko: "패턴(예: proj-*)"), text: $pattern)
                .textFieldStyle(.roundedBorder)
                .font(Theme.caption)
                .onSubmit { submit() }
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text2)
            TextField(L("归并到项目", "Target project", ja: "統合先プロジェクト", ko: "병합 대상 프로젝트"), text: $target)
                .textFieldStyle(.roundedBorder)
                .font(Theme.caption)
                .frame(maxWidth: compact ? 105 : 150)
                .onSubmit { submit() }
            ChipButton(title: L("添加", "Add", ja: "追加", ko: "추가")) { submit() }
                .fixedSize()
                .disabled(!canAdd)
        }
    }

    private var previewLine: some View {
        let hits = previewMatches
        return Group {
            if hits.isEmpty {
                Text(L("暂未匹配到已知目录（后续新建目录命中时会自动合并）",
                       "No existing folders matched yet (future folders will still merge)",
                       ja: "既存のフォルダには未一致（今後作成されるフォルダにも適用）",
                       ko: "일치하는 기존 폴더 없음(앞으로 생성되는 폴더에도 적용됨)"))
                    .foregroundStyle(Theme.text2)
            } else {
                let shown = hits.prefix(4).joined(separator: ", ")
                let extra = hits.count > 4 ? " …" : ""
                Text(L("将合并 \(hits.count) 个目录：\(shown)\(extra)",
                       "Matches \(hits.count) folder(s): \(shown)\(extra)",
                       ja: "\(hits.count) 件のフォルダに一致：\(shown)\(extra)",
                       ko: "폴더 \(hits.count)개 일치: \(shown)\(extra)"))
                    .foregroundStyle(Theme.live)
            }
        }
        .font(.system(size: 10.5))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("发现同前缀目录，可一键添加：",
                   "Suggested grouping rules:",
                   ja: "同じ接頭辞のフォルダを検出：",
                   ko: "같은 접두사 폴더 감지:"))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.text2)
            ForEach(suggestions) { s in
                let hits = ProjectRuleResolver.matchedProjects(pattern: s.pattern, in: knownProjects)
                HStack(spacing: 6) {
                    Text("\(s.pattern) → \(s.target)")
                        .font(.system(size: 10.5).monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("(\(hits.count))")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Theme.text2)
                    Spacer(minLength: 4)
                    Button {
                        rulesStore.add(pattern: s.pattern, target: s.target)
                    } label: {
                        Label(L("应用", "Apply", ja: "適用", ko: "적용"), systemImage: "plus.circle")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.data)
                    .help(hits.joined(separator: "\n"))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.group.opacity(0.6)))
            }
        }
        .padding(.top, 2)
    }

    private func submit() {
        guard rulesStore.add(pattern: pattern, target: target) else { return }
        pattern = ""
        target = ""
    }
}
