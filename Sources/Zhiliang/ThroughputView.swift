import Charts
import SwiftUI

/// 速度模块：默认折叠成一行紧凑摘要，展开后展示动态交通工具仪表（步行/自行车/跑车/火车/飞机）、实时曲线和各来源速度。
struct ThroughputView: View {
    let snapshot: LocalSnapshot
    var isLoading = false
    var now: Date = Date()
    @ObservedObject private var shared = SharedCloud.shared
    @State private var expanded = false
    @AppStorage("throughputSeconds") private var seconds = 300
    @AppStorage("throughputIncludeRemote") private var includeRemote = true
    @State private var selected: Date?
    @State private var hoveredFraction: Double? = Snapshot.throughputCursorFraction
    @State private var hoveringHeader = false
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = Fmt.tz
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        let isExpanded = expanded || Snapshot.throughputCursorFraction != nil
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(at: context.date, showChart: true)
                }
            } else {
                content(at: now, showChart: false)
            }
        }
        .foregroundStyle(Theme.text)
        .compatOnChange(of: seconds) { _ in
            selected = nil
            hoveredFraction = nil
        }
    }

    private func content(at date: Date, showChart: Bool) -> some View {
        let useRemote = includeRemote && shared.hasOtherMacs
        if showChart && useRemote {
            shared.refreshThroughput()
        }
        let speed = Throughput(snapshot: snapshot, now: date, remote: useRemote ? shared.remoteThroughputs : [])
        let readings = speed.readings
        let recent = readings.contains(where: \.hasRecentResponse)
        let current = readings.reduce(0) { $0 + $1.speed }
        let partial = readings.contains(where: \.isPartial)
        let total = isLoading || (partial && current == 0)
            ? "—" : (partial ? "≥" : "") + Fmt.speed(current) + " tok/s"
        let active = speed.generating > 0
        let remoteDevices = speed.liveRemote
        let remoteHelp = remoteDevices.isEmpty ? "" : "\n" + remoteDevices.map {
            "\($0.displayName): \(Fmt.speed($0.total_speed)) tok/s"
        }.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(L("生成速度", "Speed", ja: "生成速度", ko: "생성 속도"))
                        .font(.system(size: 11.5, weight: current > 0 || showChart ? .medium : .regular))
                        .foregroundStyle(current > 0 || showChart ? Theme.text : Theme.text2)
                    if !remoteDevices.isEmpty {
                        Image(systemName: "icloud")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.text2)
                            .help(L("含其他设备实时速度", "Includes live speed from other devices", ja: "他デバイスのリアルタイム速度を含む", ko: "다른 기기의 실시간 속도 포함") + remoteHelp)
                    }
                    Spacer(minLength: 4)
                    if !showChart && (current > 0 || active) {
                        Image(systemName: SpeedOrb.symbol(for: current, active: active))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Theme.throughput)
                            .compatSymbolReplaceTransition()
                            .accessibilityHidden(true)
                    }
                    if !showChart {
                        Text(total)
                            .font(.system(size: 11.5, weight: current > 0 ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(current > 0 ? Theme.text : Theme.text2)
                    }
                    Image(systemName: showChart ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.text2)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6).fill(hoveringHeader ? Theme.hover : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -6)
            .onHover { hoveringHeader = $0 }
            .accessibilityValue(total)

            if showChart {
                let range = [60, 120, 300].contains(seconds) ? seconds : 300
                let points = speed.points(seconds: range)
                let cursor = hoveredFraction.map { date.addingTimeInterval(Double(range) * ($0 - 1)) } ?? selected
                let focus = cursor.flatMap { d in points.min { abs($0.date.timeIntervalSince(d)) < abs($1.date.timeIntervalSince(d)) } }
                let peak = points.map(\.total).max() ?? 0

                HStack(alignment: .center, spacing: 9) {
                    SpeedOrb(speed: current, active: active, tick: Int(date.timeIntervalSince1970), diameter: 42)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(isLoading ? "—" : speedText(current, partial: partial))
                                .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(Theme.text)
                                .contentTransition(.numericText())
                            Text("tok/s")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Theme.text2)
                        }
                        Text(SpeedOrb.tierLabel(for: current, active: active)
                             + (!remoteDevices.isEmpty ? " · +\(remoteDevices.count)" : ""))
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.text2)
                            .lineLimit(1)
                    }
                    .accessibilityLabel(L("全部 AI 总吞吐", "Total AI throughput", ja: "全 AI の合計スループット", ko: "전체 AI 처리량"))
                    .help((isLoading ? L("正在读取本机日志…", "Reading local logs…", ja: "ログを読み込み中…", ko: "로컬 로그를 읽는 중…") : status(speed, recent: recent)) + remoteHelp)
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) {
                        ChipPicker(options: [
                            (60, L("1 分", "1m", ja: "1 分", ko: "1분")),
                            (120, L("2 分", "2m", ja: "2 分", ko: "2분")),
                            (300, L("5 分", "5m", ja: "5 分", ko: "5분"))
                        ], selection: $seconds, compact: true)
                        if shared.hasOtherMacs {
                            ChipPicker(options: [
                                (true, L("全部", "All", ja: "全部", ko: "전체")),
                                (false, L("本机", "Local", ja: "本機", ko: "로컬"))
                            ], selection: $includeRemote, compact: true)
                        }
                    }
                }

                HStack(alignment: .firstTextBaseline) {
                    Text(L("峰值 ", "Peak ", ja: "ピーク ", ko: "최고 ") + Fmt.speed(peak) + " tok/s")
                        .font(.system(size: 10.5).monospacedDigit())
                    Spacer(minLength: 4)
                    Text(status(speed, recent: recent))
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                .foregroundStyle(Theme.text2)

                chart(points, focus: focus, peak: peak)
                    .help(L("只计算输出 token（含推理），包含首 token 等待时间，并行请求相加。",
                            "Output tokens including reasoning, with time to first token; concurrent requests add up.",
                            ja: "推論を含む出力トークン。最初のトークンまでの待ち時間も含めます。",
                            ko: "추론 및 첫 토큰 대기 시간을 포함하며 병렬 요청은 합산합니다."))

                HStack(alignment: .top, spacing: 6) {
                    ForEach(readings) { reading in
                        sourceReading(reading)
                    }
                }
            }
        }
    }

    private func speedText(_ value: Double, partial: Bool) -> String {
        if partial && value == 0 { return "—" }
        return (partial ? "≥" : "") + Fmt.speed(value)
    }

    private func sourceReading(_ reading: Throughput.Reading) -> some View {
        HStack(spacing: 4) {
            Circle().fill(sourceColor(reading.source)).frame(width: 4.5, height: 4.5)
                .accessibilityHidden(true)
            Text(reading.source == .claude ? "Claude" : reading.source.title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.text)
            Text(isLoading || !reading.detected ? "—" : speedText(reading.speed, partial: reading.isPartial))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(Theme.text2)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help((reading.source == .claude ? "Claude" : reading.source.title) + " · "
              + speedText(reading.speed, partial: reading.isPartial) + " tok/s · " + sourceStatus(reading))
        .accessibilityElement(children: .combine)
        .accessibilityValue(speedText(reading.speed, partial: reading.isPartial) + " tok/s")
    }

    private func sourceColor(_ source: Source) -> Color {
        switch source {
        case .claude: return Theme.data
        case .codex: return Theme.codex
        case .gemini: return Theme.gemini
        case .opencode: return Theme.opencode
        }
    }

    private func sourceStatus(_ reading: Throughput.Reading) -> String {
        if isLoading { return L("读取中", "Loading", ja: "読み込み中", ko: "읽는 중") }
        if !reading.detected { return L("未检测到", "Not detected", ja: "未検出", ko: "감지되지 않음") }
        if reading.isPartial { return L("生成中 · 待测", "Generating · pending", ja: "生成中 · 計測待ち", ko: "생성 중 · 측정 대기") }
        if reading.isEstimated { return L("生成中 · 估算", "Generating · est.", ja: "生成中 · 推定", ko: "생성 중 · 추정") }
        if reading.tools > 0 { return L("工具 \(reading.tools)", "Tools \(reading.tools)", ja: "ツール \(reading.tools)", ko: "도구 \(reading.tools)") }
        if reading.hasRecentResponse { return L("刚完成 · 实测", "Finished · measured", ja: "完了 · 実測", ko: "완료 · 측정") }
        if reading.source == .gemini { return L("完成后更新", "Updates on completion", ja: "完了後に更新", ko: "완료 후 업데이트") }
        return L("待机", "Idle", ja: "待機", ko: "대기")
    }

    private func status(_ speed: Throughput, recent: Bool) -> String {
        if speed.generating > 0 || speed.tools > 0 {
            return L("生成 \(speed.generating) · 工具 \(speed.tools)", "Generating \(speed.generating) · Tools \(speed.tools)", ja: "生成 \(speed.generating) · ツール \(speed.tools)", ko: "생성 \(speed.generating) · 도구 \(speed.tools)")
                + (speed.generating > 0 ? L(" · 估算", " · estimated", ja: " · 推定", ko: " · 추정") : "")
        }
        return recent ? L("刚完成 · 实测", "Just finished · measured", ja: "完了 · 実測", ko: "완료 · 측정")
            : L("待机 · 等待新回复", "Idle · waiting for a response", ja: "待機 · 応答待ち", ko: "대기 · 새 응답 기다리는 중")
    }

    private func hoverLabel(_ point: Throughput.Point) -> some View {
        HStack(spacing: 6) {
            Text(Self.clock.string(from: point.date))
                .foregroundStyle(Theme.text2)
            Text(Fmt.speed(point.total) + " tok/s")
                .fontWeight(.semibold)
                .foregroundStyle(Theme.text)
            if point.estimated > 0 {
                Text(L("估算", "Est.", ja: "推定", ko: "추정"))
                    .foregroundStyle(Theme.text2)
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 6)
    }

    private func chart(_ points: [Throughput.Point], focus: Throughput.Point?, peak: Double) -> some View {
        Chart {
            ForEach(points) { point in
                AreaMark(x: .value("Time", point.date), y: .value("tok/s", point.total))
                    .foregroundStyle(LinearGradient(colors: [Theme.throughput.opacity(0.18), Theme.throughput.opacity(0.01)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.date), y: .value("tok/s", point.measured), series: .value("Series", "measured"))
                    .foregroundStyle(Theme.throughput)
                    .lineStyle(StrokeStyle(lineWidth: 1.4))
                if point.estimated > 0 {
                    LineMark(x: .value("Time", point.date), y: .value("tok/s", point.total), series: .value("Series", "estimated"))
                        .foregroundStyle(Theme.throughput)
                        .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [3, 3]))
                }
            }
            if let focus {
                RuleMark(x: .value("Time", focus.date)).foregroundStyle(Theme.marker)
                PointMark(x: .value("Time", focus.date), y: .value("tok/s", focus.total))
                    .foregroundStyle(Theme.throughput)
                    .symbolSize(28)
            }
        }
        .chartYScale(domain: 0...max(peak * 1.15, 10))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { value in
                AxisValueLabel {
                    if let d = value.as(Date.self) {
                        Text(Self.clock.string(from: d))
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(Theme.text2)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Theme.hairline)
                AxisValueLabel {
                    if let n = value.as(Double.self) {
                        Text(Fmt.speed(n))
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(Theme.text2)
                    }
                }
            }
        }
        .compatChartXSelectionWithHover(value: $selected)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    if let focus, let rect = proxy.compatPlotRect(in: geometry),
                       let x = proxy.position(forX: focus.date) {
                        let width = min(rect.width, focus.estimated > 0 ? 156.0 : 132.0)
                        hoverLabel(focus)
                            .frame(width: width, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.group))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 1))
                            .position(x: min(max(rect.minX + x, rect.minX + width / 2), rect.maxX - width / 2),
                                      y: rect.maxY - 14)
                    }
                }
            }
        }
        .frame(height: 76)
        .accessibilityLabel(L("输出吞吐速度曲线", "Output throughput chart", ja: "出力スループットグラフ", ko: "출력 처리량 차트"))
    }
}

