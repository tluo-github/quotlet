import AppKit
import ServiceManagement

/// 改名迁移：用 DMG 升级的老用户「应用程序」里可能残留旧版 Quotlet.app 或 Quotabar.app，
/// 两个 bundle id 与 Zhiliang.app 相同，会出现两个状态栏图标。新版启动时发现旧的就先把它退出，再问要不要移到废纸篓；
/// 开机启动打开着的话重新登记一次，让它指向新的 app。
@MainActor
enum LegacyApp {
    /// 保留旧版 App 路径用于老用户升级清理
    static let oldURLs = [
        URL(fileURLWithPath: "/Applications/Quotlet.app"),
        URL(fileURLWithPath: "/Applications/Quotabar.app"),
    ]

    static func check() {
        let me = Bundle.main.bundleURL.standardizedFileURL
        // 只在装好的正式版里检查（开发版从 build/ 运行时不去动用户正在用的旧版）
        guard me.path.contains("/Applications/") else { return }
        let found = oldURLs.filter {
            $0.standardizedFileURL != me && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !found.isEmpty else { return }

        // 旧版还开着：退出它，免得状态栏上有两个图标
        if let id = Bundle.main.bundleIdentifier {
            let foundSet = Set(found.map(\.standardizedFileURL))
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where app.bundleURL.map({ foundSet.contains($0.standardizedFileURL) }) == true {
                app.terminate()
            }
        }

        // 只问一次；选了「保留」就不再打扰
        let key = "legacyAppAskedZhiliang"
        guard UserDefaults.standard.string(forKey: key) == nil else { return }

        let oldNames = found.map { $0.deletingPathExtension().lastPathComponent }.joined(separator: " / ")
        let oldFiles = found.map(\.lastPathComponent).joined(separator: " / ")

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("\(oldNames) 已改名为知量", "\(oldNames) is now Zhiliang",
                              ja: "\(oldNames) は Zhiliang になりました",
                              ko: "\(oldNames)이(가) Zhiliang으로 바뀌었습니다")
        alert.informativeText = L("“应用程序”里还有旧版 \(oldFiles)，它和知量是同一个 app。要把旧版移到废纸篓吗？",
                                  "The old \(oldFiles) is still in Applications. It's the same app as Zhiliang. Move the old copy to the Trash?",
                                  ja: "アプリケーションフォルダに古い \(oldFiles) が残っています。Zhiliang と同じアプリです。古い方をゴミ箱に入れますか？",
                                  ko: "응용 프로그램 폴더에 예전 \(oldFiles)이(가) 남아 있습니다. Zhiliang과 같은 앱입니다. 예전 앱을 휴지통으로 옮길까요?")
        alert.addButton(withTitle: L("移到废纸篓", "Move to Trash", ja: "ゴミ箱に入れる", ko: "휴지통으로 이동"))
        alert.addButton(withTitle: L("保留", "Keep", ja: "残す", ko: "유지"))
        let answer = alert.runModal()
        UserDefaults.standard.set(answer == .alertFirstButtonReturn ? "trashed" : "kept", forKey: key)
        guard answer == .alertFirstButtonReturn else { return }

        NSWorkspace.shared.recycle(found) { _, error in
            if let error { NSLog("[legacy] move to trash failed: \(error.localizedDescription)") }
        }
        // 开机启动：重新登记，指向现在这个 app
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            try? SMAppService.mainApp.register()
        }
    }
}
