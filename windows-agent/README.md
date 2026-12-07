# Quotlet Windows Sync Agent

零依赖、纯 Node.js（Node 18+）的轻量 Windows 后台同步端，把 Windows 上的额度、会话、每日 token 与实时生成速度（`tok/s`）同步至 [Quotlet Cloud](https://app.quotlet.com)，并与 Mac 菜单栏实时合并展示。

## 支持采集的内容

- **Google / Antigravity（Gemini）多账号额度**：自动探测本地 Antigravity IDE / CLI `daemon/hub_*.json`，读取全部已登录 Google 账号的 5 小时 / 本周 / `Claude / GPT` 限额与套餐，无桌面端时自动回退调用 `agy usage --json`。
- **Codex 额度与日志**：扫描 `%USERPROFILE%\.codex\sessions\**\*.jsonl`，提取 5 小时 / 本周额度、会话、每日 token 与实时速度。
- **Claude Code 日志**：扫描 `%USERPROFILE%\.claude\projects\**\*.jsonl`，提取会话、每日 token 与实时速度。
- **实时多机生成速度同步**：有输出活动时每 4 秒轻量上报当前 `tok/s` 与 2 秒分桶曲线，空闲时不发请求，可与多台 Mac 实时叠加计算。

## 快速开始

前提：Windows 上已安装 **Node.js 18+**（运行 Claude Code / Codex 时通常已自带）。

1. **登录 Quotlet Cloud**（任选一种）：
   ```powershell
   # 方式一：打开浏览器一键登录（支持 GitHub 与邮箱验证码，自动回传）
   node quotlet-sync.mjs login

   # 方式二：纯命令行邮箱验证码登录
   node quotlet-sync.mjs login --email your@email.com
   ```
2. **启动同步**（或直接双击 `start.cmd`）：
   ```powershell
   node quotlet-sync.mjs run
   ```
3. **配置开机后台静默自启**（可选）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File install-startup.ps1
   ```
   卸载自启：
   ```powershell
   powershell -ExecutionPolicy Bypass -File install-startup.ps1 -Uninstall
   ```

## 常用命令

- `node quotlet-sync.mjs status`：查看登录状态、已识别的 Gemini 账号额度与当前本机实时速度
- `node quotlet-sync.mjs once`：单次全量扫描并同步一次
- `node quotlet-sync.mjs logout`：退出登录并删除 `%LOCALAPPDATA%\Quotlet\credentials.json`
- `npm test`：运行单元测试
