# Zhiliang for Windows

基于 **Tauri v2（Rust + WebView2）** 构建的轻量 Windows 系统托盘客户端，与 macOS 版共享同一套 Zhiliang Cloud 账号体系与设计语言：

- **系统托盘磨砂浮窗**（324×780）：点击任务栏托盘图标弹出，失焦自动收起；支持浅色暖白 / 深色烟熏自动跟随系统，以及简/繁/英/日/韩界面。
- **多账号多设备额度合并**：读取本机 Antigravity（`daemon/hub_*.json` 与 `agy usage --json` 回退）及 Codex 额度，并与云端所有 Mac / Windows 上的 Claude、Codex、Google / Gemini 账号实时合并。
- **动态交通工具 `SpeedOrb` 与多机速度叠加**：实时计算本机与所有在线 Mac / Windows 的合并生成速度（`tok/s`），支持「全部 / 本机」切换与 2 秒分桶面积曲线。
- **会话与按 AI 厂商统计**：内置 24h/7d/30d 会话列表、每日柱状图、按 AI 厂商（Anthropic / OpenAI / Google）官方 API 预估金额与云端同步项目归并规则。
- **一键登录与开机自启**：内置浏览器 PKCE 一键登录（GitHub / 邮箱）与终端免浏览器邮箱验证码登录，支持 Windows 开机静默自启。

## 本地开发与打包（Windows 10 / 11）

前置依赖：
- [Rust](https://rustup.rs/)（stable）
- [Node.js 18+](https://nodejs.org/)
- Windows 10/11 内置 Edge WebView2

```powershell
cd windows
npm install
npm test              # 前端单元测试
cargo test --manifest-path src-tauri/Cargo.toml   # Rust 核心测试
npm run tauri dev     # 启动开发调试
npm run tauri build   # 产出 NSIS .exe 安装包与 .msi 安装包
```

## 自动构建发布

仓库已配置 GitHub Actions 工作流 [.github/workflows/windows.yml](../.github/workflows/windows.yml)：
- 每次推送 `v*` 标签或手动触发 `workflow_dispatch` 时，自动在 `windows-latest` 上编译、测试并打包 Windows x64 安装包（`.exe` / `.msi`），并随 Release 一并上传。
