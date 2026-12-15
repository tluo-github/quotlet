import AppKit
import SwiftUI

// 额度页的面板高度贴合内容（收起"生成速度"时变矮，展开时变高，最高 ContentView.panelHeight），
// 其他页面仍是固定高度。

/// 标题栏、标签栏、底栏等固定部分的高度之和
struct ChromeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

/// 额度页滚动区里内容的高度
struct UsageContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// 把视图布局后的高度写入指定的 PreferenceKey
    func measureHeight<K: PreferenceKey>(_ key: K.Type) -> some View where K.Value == CGFloat {
        background(GeometryReader { proxy in
            Color.clear.preference(key: key, value: proxy.size.height)
        })
    }
}

/// 菜单栏面板的窗口不会跟着 SwiftUI 内容自动改变大小（内容变矮后会居中显示，上下留空），
/// 这里直接把窗口改成目标高度，并保持顶边贴住状态栏。
struct PanelWindowSizer: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> SizerView { SizerView() }
    func updateNSView(_ nsView: SizerView, context: Context) {
        nsView.height = height
        DispatchQueue.main.async { nsView.apply() }
    }

    final class SizerView: NSView {
        var height: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let window, height > 0 else { return }
            let frame = window.frame
            let contentHeight = window.contentRect(forFrameRect: frame).height
            guard abs(contentHeight - height) > 0.5 else { return }
            let newHeight = frame.height - contentHeight + height
            window.setFrame(NSRect(x: frame.minX, y: frame.maxY - newHeight, width: frame.width, height: newHeight),
                            display: true, animate: false)
        }
    }
}
