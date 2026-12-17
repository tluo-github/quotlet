import AppKit
import Charts
import SwiftUI

struct SessionsTab: View {
    @EnvironmentObject var store: Store
    let now: Date
    @AppStorage("sessionRange") private var range: Range = .day

    enum Range: String, CaseIterable {
        case day, week, month

        var title: String {
            switch self {
            case .day: return L("24 小时", "24 hours", ja: "24 時間", ko: "24시간")
            case .week: return L("7 天", "7 days", ja: "7 日", ko: "7일")
            case .month: return L("30 天", "30 days", ja: "30 日", ko: "30일")
            }
        }
        var seconds: TimeInterval {
            switch self {
            case .day: return 86400
            case .week: return 7 * 86400
            case .month: return 30 * 86400
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ChipPicker(options: Range.allCases.map { ($0, $0.title) }, selection: $range)

            if let l = store.local {
                let list = l.sessions(since: now.addingTimeInterval(-range.seconds))
                let total = list.reduce(0) { $0 + $1.tokens.total }
                let active = list.filter { $0.isActive(now: now) }.count
                let maxTokens = list.map(\.tokens.total).max() ?? 1
                let mainModel = Dictionary(grouping: list, by: \.mainModel).max { $0.value.count < $1.value.count }?.key

                Text(summary(count: list.count, tokens: total, active: active))
                    .font(Theme.caption)

                if list.isEmpty {
                    LoadingState(text: L("这段时间没有本机会话", "No local sessions in this period", ja: "この期間のローカルセッションはありません", ko: "이 기간에는 로컬 세션이 없습니다"), spinner: false)
                }

                ForEach(groupByDay(list), id: \.day) { group in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(Fmt.dayLabel(group.day, now: now)).font(Theme.label)
                            Spacer()
                            Text(Fmt.tokens(group.items.reduce(0) { $0 + $1.tokens.total }))
                                .font(Theme.caption).monospacedDigit()
                        }
                        .padding(.horizontal, 6).padding(.bottom, 2)
                        ForEach(group.items) {
                            SessionRow(session: $0, now: now, maxTokens: maxTokens, mainModel: mainModel)
                        }
                    }
                    .padding(.horizontal, -6)
                }

                if !list.isEmpty {
                    Text(L("右键会话可以复制恢复命令", "Right-click a session to copy its resume command", ja: "セッションを右クリックすると再開コマンドをコピーできます", ko: "세션을 오른쪽 클릭하면 재개 명령을 복사할 수 있습니다")).font(Theme.caption)
                }
            } else {
                LoadingState(text: L("正在读取本机会话日志…", "Reading local session logs…", ja: "ローカルのセッションログを読み込み中…", ko: "로컬 세션 로그를 읽는 중…"))
            }
        }
        .foregroundStyle(Theme.text)
    }

    private func summary(count: Int, tokens: Int, active: Int) -> String {
        var t = L("\(count) 个会话 · \(Fmt.tokens(tokens)) token", "\(count) sessions · \(Fmt.tokens(tokens)) tokens",
                  ja: "\(count) セッション · \(Fmt.tokens(tokens)) トークン", ko: "세션 \(count)개 · 토큰 \(Fmt.tokens(tokens))")
        if active > 0 { t += L(" · \(active) 个进行中", " · \(active) active", ja: " · 進行中 \(active)", ko: " · 진행 중 \(active)") }
        return t
    }

    private func groupByDay(_ list: [SessionSummary]) -> [(day: Date, items: [SessionSummary])] {
        var order: [Date] = []
        var map: [Date: [SessionSummary]] = [:]
        for s in list {
            let d = Fmt.calendar.startOfDay(for: s.end)
            if map[d] == nil { order.append(d) }
            map[d, default: []].append(s)
        }
        return order.map { ($0, map[$0]!) }
    }
}

private struct SessionRow: View {
    let session: SessionSummary
    let now: Date
    var maxTokens: Int = 1
    var mainModel: String? = nil
    @State private var hovering = false

