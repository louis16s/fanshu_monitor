# 番薯Monitor

面向 Apple Silicon 的 macOS 菜单栏系统监控、外接显示器控制与自动锁屏工具。

<p align="center">
  <img src="docs/images/icon-128.png" width="112" alt="番薯Monitor logo">
</p>

<p align="center">
  <a href="https://louis16s.github.io/fanshu_monitor/">官网</a> ·
  <a href="https://github.com/louis16s/fanshu_monitor/releases">版本</a> ·
  <a href="docs/README.en.md">English</a>
</p>

## 系统要求

- Apple Silicon Mac
- 最低系统版本：macOS 26.0
- CI 在 macOS 26/Xcode 26 与 macOS 27/Xcode 27 上构建和测试
- 外接显示器亮度控制需要支持 DDC/CI 的显示器、线缆和连接方式
- F1/F2 接管和鼠标按键映射需要辅助功能权限；部分输入监听场景还需要输入监控权限

## 简介

番薯Monitor 是一个常驻菜单栏的 Mac 状态面板。它汇总 CPU、GPU、统一内存、电源、Codex 限额、鼠标和显示器状态；可根据鼠标所在屏幕分配 F1/F2 亮度键，并按时间策略直接锁定 macOS。

当前版本：`0.3.4`

## 主要功能

- 菜单栏面板显示 CPU、GPU、统一内存、电源、Codex 限额和显示器状态
- Power 面板可选显示动态功率分流，线路方向与粗细对应适配器输入、系统使用和电池充放电状态
- 提供读取实时功率分流和立即锁屏的 macOS 快捷指令动作。本机自签名版在已验证的 macOS 27.2 上缺少 Team ID，系统会拒绝运行时注册；需要使用带有效 Apple Team ID 的签名构建重新验证快捷指令。
- 根据鼠标所在屏幕控制外接显示器亮度
- 面板显示时，内建屏亮度每 0.2 秒轻量同步系统实际值；重新打开应用只读取实际亮度，不回放历史调光
- 内建屏和不可控外接屏会把 F1/F2 交回 macOS
- 显示每台屏幕的控制能力、DDC 状态和不可控原因
- DDC 故障按屏隔离，超时后自动熔断并退避重试
- 自动锁屏支持自定义时间段、跨天时间、独立闲置时长和单条暂停
- 隐藏模块停止对应采样；面板关闭后降低采样频率，未启用的重型功能按需加载
- 显示器探测、电池重遥测和 HID 数据按需加载
- 内存面板显示 App 自身内存占用，便于观察常驻开销
- 鼠标增强目前适配 Logitech MX Anywhere 3S，支持 DPI 读取/设定、按键映射和自定义快捷键录制
- Codex 模块显示套餐、5H 与一周剩余额度、刷新时间，以及所有执行中对话的名称和进度
- 关于页提供更新检查、项目链接和参考项目说明

## 截图

下面是当前 `0.3.4` 官网与动态面板预览。可以直接访问 [官网](https://louis16s.github.io/fanshu_monitor/) 操作显示器、锁屏、鼠标和 Codex 演示。

<p align="center">
  <img src="docs/images/site-preview.png" width="900" alt="番薯Monitor 官网与动态面板预览">
</p>

## 本机运行

GitHub Releases 仅用于版本说明和源码，不提供可直接安装的二进制文件。克隆仓库后，在项目目录运行：

```bash
./script/build_and_run.sh --verify
```

脚本会构建并启动本机版本。已配置 `Fanshu Monitor Local Code Signing` 证书的 Mac 会复用该证书，其余机器使用 ad hoc 签名。本机签名不等同于 Developer ID 签名或 Apple 公证。

首次使用时，在「系统设置 → 隐私与安全性」中按需授权辅助功能或输入监控。更换签名身份或 App 路径后，macOS 可能要求重新授权。

## 构建

推荐使用项目内统一脚本，它会构建 Release、刷新 `outputs/番薯Monitor.app` 和 `outputs/番薯Monitor.zip`，并打开新版应用：

```bash
./script/build_and_run.sh --verify
```

版本号只需修改根目录的 [`VERSION`](VERSION)，运行构建脚本时会自动同步 Xcode、双语官网、README 和官网预览图；也可以单独运行 `node scripts/sync_version.js`。

也可以直接使用 Xcode：

```bash
xcodebuild -project 番薯monitor.xcodeproj -scheme 番薯Monitor -configuration Release -destination 'platform=macOS' build
```

## Codex 数据与隐私

Codex 限额读取需要本机 Codex 登录信息，并向 ChatGPT 的 Codex usage 服务请求额度。活动任务名称和进度从本机 Codex 会话文件读取，不会由番薯Monitor上传。可在设置中关闭 Codex 模块或活动任务指标；本地代理默认关闭。访问范围与安全说明见 [安全说明](docs/SECURITY.md)。

## 验证

GitHub Actions 会在 macOS 26/Xcode 26 和 macOS 27/Xcode 27 上运行单元测试、构建应用与 UI 测试，并执行静态分析。UI 冒烟测试不覆盖真实显示器、鼠标或辅助功能行为；硬件回归场景见 [测试说明](docs/TESTING.md)。

## 官网部署

官网文件位于 `docs/`。在 GitHub 仓库中进入 `Settings` → `Pages`，选择 `Deploy from a branch`，分支选 `main`，目录选 `/docs`。

部署后地址：

```text
https://louis16s.github.io/fanshu_monitor/
```

## 品牌资源

Logo 的可编辑源稿位于 [`scripts/logo.html`](scripts/logo.html)，完全使用 HTML 与 CSS 绘制。App Icon、网站图标和 README 图标都由这份源稿统一渲染。

## 许可证

本项目使用 [MIT License](LICENSE)。

项目中吸收或参考了 MonitorControl、Hagimi Monitor、Mouser、BatteryHarbor 等开源项目的思路和部分实现。第三方许可与来源说明见 [THIRD_PARTY_NOTICES.md](docs/THIRD_PARTY_NOTICES.md)。

## 安全

权限、Codex 额度读取与发行包校验说明见 [SECURITY.md](docs/SECURITY.md)。
