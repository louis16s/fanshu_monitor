# 测试与验证

## CI 门槛

每次推送到 `main` 或创建 Pull Request 时，GitHub Actions 会执行：

1. Direct target 单元测试
2. Direct app Release 构建（不签名，Debug 由单元测试和 UI 测试覆盖）
3. UI 测试 bundle 构建
4. UI 启动冒烟测试
5. Direct app Release 静态分析

UI 测试失败时会保留 `.xcresult` 和日志。冒烟用例验证应用启动不弹出独立窗口、从菜单栏打开面板，以及设置常规页首次打开和关闭后重开。硬件快捷键不在 UI 自动化覆盖范围内

## 源码发布

1. 推送到 `main`，等同一提交的 macOS 26 和 27 CI 通过后，再推送指向该提交的 `vX.Y.Z` 标签。轻量标签和附注标签都可以。
2. Source Release 在普通运行器上核对标签、`VERSION`、所有 `MARKETING_VERSION` 和 `docs/RELEASE_NOTES.md` 对应章节。只接受该提交在 `main` 上由 push 触发的最新 CI，不能用其他提交、PR 或手动运行代替。
3. 分支和标签同时推送时，最多等 2 分钟让 CI 出现，之后每 30 秒检查一次，总等待上限 95 分钟。CI 失败或取消时停止；在原 CI 页面重跑成功后，重跑 Source Release 即可，无需重打标签。
4. 发布前复核远端标签指向。已有 Release 不覆盖，不重复运行 Xcode，不上传本机构建产物。可用 `node --test scripts/verify_source_release.test.js` 离线验证发布条件。

## 本地验证

```sh
xcodebuild \
  -project '番薯monitor.xcodeproj' \
  -scheme '番薯Monitor' \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO \
  test

xcodebuild \
  -project '番薯monitor.xcodeproj' \
  -scheme '番薯Monitor UI Tests' \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO \
  test
```

在已解锁的桌面会话中运行 UI 测试，并由当前用户完成 macOS 弹出的系统认证。若报告 `Menu bar interaction requires an unlocked macOS desktop`，先解锁再重跑；若测试运行器因认证取消未能初始化，先完成认证再重跑。这两种情况都不能用来判断应用交互是否正常。GitHub Actions 使用临时 ad hoc 签名执行同一条 UI 冒烟路径

真实硬件验证使用 `./script/build_and_run.sh --verify`，不会把测试版应用复制到系统应用目录

切换签名身份或更新 ad hoc 构建后，可能需要重新授予辅助功能权限。在「系统设置 → 隐私与安全性 → 辅助功能」中选择当前运行的 `outputs/番薯Monitor.app`；必要时移除旧条目、重新添加并重启 App。先确认日志出现 `Mouse button tap started`，再在文本编辑器实际测试前进键复制和后退键粘贴。验证权限延续时，应保持本机证书不变，用代码确实变化的下一份构建复测，不再次授权

## 硬件回归矩阵

以下场景需要在实际 Apple Silicon Mac 上验证，不适合强行放入 CI：

- 外接 DDC 屏幕读写、VCP 最小值、0% 映射和 DDC 超时熔断
- F1/F2 在内建屏、可控外接屏和不可控屏之间切换目标
- 辅助功能权限首次授权、撤销后重新授权和应用重启
- 显示器排列变化、拔出最后一台外接屏、快速重插
- 睡眠、唤醒、登录窗口显示器优先级和内建屏恢复
- 内建显示器关闭后保持列表项，之后手动恢复并还原亮度
- HID 鼠标连接、断开、电量变化和按键映射
- 电源接通、断开、快速功率变化和功率分流动画
- 外接屏 DDC 下限以下的 Gamma 调光、截图结果和恢复到 100% 后的原始色彩表
- Gamma 与 Night Shift、其他显示器调光软件同时存在时的能力降级和恢复

每次硬件回归记录：macOS 版本、芯片型号、显示器型号、连接方式、权限状态、触发步骤、预期结果和实际耗时

外屏恢复验证在开盖状态下进行：保持外屏可用，用面板关闭内建屏，再拔掉最后一台外屏。确认内建屏自动亮起且面板亮度为 35%，记录从拔线到亮起的时间。重插和唤醒单独记录：外屏始终连接时，确认无需先在内建屏登录；仅断开其中一台外屏时，确认不会误恢复内建屏

Gamma 回归还应记录：显示器原始亮度范围、截图是否仍能看到低于 DDC 下限的调光效果、切换到 100% 后颜色是否恢复、睡眠唤醒和拔插后是否重新捕获基线

自动化测试覆盖 Gamma 基线只读取一次、临时漏报在线屏幕、断开重连后重新采集、内建屏排除以及 ColorSync 恢复回退。真实硬件仍需验证 Night Shift、睡眠唤醒、应用退出和第三方色彩工具同时运行时的最终显示结果

## Codex CLI 回归

- 用临时 CLI 验证仅启动标准输入输出模式的 App Server，保留当前 CLI 目录。旧版偏好和缓存不能覆盖当前额度。核对面板与设置均无账号菜单
- 使用模拟响应验证 5H、WEEK、各自重置时间和套餐。覆盖单窗口、合并请求、缓存命中、超时、明确未登录、登录标记变化和旧请求延迟返回；缓存或失败均不追加曲线点
- 仅使用当前 CLI 已登录状态做只读对照，不改登录信息，不重启 Codex

## F50 回归

- 使用内存模拟覆盖同网重复事件、切网、断网、睡眠唤醒、延迟回调、认证拒绝与关闭功能后的任务取消。真实切网和睡眠需要不影响当前任务的测试窗口
- 用模拟钥匙串验证仅成功登录且勾选保存后写入。同网重启和唤醒只重连一次，异网不读取，取出密码时路由变化不发起认证。密码错误时停止自动重试，忘记操作不得影响其他网络
- 在可信 F50 热点上只读核对公开型号、月累计上下行、系统用量、套餐上限及剩余值。缺失账期或某一方向的计数时不得当成零。对比前后两次仅请求上下行的结果与中间一次完整结果，允许正常流量增加
- 验证全部标题的保存、取数与折叠布局。用 5G、LTE、双制式、仅格数、缺失及异常单位样本确认 dBm 与 dB 不混用。折叠后只读标题所需的实时数据，关闭面板后停止实时轮询
- 对比自动信噪比与固定制式值：纯 5G 只上报 `Nr_snr` 时显示 5G SNR，不能把它标成 LTE SINR，也不能拿邻区值代替服务小区
- 在中英文及深浅外观验证默认、全选、全部取消和未检测到设备的面板高度。提醒使用模拟投递验证权限变化、到限、跨周期、取消、失败重试和跨重启去重，不为测试改动真实套餐

## 性能验证

使用 Instruments 的 Time Profiler、Energy Log 和 Allocations 分别记录：

- 面板打开 60 秒
- 面板关闭且应用常驻 60 秒
- 显示器插拔和睡眠唤醒各一次
- Codex 和电池重遥测开启与关闭的对照

重点观察主线程时间、唤醒次数、DDC 调用耗时、内存增长和磁盘写入次数。没有 Instruments 数据时，只报告静态结论，不把估算当成实测结果