    var body: some View {
        let s = session
        let active = s.isActive(now: now)
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if active {
                        Circle().fill(Theme.live).frame(width: 6, height: 6)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
                            .padding(.trailing, 6)
                    }
                    Text(s.title).font(Theme.bodyMedium).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Fmt.tokens(s.tokens.total)).font(Theme.number)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(meta).font(Theme.caption).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Fmt.compactDuration(s.end.timeIntervalSince(s.start)))
                        .font(Theme.caption).monospacedDigit()
                }
                UsageBar(fraction: Double(s.tokens.total) / Double(max(1, maxTokens)), marker: nil,
                         color: s.source == .codex ? Theme.codex : s.source == .gemini ? Theme.gemini : s.source == .opencode ? Theme.opencode : Theme.data, height: 2)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? Theme.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(Self.tokenDetail(s))
        .sessionActions(s)
    }

    private var meta: String {
        let s = session
        var parts = [s.sourceLabel, s.project, "\(Fmt.sessionTime(s.start, now: s.end))–\(Fmt.time(s.end))"]
        if let mainModel, s.mainModel != mainModel { parts.append(Fmt.modelName(s.mainModel)) }
        return parts.joined(separator: " · ")
    }

    static func tokenDetail(_ s: SessionSummary) -> String {
        var text = Fmt.modelName(s.mainModel) + " · " + tokenBreakdown(s.tokens)
        if s.subagentTokens > 0 { text += "\n" + L("其中子代理 ", "Subagents: ", ja: "うちサブエージェント ", ko: "하위 에이전트: ") + Fmt.tokens(s.subagentTokens) }
        return text
    }

}