/// 实时速度动态仪表：36 格刻度环 + 随速度平滑切换的交通工具图标（步行 / 自行车 / 跑车 / 火车 / 飞机）
private struct SpeedOrb: View {
    let speed: Double
    let active: Bool
    var tick: Int = 0
    var diameter: CGFloat = 42
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fill: Double { min(1, max(0, speed / 400)) }

    static func symbol(for speed: Double, active: Bool) -> String {
        if speed <= 0 { return active ? "ellipsis" : "moon.zzz" }
        if speed < 30 { return "figure.walk" }
        if speed < 80 { return "bicycle" }
        if speed < 180 { return "car.side" }
        if speed < 350 { return "tram" }
        return "airplane"
    }

    static func tierLabel(for speed: Double, active: Bool) -> String {
        if speed <= 0 {
            return active
                ? L("启动中", "Starting", ja: "開始中", ko: "시작 중")
                : L("待机巡航", "Idle", ja: "待機中", ko: "대기 중")
        }
        if speed < 30 { return L("步行", "Walking", ja: "徒歩", ko: "도보") }
        if speed < 80 { return L("自行车", "Cycling", ja: "自転車", ko: "자전거") }
        if speed < 180 { return L("跑车", "Cruising", ja: "スポーツカー", ko: "스포츠카") }
        if speed < 350 { return L("高铁", "Express", ja: "特急列車", ko: "고속열차") }
        return L("巡航客机", "Jet speed", ja: "ジェット機", ko: "제트기")
    }

