# Changelog

## 0.1.0 — 2026-12-31

首个版本：从已验证的常驻守护实现抽出的公共 SwiftPM 包（零第三方依赖，macOS 13+）。

### 新增

- `WatchdogConfiguration`：bundle id、`label` / plist 名、bundle 内 plist 路径、`BundleProgram`、守护入口环境变量键 / 值、拉起参数、偏好键、tick / 宽限 / 退避序列 / 崩溃窗口 / 上限，全部可注入；默认值与既有实现约定一致（`crashWatchdogEnabled`、`crashWatchdog.registeredBundleFingerprint`、`<bundleid>.watchdog`、`Contents/Library/LaunchAgents/<label>.plist`、`<EXE>_WATCHDOG_AGENT`）。
- `WatchdogPolicy`（纯函数）：`.idle` / `.wait` / `.relaunch` / `.pause`、退避序列 2/5/10/30（可配，`[]` 退化成恒定宽限期）、3 次 / 60 秒上限、窗口滑出重计、手动启动清零、更新交接判定。
- `WatchdogStore`：`running.json`（标记）/ `state.json`（崩溃计数与暂停）原子读写 0600、目录 0700、容错解码、`removeMarkerIfOwned`、`removeMarkerIfStale`。
- `WatchdogPaths`：可执行文件路径 → `.app` bundle。
- `WatchdogPreferences`：开关（默认开；缺键 / 脏值按开）。
- `WatchdogProcessProbe` / `WatchdogProcessProbing`：libproc 查可执行路径、同路径进程是否在跑、`kill(pid, 0)` 存活判断；可注入假实现。
- `WatchdogAgent` / `WatchdogLoop`：`shouldRun`（环境变量 + `relaunchArgument` 防御）、`runForever`、可单测的 `tick`、`WatchdogLoopHooks`（探测 / 拉起 / 睡 / 时钟 / 环境 / 日志）、拉起请求自动去掉守护环境变量、os.Logger（subsystem = bundle id、category = 配置）。
- `WatchdogAgentRegistration` / `WatchdogAgentService` / `SMAppServiceAgentService`：`SMAppService.agent` 登记 / 注销 / 指纹变化 `unregister → register` / `requiresApproval` / `isSupported`；服务工厂可注入。
- `WatchdogController`（`@MainActor ObservableObject`）：启动写标记 + 手动启动清零 + 登记；退出删标记 + 清状态 + 注销（更新交接不注销）；`setEnabled`；`Status` 枚举（无文案）；`pausedRecoveredAtLaunch`；`atexit` 兜底；`bundle` / `bundleURL` / `defaults` / 探针 / 登记可注入。
- `WatchdogMaintenance`（更新替换 / 安装辅助，纯 Foundation + Darwin）：`prepareForReplacement`（① best-effort `launchctl bootout gui/<uid>/<label>` ② 清旧主进程的 `running.json`，只删 owner pid 匹配 `runningPID` 或 owner 已死的标记，`state.json` 不碰）、`clearRunningMarker`、`bootoutCommand`、`hasWatchdog` / `watchdogPlistURL` / `watchdogLabel` / `candidateWatchdogDirectories`；命令 runner / 存活探针可注入。
- 打包辅助：`Templates/watchdog.plist.template` + `Scripts/render-watchdog-plist.sh`（按 bundle id / 可执行名渲染 `Config/<label>.plist`，默认值与 Swift 配置一致）。
- 文档：`README.md`（架构、状态判定表、5 步接入、维护 API、持久化约定、测试表）、`docs/INTEGRATION.md`（详细步骤、从内嵌实现迁移对照表、AppUpdater / install.sh 约定、已知坑、真机验收清单）。

### 测试

- 90 个 XCTest（7 个测试类）：Policy 18、Store 11、AgentLoop 14、Registration 12、Controller 16、PlistTemplate 5、Maintenance 14。

### 已知留白

- `runForever` 循环、`atexit` 回调、真实 `SMAppService.agent` 登记 / launchd 拉起 / `kill -9` 恢复 / 真实 `launchctl bootout` 未在单测覆盖（需接进真实签名 `.app` 真机验，清单见 `docs/INTEGRATION.md` §6）。