struct StatsTab: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var projectRules = ProjectRulesStore.shared
    let now: Date
    @AppStorage("statsDays") private var days: Int = 7
    @State private var expandedProjects: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ChipPicker(options: [(1, L("今天", "Today", ja: "今日", ko: "오늘")), (7, L("7 天", "7 days", ja: "7 日", ko: "7일")), (30, L("30 天", "30 days", ja: "30 日", ko: "30일"))], selection: $days)

            if let l = store.local {
                if days == 1 {
                    TodayBlock(local: l, now: now)
                    let todayVendors = l.vendors(since: Fmt.calendar.startOfDay(for: now))
                    if !todayVendors.isEmpty {
                        Hairline()
                        vendorSection(todayVendors)
                    }
                } else {
                    content(l)
                }
            } else {
                LoadingState(text: L("正在读取本机会话日志…", "Reading local session logs…", ja: "ローカルのセッションログを読み込み中…", ko: "로컬 세션 로그를 읽는 중…"))
            }
        }
        .foregroundStyle(Theme.text)
    }

    @ViewBuilder
    private func content(_ l: LocalSnapshot) -> some View {
        let cal = Fmt.calendar
        let since = cal.date(byAdding: .day, value: -(days - 1), to: cal.startOfDay(for: now))!
        let sessions = l.sessions(since: since)
        let daily = l.daily(days: days, now: now)
        let vendors = l.vendors(since: since)
        let models = l.models(since: since).filter { $0.tokens.total > 0 }
        let allProjects = l.projects(since: since, resolve: projectRules.resolve).filter { $0.tokens > 0 }
        let projects = Array(allProjects.prefix(5))
        let total = models.reduce(0) { $0 + $1.tokens.total }
        let activeDays = daily.filter { $0.tokens.total > 0 }.count
        let longest = sessions.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0
        let notableModels = models.filter { total > 0 && Double($0.tokens.total) / Double(total) >= 0.01 }

        VStack(alignment: .leading, spacing: 3) {
            Text(L("总 token", "Total tokens", ja: "合計トークン", ko: "총 토큰")).font(Theme.label)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Fmt.tokens(total)).font(Theme.hero)
                Text("token").font(Theme.caption)
            }
            Text(statsLine(sessions: sessions.count, activeDays: activeDays, longest: longest,
                           model: notableModels.count == 1 ? notableModels.first.map { Fmt.modelName($0.model) } : nil))
                .font(Theme.caption)
        }

        DailyChart(daily: daily, now: now)

        if !vendors.isEmpty {
            vendorSection(vendors)
        }

        if !projects.isEmpty {
            SectionBlock(title: L("按项目", "By project", ja: "プロジェクト別", ko: "프로젝트별")) {
                let top = projects.first?.tokens ?? 1
                let targets = allProjects.map(\.project).filter { !$0.isEmpty }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(projects) { p in
                        let sortedMembers = p.members
                            .filter { !$0.key.isEmpty && $0.value > 0 }
                            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                        let hasMembers = sortedMembers.count > 1
                        let expanded = hasMembers && expandedProjects.contains(p.project)
                        VStack(alignment: .leading, spacing: 6) {
                            ShareRow(name: p.project, value: Fmt.tokens(p.tokens),
                                     fraction: Double(p.tokens) / Double(max(1, top)),
                                     sourceSegments: Self.sourceSegments(p.bySource, scale: max(1, top)),
                                     expandCount: hasMembers ? sortedMembers.count : nil,
                                     expanded: expanded,
                                     onToggleExpand: hasMembers ? {
                                         if expandedProjects.contains(p.project) { expandedProjects.remove(p.project) }
                                         else { expandedProjects.insert(p.project) }
                                     } : nil)
                                .help(expanded ? "" : (ProjectGroupFormatting.membersHelp(group: p.project, members: p.members) ?? p.project))
                                .contextMenu {
                                    let isRawUnmerged = p.members.count == 1 && p.members.keys.first == p.project
                                    let others = targets.filter { $0 != p.project }
                                    if isRawUnmerged && !p.project.isEmpty && !others.isEmpty {
                                        Menu(L("合并到…", "Merge into…", ja: "統合先…", ko: "병합 대상…")) {
                                            ForEach(Array(others.prefix(12)), id: \.self) { dest in
                                                Button(dest) {
                                                    projectRules.add(pattern: p.project, target: dest)
                                                }
                                            }
                                        }
                                    }
                                    if hasMembers {
                                        Button(expanded
                                               ? L("收起子目录明细", "Hide folder breakdown", ja: "フォルダ内訳を閉じる", ko: "폴더 세부 내역 접기")
                                               : L("展开子目录明细", "Show folder breakdown", ja: "フォルダ内訳を表示", ko: "폴더 세부 내역 펼치기")) {
                                            if expanded { expandedProjects.remove(p.project) }
                                            else { expandedProjects.insert(p.project) }
                                        }
                                    }
                                }
                            if expanded {
                                let groupTotal = max(1, p.tokens)
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(sortedMembers, id: \.key) { member in
                                        let pct = Int((Double(member.value) / Double(groupTotal) * 100).rounded())
                                        VStack(alignment: .leading, spacing: 2.5) {
                                            HStack(spacing: 6) {
                                                Text(member.key)
                                                    .font(Theme.caption)
                                                    .foregroundStyle(Theme.text.opacity(0.85))
                                                    .lineLimit(1)
                                                    .truncationMode(.tail)
                                                Spacer(minLength: 8)
                                                Text(Fmt.tokens(member.value))
                                                    .font(.system(size: 11).monospacedDigit())
                                                    .foregroundStyle(Theme.text.opacity(0.85))
                                                    .fixedSize()
                                                Text("\(pct)%")
                                                    .font(.system(size: 10.5).monospacedDigit())
                                                    .foregroundStyle(Theme.text2)
                                                    .frame(width: 30, alignment: .trailing)
                                            }
                                            let segs = Self.sourceSegments(p.memberSources[member.key] ?? [:], scale: groupTotal)
                                            if !segs.isEmpty {
                                                SegmentedUsageBar(segments: segs, height: 2.5)
                                            } else {
                                                UsageBar(fraction: Double(member.value) / Double(groupTotal),
                                                         marker: nil, color: Theme.data, height: 2.5)
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.hover))
                            }
                        }
                    }
                }
            }
        }

        if notableModels.count > 1 {
            SectionBlock(title: L("按模型", "By model", ja: "モデル別", ko: "모델별")) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notableModels) { m in
                        let pct = Double(m.tokens.total) / Double(max(1, total)) * 100
                        let barColor: Color = m.source == .codex ? Theme.codex : m.source == .gemini ? Theme.gemini : m.source == .opencode ? Theme.opencode : Theme.data
                        ShareRow(name: Fmt.modelName(m.model),
                                 value: Fmt.tokens(m.tokens.total),
                                 secondaryValue: String(format: "%.0f%%", pct),
                                 fraction: pct / 100,
                                 color: barColor)
                    }
                }
            }
        }

        Text(L("来自本机日志，同一条回复只算一次。", "From local logs; each reply is counted once.", ja: "ローカルログから集計。同じ返信は 1 回だけ数えます。", ko: "로컬 로그 기준이며 같은 응답은 한 번만 셉니다."))
            .font(Theme.caption)
    }

    @ViewBuilder
    private func vendorSection(_ vendors: [VendorUsage]) -> some View {
        let total = max(1, vendors.reduce(0) { $0 + $1.tokens.total })
        SectionBlock(title: L("按 AI 厂商", "By AI vendor", ja: "AI ベンダー別", ko: "AI 벤더별")) {
            VStack(alignment: .leading, spacing: 11) {
                ForEach(vendors) { v in
                    let frac = Double(v.tokens.total) / Double(total)
                    let pct = Int((frac * 100).rounded())
                    let color: Color = v.vendor == .openai ? Theme.codex : v.vendor == .google ? Theme.gemini : Theme.data
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Circle().fill(color).frame(width: 6.5, height: 6.5)
                            Text(v.vendor.title)
                                .font(Theme.bodyMedium)
                                .foregroundStyle(Theme.text)
                            Spacer(minLength: 4)
                            Text(Fmt.tokens(v.tokens.total))
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Theme.text)
                            Text("\(pct)%")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(Theme.text2)
                                .frame(width: 30, alignment: .trailing)
                        }
                        UsageBar(fraction: frac, marker: nil, color: color, height: 3.5)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(L("入 \(Fmt.tokens(v.tokens.input)) · 出 \(Fmt.tokens(v.tokens.output)) · 缓 \(Fmt.tokens(v.cacheTotal))",
                                   "In \(Fmt.tokens(v.tokens.input)) · Out \(Fmt.tokens(v.tokens.output)) · Cache \(Fmt.tokens(v.cacheTotal))",
                                   ja: "入 \(Fmt.tokens(v.tokens.input)) · 出 \(Fmt.tokens(v.tokens.output)) · 緩 \(Fmt.tokens(v.cacheTotal))",
                                   ko: "입 \(Fmt.tokens(v.tokens.input)) · 출 \(Fmt.tokens(v.tokens.output)) · 캐시 \(Fmt.tokens(v.cacheTotal))"))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(Theme.text2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 4)
                            Text(v.costText)
                                .font(.system(size: 10.5, weight: v.cost > 0 ? .medium : .regular).monospacedDigit())
                                .foregroundStyle(v.cost > 0 ? Theme.text : Theme.text2)
                                .fixedSize()
                        }
                    }
                    .help(v.costHelp)
                }
            }
        }
    }

    private static func sourceSegments(_ bySource: [Source: Int], scale: Int) -> [(color: Color, fraction: Double)] {
        let denom = Double(max(1, scale))
        let order: [(Source, Color)] = [(.claude, Theme.data), (.codex, Theme.codex), (.gemini, Theme.gemini), (.opencode, Theme.opencode)]
        return order.compactMap { src, color in
            guard let v = bySource[src], v > 0 else { return nil }
            return (color, Double(v) / denom)
        }
    }

    private func statsLine(sessions: Int, activeDays: Int, longest: TimeInterval, model: String?) -> String {
        var parts = [
            L("\(sessions) 个会话", "\(sessions) sessions", ja: "\(sessions) セッション", ko: "세션 \(sessions)개"),
            L("活跃 \(activeDays)/\(days) 天", "active \(activeDays)/\(days) days", ja: "稼働 \(activeDays)/\(days) 日", ko: "활동 \(activeDays)/\(days)일"),
        ]
        if longest > 0 { parts.append(L("最长 ", "longest ", ja: "最長 ", ko: "최장 ") + Fmt.compactDuration(longest)) }
        if let model { parts.append(model) }
        return parts.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: " · ")
    }
}