    var body: some View {
        let moving = speed > 0 && !reduceMotion
        let strideOffset: CGFloat = moving ? (tick % 2 == 0 ? 1.2 : -1.2) : 0
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Theme.segmentActive, Theme.surface, Theme.track.opacity(0.45)],
                                     center: .init(x: 0.35, y: 0.25), startRadius: 1, endRadius: diameter * 5 / 6))
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                .shadow(color: Theme.glassShadow, radius: 3, y: 1.5)
            ForEach(0..<36, id: \.self) { index in
                Capsule()
                    .fill(Double(index) / 36 < fill ? Theme.throughput : Theme.track)
                    .frame(width: diameter * 2.3 / 72, height: diameter * 5.2 / 72)
                    .offset(y: -diameter * 31 / 72)
                    .rotationEffect(.degrees(-140 + Double(index) * 8))
            }
            Image(systemName: Self.symbol(for: speed, active: active))
                .font(.system(size: diameter * 0.33, weight: .regular))
                .foregroundStyle(speed > 0 ? Theme.throughput : Theme.text2)
                .offset(x: strideOffset)
                .compatSymbolReplaceTransition()
                .animation(moving ? .easeInOut(duration: 0.7) : nil, value: tick)
            Circle()
                .fill(active ? Theme.live : Theme.marker)
                .frame(width: 3, height: 3)
                .offset(y: diameter * 23 / 72)
        }
        .frame(width: diameter, height: diameter)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: speed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("速度仪表", "Speed gauge", ja: "速度メーター", ko: "속도계"))
        .accessibilityValue(Fmt.speed(speed) + " tok/s")
    }
}
