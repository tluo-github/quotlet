import AppKit
import SwiftUI

// 设计约定（极简单色）：
// - 黑白灰为主。额度进度条、选中态用墨色（ink）。
// - 图表和 Pro 标签用 Claude 珊瑚橙（data）。
// - 状态色：绿 = 健康（额度正常 / 会话进行中），琥珀 = 用量偏高，红 = 接近上限。永远配文字，不只靠颜色。
// - 不用卡片和边框分区，靠留白和细分隔线。
// - 说明文字用深炭灰 text2，不用系统浅灰。
// - 字号：大数字 24 常规 / 数值 15 / 正文 12 / 说明 11.5 / 小标题 11.5 中粗 / 重置时间在说明行里用蓝色半粗体。
//   大数字用常规字重 + 等宽数字（细字重笔画太细，看着发灰），其余保持安静。

extension Color {
    static func dynamic(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: alpha)
        })
    }
}

enum Theme {
    // 数据正文使用暖炭黑 / 亮白，次要说明拉开明确中性灰层级，在亮洁磨砂底上清透锐利。
    static let text = Color.dynamic(light: 0x18181B, dark: 0xF4F4F6)
    static let text2 = Color.dynamic(light: 0x6E6E73, dark: 0x9A9AA2)

    // 中性色：暖白微透底 + 精致石墨墨色，避免浅色模式泛成冷灰水泥底
    static let surface = Color.dynamic(light: 0xFAFAF8, dark: 0x1C1C1E)                                  // 独立窗口底（历史页）
    static let ink = Color.dynamic(light: 0x1F1F22, dark: 0xF2F2F4)                                    // 墨色：选中 / 头像
    static let barNormal = Color.dynamic(light: 0x2D9D62, dark: 0x45C982)                              // 正常额度条：柔和自然翡翠绿，清爽不刺眼
    static let inkSoft = Color.dynamic(light: 0x000000, lightAlpha: 0.13, dark: 0xFFFFFF, darkAlpha: 0.17) // 图表里未选中的柱子
    static let track = Color.dynamic(light: 0x000000, lightAlpha: 0.075, dark: 0xFFFFFF, darkAlpha: 0.12)  // 进度条底槽
    static let hairline = Color.dynamic(light: 0x000000, lightAlpha: 0.06, dark: 0xFFFFFF, darkAlpha: 0.08) // 细分隔线
    static let hover = Color.dynamic(light: 0x000000, lightAlpha: 0.05, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let group = Color.dynamic(light: 0xFFFFFF, dark: 0x252527)                                  // 独立窗口分组容器
    static let glassCard = Color.dynamic(light: 0xFFFFFF, lightAlpha: 0.94, dark: 0xFFFFFF, darkAlpha: 0.075)
    static let panelTint = Color.dynamic(light: 0xFCFCFA, lightAlpha: 0.86, dark: 0x1A1A1D, darkAlpha: 0.62) // 通透亮洁的暖白 / 深烟熏磨砂罩层
    static let glassRimTop = Color.dynamic(light: 0x000000, lightAlpha: 0.04, dark: 0xFFFFFF, darkAlpha: 0.14)
    static let glassRimBottom = Color.dynamic(light: 0x000000, lightAlpha: 0.07, dark: 0xFFFFFF, darkAlpha: 0.04)
    static let glassShadow = Color.dynamic(light: 0x000000, lightAlpha: 0.05, dark: 0x000000, darkAlpha: 0.26)
    static let segmentTrack = Color.dynamic(light: 0x000000, lightAlpha: 0.048, dark: 0x000000, darkAlpha: 0.28) // 顶部分段栏底槽
    static let segmentActive = Color.dynamic(light: 0xFFFFFF, lightAlpha: 0.96, dark: 0xFFFFFF, darkAlpha: 0.14) // 顶部分段栏选中态
    static let divider = Color.dynamic(light: 0x000000, lightAlpha: 0.10, dark: 0xFFFFFF, darkAlpha: 0.13) // 较明显分割线
    static let marker = Color.dynamic(light: 0x000000, lightAlpha: 0.34, dark: 0xFFFFFF, darkAlpha: 0.42)  // 时间进度刻度

    // 数据色：Claude 珊瑚橙、Codex 蓝、Gemini 紫、OpenCode 青绿，用于图表与来源标识。
    static let data = Color.dynamic(light: 0xC8643F, dark: 0xDD7A58)
    /// 吞吐速度仪表与曲线用低饱和钢青灰，克制且具仪表感，不抢告警色。
    static let throughput = Color.dynamic(light: 0x3E6385, dark: 0x7BAED6)
    static let codex = Color.dynamic(light: 0x3D6FD9, dark: 0x7FA6F5)
    static let gemini = Color.dynamic(light: 0x6E45E2, dark: 0x9D7BFA)
    static let opencode = Color.dynamic(light: 0x1E8E7E, dark: 0x45BFA9)
    static let dataStrong = Color.dynamic(light: 0x9A4426, dark: 0xF4A588)  // 选中 / 悬停的那根柱子

    // 状态色：只在需要提醒时点亮（活跃绿点 / 偏高琥珀 / 接近上限绯红）。
    static let warning = Color.dynamic(light: 0xB86B00, dark: 0xF0B429)
    static let critical = Color.dynamic(light: 0xD6362B, dark: 0xFF6359)
    static let live = Color.dynamic(light: 0x249956, dark: 0x4AD183)

    // 重置倒计时核心时长用高饱和纯粹苹果蓝（仅高亮「27分钟」等时长部分，前缀与时刻保持次要灰）
    static let time = Color.dynamic(light: 0x0066F5, dark: 0x3B9EFF)
    // 开关打开的颜色：和选中胶囊同一墨色系（深色模式用中灰，白色滑块才看得清）
    static let toggle = Color.dynamic(light: 0x1F1F22, dark: 0x8A8A8E)

    // 字体
    static let hero = Font.system(size: 24, weight: .regular).monospacedDigit()   // 别用 light：细笔画看着发灰
    static let value = Font.system(size: 15, weight: .regular).monospacedDigit()
    static let number = Font.system(size: 12, weight: .regular).monospacedDigit()
    static let body = Font.system(size: 12)
    static let bodyMedium = Font.system(size: 12, weight: .medium)
    static let caption = Font.system(size: 11.5)
    static let label = Font.system(size: 11.5, weight: .medium)
}

/// 额度状态。颜色之外一定配文字，不只靠颜色区分。
enum Level {
    case normal, warning, critical

    init(percent: Double, severity: String?) {
        if severity == "critical" || percent >= 90 {
            self = .critical
        } else if severity == "warning" || percent >= 75 {
            self = .warning
        } else {
            self = .normal
        }
    }

    /// 徽章与状态点用色
    var color: Color {
        switch self {
        case .normal: return Theme.live
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    /// 进度条用色：健康状态用克制石墨墨色，偏高/接近上限才升级为琥珀/绯红
    var barColor: Color {
        switch self {
        case .normal: return Theme.barNormal
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    /// 主百分比数字用色：健康状态用沉稳深墨色，仅在预警/超限时高亮状态色
    var valueColor: Color {
        switch self {
        case .normal: return Theme.text
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    var label: String {
        switch self {
        case .normal: return L("健康", "Healthy", ja: "良好", ko: "양호")
        case .warning: return L("用量偏高", "Running high", ja: "使用量多め", ko: "사용량 높음")
        case .critical: return L("接近上限", "Near limit", ja: "上限間近", ko: "한도 임박")
        }
    }
}