private struct ShareRow: View {
    let name: String
    let value: String
    var secondaryValue: String? = nil
    let fraction: Double
    var color: Color = Theme.data
    var sourceSegments: [(color: Color, fraction: Double)] = []
    var expandCount: Int? = nil
    var expanded: Bool = false
    var onToggleExpand: (() -> Void)? = nil

    var body: some View {
        let row = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(name)
                    .font(Theme.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let count = expandCount {
                    HStack(spacing: 2.5) {
                        Text("\(count)")
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 7.5, weight: .semibold))
                    }
                    .foregroundStyle(expanded ? Theme.data : Theme.text2)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(expanded ? Theme.data.opacity(0.12) : Theme.hover))
                    .overlay(Capsule().strokeBorder(expanded ? Theme.data.opacity(0.22) : Theme.hairline, lineWidth: 0.8))
                    .fixedSize()
                }
                Spacer(minLength: 8)
                Text(value)
                    .font(Theme.number)
                    .fixedSize()
                if let secondaryValue {
                    Text(secondaryValue)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.text2)
                        .frame(width: 32, alignment: .trailing)
                }
            }
            if !sourceSegments.isEmpty {
                SegmentedUsageBar(segments: sourceSegments, height: 3)
            } else {
                UsageBar(fraction: fraction, marker: nil, color: color, height: 3)
            }
        }
        .contentShape(Rectangle())

        if let onToggleExpand {
            Button(action: onToggleExpand) { row }
                .buttonStyle(.plain)
        } else {
            row
        }
    }
}

