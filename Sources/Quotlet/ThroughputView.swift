import Charts
import SwiftUI

/// 速度模块：默认折叠成一行紧凑摘要，放在「今天」前面；展开后以独立一秒时钟刷新曲线，不触发额度 API 或整页刷新。
struct ThroughputView: View {
    let snapshot: LocalSnapshot
    var isLoading = false
    var now: Date = Date()
    @State private var expanded = false
    @AppStorage("throughputSeconds") private var seconds = 300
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
        let speed = Throughput(snapshot: snapshot, now: date)
        let readings = speed.readings
        let current = readings.reduce(0) { $0 + $1.speed }
        let partial = readings.contains(where: \.isPartial)
        let total = isLoading || (partial && current == 0)
            ? "—" : (partial ? "≥" : "") + Fmt.speed(current) + " tok/s"

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(L("生成速度", "Speed", ja: "生成速度", ko: "생성 속도"))
                        .font(.system(size: 11.5, weight: current > 0 || showChart ? .medium : .regular))
                        .foregroundStyle(current > 0 || showChart ? Theme.text : Theme.text2)
                    Spacer(minLength: 4)
                    Text(total)
                        .font(.system(size: 11.5, weight: current > 0 ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(current > 0 ? Theme.throughput : Theme.text2)
                    Image(systemName: showChart ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.text2)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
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
                HStack {
                    Spacer(minLength: 0)
                    ChipPicker(options: [
                        (60, L("1 分", "1m", ja: "1 分", ko: "1분")),
                        (120, L("2 分", "2m", ja: "2 分", ko: "2분")),
                        (300, L("5 分", "5m", ja: "5 分", ko: "5분"))
                    ], selection: $seconds, compact: true)
                }
                chart(points, focus: focus, peak: points.map(\.total).max() ?? 0)
                    .help(L("只计算输出 token（含推理），包含首 token 等待时间，并行请求相加。",
                            "Output tokens including reasoning, with time to first token; concurrent requests add up.",
                            ja: "推論を含む出力トークン。最初のトークンまでの待ち時間も含めます。",
                            ko: "추론 및 첫 토큰 대기 시간을 포함하며 병렬 요청은 합산합니다."))
            }
        }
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
                LineMark(x: .value("Time", point.date), y: .value("tok/s", point.total))
                    .foregroundStyle(Theme.throughput)
                    .lineStyle(StrokeStyle(lineWidth: 1.4))
            }
            if let focus {
                RuleMark(x: .value("Time", focus.date)).foregroundStyle(Theme.marker)
                PointMark(x: .value("Time", focus.date), y: .value("tok/s", focus.total))
                    .foregroundStyle(Theme.throughput).symbolSize(22)
            }
        }
        .chartXScale(domain: points.first!.date...points.last!.date)
        .chartYScale(domain: 0...max(50, (peak * 1.15 / 50).rounded(.up) * 50))
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3])).foregroundStyle(Theme.divider)
                AxisValueLabel { if let n = value.as(Double.self) { Text(Fmt.speed(n)).font(.system(size: 9)).foregroundStyle(Theme.text2) } }
            }
        }
        .chartXAxis(.hidden)
        .compatChartXSelection(value: $selected)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                if let rect = proxy.compatPlotRect(in: geometry) {
                                    hoveredFraction = rect.contains(location) && rect.width > 0
                                        ? min(1, max(0, Double((location.x - rect.minX) / rect.width))) : nil
                                    selected = nil
                                }
                            case .ended:
                                hoveredFraction = nil
                                selected = nil
                            }
                        }
                    if let focus, let rect = proxy.compatPlotRect(in: geometry),
                       let x = proxy.position(forX: focus.date) {
                        let width = min(rect.width, focus.estimated > 0 ? 166.0 : 138.0)
                        // 提示框固定在图底，并在左右边缘收进绘图区，不遮住刻度。
                        hoverLabel(focus)
                            .frame(width: width, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.group))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider, lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                            .position(x: min(rect.maxX - width / 2, max(rect.minX + width / 2, rect.minX + x)),
                                      y: rect.maxY - 12)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .environment(\.timeZone, Fmt.tz)
        .frame(height: 56)
        .help("")
        .accessibilityLabel(L("输出吞吐速度曲线", "Output throughput chart", ja: "出力スループットグラフ", ko: "출력 처리량 차트"))
    }
}
