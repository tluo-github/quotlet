import AppKit
import SwiftUI

// MARK: - 关于页

/// 「关于」页的文字。中文界面（简体 / 繁体）名字显示「知量」并带家族一行；其他语言显示 Quotlet、不显示家族一行。
/// App 名和对外名字仍是 Quotlet，「知量」只在这一页出现。只写含义，不写出处。
enum AboutInfo {
    static var displayName: String { isChinese ? "知量" : "Quotlet" }

    static var version: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// 名字下面那行小字：中文界面补上英文名 Quotlet，其他语言只写版本
    static var subtitle: String {
        let v = version.map { L("版本 \($0)", "Version \($0)", ja: "バージョン \($0)", ko: "버전 \($0)") }
            ?? L("开发版", "dev", ja: "開発版", ko: "개발 버전")
        return isChinese ? "Quotlet · \(v)" : v
    }

    static var meaning: String {
        L("知道用了多少、还剩多少，取用有度、不透支。",
          "Know how much you've used and how much is left; draw in measure, never overdraw.",
          ja: "使った分と残りを知り、節度をもって使い、使いすぎない。",
          ko: "얼마나 썼고 얼마나 남았는지 알고, 알맞게 쓰며 초과하지 않는다.")
    }

    /// 页面上显示的含义：中文在逗号后换行，两行各成一句，不会把「透支」拆到下一行
    static var meaningDisplay: String {
        isChinese ? meaning.replacingOccurrences(of: "，", with: "，\n") : meaning
    }

    /// 底部家族一行，只在中文界面显示
    static var family: String? {
        isChinese ? zhText("海印家族：海印 · 微信流 · 知量 · 总持（筹备中）") : nil
    }
}

/// 设置页里点「关于」进入；样式跟设置页一致（左上返回、标题居中），颜色全用 Theme 的动态色，跟随浅色 / 暗夜。不联网。
struct AboutView: View {
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text(L("返回", "Back", ja: "戻る", ko: "뒤로"))
                    }
                    .font(Theme.body)
                    .foregroundStyle(Theme.text2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                Spacer()
                Text(L("关于", "About", ja: "情報", ko: "정보")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 44, height: 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)

            Hairline()

            Spacer(minLength: 24)

            VStack(spacing: 0) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)

                Text(AboutInfo.displayName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.top, 12)

                Text(AboutInfo.subtitle)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.text2)
                    .padding(.top, 4)
                    .textSelection(.enabled)

                Rectangle().fill(Theme.divider).frame(width: 28, height: 1)
                    .padding(.top, 22)

                Text(AboutInfo.meaningDisplay)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 20)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 40)   // 整块略高于正中，视觉上更稳

            Spacer(minLength: 24)

            if let family = AboutInfo.family {
                Text(family)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.text2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