/// 按来源分色堆叠的胶囊进度条（单来源时自动呈现纯色，多来源时按比例分色）。
private struct SegmentedUsageBar: View {
    let segments: [(color: Color, fraction: Double)]
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                HStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        let f = max(0, min(1, seg.fraction))
                        if f > 0 {
                            Rectangle()
                                .fill(seg.color)
                                .frame(width: max(height, f * w))
                        }
                    }
                }
                .frame(maxWidth: w, alignment: .leading)
                .clipShape(Capsule())
            }
        }
        .frame(height: height)
    }
}

private struct DailyChart: View {
    let daily: [(day: Date, tokens: TokenCount)]
    let now: Date
    @State private var selected: Date?

    var body: some View {
        let cal = Fmt.calendar
        let picked = selected.flatMap { s in daily.first { cal.isDate($0.day, inSameDayAs: s) } }
        let focus = picked ?? daily.last

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("每天 token", "Tokens per day", ja: "1 日あたりのトークン", ko: "일별 토큰")).font(Theme.label)
                Spacer()
                Text(focus.map { Fmt.dayLabel($0.day, now: now) } ?? "")
                    .font(Theme.caption)
                Text(focus.map { Fmt.tokens($0.tokens.total) } ?? "—").font(Theme.number)
            }

            Chart(daily, id: \.day) { d in
                BarMark(x: .value("day", d.day, unit: .day),
                        y: .value("token", d.tokens.total),
                        width: .ratio(0.6))
                    .cornerRadius(2)
                    .foregroundStyle(focus.map { cal.isDate($0.day, inSameDayAs: d.day) } == true
                                     ? Theme.dataStrong : Theme.data)
            }
            .compatChartXSelectionWithHover(value: $selected)
            .chartYAxis {
                AxisMarks(values: [0]) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.divider)
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: daily.count <= 7 ? 1 : 5)) { v in
                    AxisValueLabel {
                        if let d = v.as(Date.self) {
                            Text(Fmt.shortDay(d)).font(.system(size: 11)).foregroundStyle(Theme.text)
                        }
                    }
                }
            }
            .environment(\.timeZone, Fmt.tz)
            .frame(height: 110)
        }
    }
}
