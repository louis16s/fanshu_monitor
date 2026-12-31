# 番薯Monitor

在 Mac 菜单栏查看系统负载、功率分流、Codex 额度和 F50 信号，调整外接屏亮度，按日程锁屏。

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

当前版本：[0.3.7](https://github.com/louis16s/fanshu_monitor/releases/tag/v0.3.7) · [更新说明](docs/RELEASE_NOTES.md) · [F50 互动演示](https://louis16s.github.io/fanshu_monitor/zh/#f50)

## 主要功能

- 菜单栏面板显示 CPU、GPU、统一内存、电源、Codex 限额和显示器状态。可自动切换节日图标，进度沿图标轮廓显示
- Power 面板可选显示动态功率分流，线路方向与粗细对应适配器输入、系统使用和电池充放电状态
- 快捷指令支持读取功率分流和立即锁屏。无 Team ID 的本机签名可能无法注册这些动作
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
- Codex 从本机 CLI 读取当前套餐、5H 与 WEEK 剩余额度和重置时间，支持额度恢复提醒与本地活动任务
- 可选 F50 模块通过 UFI-TOOLS 提供 10 种标题读数、仅信号格模式、50 项明细和流量到限提醒。默认关闭，离网自动隐藏
- 关于页提供官网链接和手动更新检查

## 截图

[官网演示](https://louis16s.github.io/fanshu_monitor/zh/#f50)使用模拟数据，可以切换 F50 的信号强度和标题，也可体验显示器、锁屏、鼠标与 Codex 面板。

<p align="center">
  <img src="docs/images/site-preview.png" width="900" alt="番薯Monitor 菜单栏面板，含 Codex 剩余额度和 F50 彩色信号格">
</p>

## 本机运行

GitHub Releases 仅提供版本说明和源码，不附带安装包。安装完整的 Xcode 26 或 27 和 Node.js 后，在源码根目录执行：

```bash
./script/build_and_run.sh --verify
```

脚本优先使用指定的签名身份或唯一可用的 Apple Development 证书，其次使用 `Fanshu Monitor Local Code Signing`，否则使用 ad hoc 签名。本机构建不等同于 Developer ID 签名或 Apple 公证。

首次使用时，在「系统设置 → 隐私与安全性」中按需授权辅助功能或输入监控。更换签名身份或 App 路径后，macOS 可能要求重新授权。

## 构建

`--verify` 会构建 Release、更新仓库上一级的 `../outputs/番薯Monitor.app` 和 `../outputs/番薯Monitor.zip`，并验证应用启动。产物仅保留在本机。

仅构建、签名并打包可运行 `./script/build_and_run.sh --package`，不启动或停止应用。若输出目录里的应用正在运行，脚本会拒绝替换。

版本号只需修改根目录的 [`VERSION`](VERSION)，运行构建脚本时会自动同步 Xcode、双语官网、README 和官网预览图；也可以单独运行 `node scripts/sync_version.js`。

也可以直接使用 Xcode：

```bash
xcodebuild -project 番薯monitor.xcodeproj -scheme 番薯Monitor -configuration Release -destination 'platform=macOS' build
```

## Codex 额度与提醒

番薯Monitor 只读取本机 Codex CLI 当前登录的额度。请先在官方 CLI 登录。若桌面版与 CLI 的登录不同，面板以 CLI 为准。番薯不安装 CLI，不接管登录，不启动或切换桌面窗口。

查询按需启动本机 [Codex App Server](https://developers.openai.com/codex/app-server/)，通过标准输入输出调用 `account/rateLimits/read`。需要确认登录状态或套餐时，在同一进程调用 `account/read`，不请求令牌。查询结束后关闭管道。可选的本地代理仅用于额度查询，默认关闭。

在「设置 → Codex」开启额度恢复提醒并允许 macOS 通知。同一登录的 5H 和 WEEK 分别计算，先实测低于 100%、再实测恢复至 100% 才提醒。缓存、预计重置时间和请求失败都不会触发通知。

「活动任务」仅在面板打开且该项已勾选时读取当前 CLI 目录里的本地会话，任务名称和进度不上传。详见[安全说明](docs/SECURITY.md)。

## F50 流量和信号

在可信的 F50 网络开启「设置 → F50 → 在面板中显示」。检测到设备后点「前往登录」，输入 UFI-TOOLS 密码。设备地址为 `http://192.168.0.1:2333`，HTTP 未加密。离开该网络后面板自动隐藏。

可选「保存密码并自动连接」。验证成功后，密码保存在这台 Mac 的钥匙串。再次识别到相同的网络和 F50 后自动连接。手动断开后不会立即重连；点击钥匙图标可忘记当前网络的密码。密码失效后需重新登录。

「标题显示」可选剩余流量、剩余比例、今日用量、本月用量、实时网速、信号强度、信噪比、制式与频段、连接设备或 CPU 温度。选「不显示」只隐藏文字读数，右侧保留信号格，展开明细和到限提醒不变。网速的 ↓ 表示下行，↑ 表示上行。

信号格按设备上报的档位着色：1 格红、2 格橙、3 格金黄、4 格草绿、5 格翠绿。0 格只保留灰色底轨；设备未返回格数时不绘制信号格。

剩余流量为设备配置的上限减去当日、当月或账期用量，并非运营商账单。默认月流量使用设备累计收发之和；选择系统统计时使用系统月计数。「未设限」表示设备没有配置上限，「--」表示未取得可靠数据。

信号标题优先显示当前制式的 RSRP（dBm）及设备上报的信号格，缺少功率时用格数。「信号」里的 RSRP、RSRQ 和「信噪比（自动）」随制式变化，按设备实际字段标为 SINR 或 SNR。也能单独勾选 5G 频段、频点或 LTE SINR 等；纯 5G 下设备可能不提供 LTE 数值。取消所有明细只保留标题，不影响到限提醒。

登录后，「流量到限提醒」按实际字节数检查，同一周期和上限仅提醒一次。需允许 macOS 通知。关闭面板后停止实时采样；仅在提醒开启且已授权时，每分钟检查一次上限与对应计数。番薯不会修改 F50 的限额或断网策略。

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
