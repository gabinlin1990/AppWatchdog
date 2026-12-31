# AppWatchdog

macOS 应用的**进程守护**（主进程异常退出后自动恢复）公共 SwiftPM 包，抽自已验证的常驻守护实现（Apache-2.0）。零第三方依赖，只用系统框架：`Foundation` / `Combine` / `ServiceManagement` / `Darwin` / `os`。不含界面、不含本地化文案、不含任何应用特定常量——全部由宿主传入 `WatchdogConfiguration`。

- **只恢复主进程异常退出**：崩溃、`kill -9`、`abort`、任何不走正常退出清理的退出 → 退避宽限期后冷启动；
- **正常退出不恢复**：⌘Q / 菜单退出 / 更新替换退出 / 关机注销 → 不拉起；
- **默认开启**，设置里可关（`UserDefaults` 缺键 = 开）；
- **不写常驻轮询 daemon**：用系统 `launchd`（`SMAppService.agent`）管一个**同二进制的 watchdog 模式**进程，应用内登记 / 注销；
- **重启只做普通冷启动**：不恢复未完成的录制 / 贴图 / 请求 / 草稿等过程状态；
- **只做进程级守护**：helper / 一次性子进程不做进程级守护（宿主在主进程按需重拉即可）；
- **direct 变体专用**：store / 沙盒变体不打包 LaunchAgent plist、不调用本包（与自更新器同等待遇）；
- **更新替换的维护动作有公开 API**（`WatchdogMaintenance`）：best-effort `launchctl bootout` + 清旧 `running.json`，供 AppUpdater / 安装器直接调用，不依赖 AppUpdater。

版本要求：macOS 13+（`SMAppService.agent`），Swift 6 工具链（Swift 5 语言模式）。当前版本 `0.1.0`。

---

## 为什么不做进 AppUpdater

AppUpdater 是自更新器（appcast 验签 / 下载 / 替换 / 回滚）。进程守护是另一件事：它关心的是**进程生命周期**（谁在跑、上次是不是正常退出、要不要拉起、拉起了几次），tShot / tRequest / tDb 都要用，但跟更新渠道、验签、安装替换无关；store 变体要和更新器一样被裁掉、但不能因此把守护绑死在「有自更新」这个条件上。拆成独立包后：

| 包 | 负责 | 依赖关系 |
|---|---|---|
| **AppWatchdog** | 运行标记 / 状态文件 / 判定策略 / LaunchAgent 登记 / 同二进制 watchdog 循环 / 拉起 / 更新替换前的维护 API | 不依赖 AppUpdater |
| AppUpdater | 自更新（发现版本、下载、验签、替换、回滚） | **可以**依赖 AppWatchdog（更新替换前调 `WatchdogMaintenance`） |

方向是 AppUpdater → AppWatchdog，反过来不行；宿主 app 只接其中一个也可以。

---

## 架构

```
  launchd（SMAppService.agent，label = <bundleid>.watchdog，KeepAlive / Aqua / Background）
        │  环境变量 <EXE>_WATCHDOG_AGENT=1（同二进制）
        ▼
┌────────────────────────┐   tick 1s        ┌──────────────────────────────────────┐
│ WatchdogAgent（守护模式）│ ──────────────▶ │ WatchdogLoop.tick                     │
│ 不建界面、不加载 UI      │                 │  读 state.json / running.json          │
│ 只跑 WatchdogLoop       │                 │  WatchdogProcessProbe.isRunning        │
└────────────────────────┘                 │  WatchdogPolicy.evaluate               │
        │ relaunch 时                          └──────────────────────────────────────┘
        │ /usr/bin/open -g <App>.app --args --watchdog-relaunch
        │ （子进程环境里去掉 <EXE>_WATCHDOG_AGENT）
        ▼
┌────────────────────────┐ applicationDidFinishLaunching：写 running.json + 登记 / 重登记 agent
│ 主进程（正常模式）        │ applicationWillTerminate + atexit：删 running.json + 注销 agent
│ WatchdogController       │ setEnabled：开关 + 即时登记 / 注销
└────────────────────────┘ ◀── AppUpdater 更新替换前：WatchdogMaintenance.prepareForReplacement
                               （bootout 旧守护 + 清旧主进程的 running.json）
```

| 组成 | 类型 | 作用 |
|---|---|---|
| `WatchdogConfiguration` | struct | bundle id、label / plist 名、环境变量键、偏好键、tick / 宽限 / 退避 / 窗口 / 上限（可注入） |
| `WatchdogPolicy` | enum（纯函数） | 异常退出判定：`.idle` / `.wait` / `.relaunch` / `.pause`、更新交接判断 |
| `WatchdogStore` | enum（文件 IO） | `running.json` / `state.json` 原子读写 0600、容错、只删自己的 / 陈旧的标记 |
| `WatchdogPaths` | enum（纯函数） | 由可执行文件路径推 `.app` bundle 路径 |
| `WatchdogPreferences` | enum | 开关读取（默认开） |
| `WatchdogAgent` | struct | 守护入口：`shouldRun(configuration:environment:arguments:)` / `runAndExit()` |
| `WatchdogLoop` | class | 守护循环：每跳判定 → 写状态 → 必要时 `open -g` 拉起 |
| `WatchdogProcessProbe` / `WatchdogProcessProbing` | enum / struct | libproc 查可执行路径、同路径进程是否在跑、pid 是否存活（可注入假实现） |
| `WatchdogAgentRegistration` / `WatchdogAgentService` / `SMAppServiceAgentService` | struct / protocol / class | `SMAppService.agent` 登记 / 注销 / 指纹变化重登记（可注入假服务） |
| `WatchdogController` | `@MainActor` class（`ObservableObject`） | 主进程接线：启动写标记 + 登记、退出删标记 + 注销、开关、状态枚举 |
| `WatchdogMaintenance` | enum（纯 Foundation + Darwin） | **更新替换 / 安装辅助**：best-effort `launchctl bootout` + 清旧 `running.json`（`state.json` 不碰）+ 目标 app 识别；可注入命令 runner / 存活探针 |
| `Templates/watchdog.plist.template` + `Scripts/render-watchdog-plist.sh` | 打包辅助 | 按 bundle id / 可执行名渲染 `Config/<label>.plist` |

---

## 状态判定表（`WatchdogPolicy.evaluate`，每个 tick）

| 输入 | 判定 | 说明 |
|---|---|---|
| 主进程在跑（存在另一个同可执行路径的进程，排除守护自己） | `.idle` | 宽限期起点清零 |
| 没有 `running.json` 标记 | `.idle` | 上次是正常退出 / 从未启动 / 标记已被删 → **不拉起** |
| `state.paused == true` | `.idle` | 崩溃循环暂停中，等用户手动启动（启动时清状态） |
| 标记在 + 主进程不在 + 距首次发现（或标记 `startedAt`）未满当前退避档位 | `.wait` | 记下 `absentSince`，下一个 tick 传回；覆盖启动竞速 / 更新交接 |
| 标记在 + 主进程不在 + 宽限期满 + 窗口内异常退出（含这次）< 上限 | `.relaunch` | 删残留标记 → `open -g <bundle> --args <relaunchArgument>`；记一次异常退出、`relaunchCount + 1` |
| 同上但窗口内异常退出（含这次）≥ 上限 | `.pause` | 写 `paused = true`、`pausedAt`；**不再拉起** |

正常退出 vs 异常退出：

- 主进程启动（`applicationDidFinishLaunching`）写 `running.json`（pid / startedAt / version）。
- 正常退出走两条清理路径，**都会删标记**：`applicationWillTerminate` → `WatchdogController.applicationWillTerminate()`；`atexit` 兜底覆盖不走 `willTerminate` 的裸 `exit(0)`。删标记按 pid 只删自己的：更新替换时新版已经把自己的 pid 写进同一个文件，旧版退出不会删掉新版的。
- 异常退出（崩溃 / `kill -9`）走不到清理 → 标记残留 → 守护判定异常 → 拉起。

### 退避 / 上限 / 清零

- **退避序列** `backoffSequence`（默认 `[2, 5, 10, 30]` 秒）：窗口内已有 k 次异常退出时，这次拉起前等 `sequence[min(k, count-1)]`（最后一档饱和）。想用「恒定宽限期」旧语义 → 传 `backoffSequence: []`，退化成 `relaunchGrace`（恒定）。
- **崩溃循环上限**：`crashWindow`（默认 60 秒）内异常退出达到 `maxAbnormalExits`（默认 3 次）→ 本次不拉起，写 `paused = true`。默认 2/5/10/30 + 3 次 / 60 秒的现实效果：第 1 次等 2 秒拉起、第 2 次等 5 秒拉起、第 3 次暂停。
- **窗口滑出**：稳定运行超过 `crashWindow` 后旧记录滑出 → 重新从第 1 档算（`relaunchCount` 累计不清零，仅诊断）。
- **清零**：**下次手动启动**主进程（不带 `relaunchArgument`）→ `state.json` 删除（计数与暂停清零）；`WatchdogController.pausedRecoveredAtLaunch` 为 true 时宿主可在设置页提示一句。守护拉起的实例带 `--watchdog-relaunch` → 保留计数（否则崩溃循环保护失效）。
- 拉起命令失败（`open` 非 0 / 非 `.app` 包）→ 标记写回去，下一轮宽限期后重试，同样计入异常退出次数。

### 拉起方式

`/usr/bin/open -g <bundle> --args <relaunchArgument>`（`Process` 直接传参数数组，不拼 shell）：`-g` 不抢焦点；`open <app>` 走 LaunchServices 冷启动，跟用户自己点图标一样。**拉起前从子进程环境里去掉守护入口变量**（`open` 会把调用方环境传给被拉起的 app，否则新主进程会继承它又进守护模式 → 不建窗口、不写标记）。`shouldRun` 另加防御：带 `relaunchArgument` 的进程即使环境里有入口变量也不进守护模式。

### 更新替换的坑与处理

| 场景 | 处理 |
|---|---|
| 正常自更新（新版先起、旧版 `NSApp.terminate`） | 新版已写自己的标记（pid 新）→ 旧版按 pid 删不到；旧版看到标记是**另一个**主进程的 pid 且那个进程在跑（`WatchdogPolicy.isHandoffToAnotherInstance` + 同可执行路径校验）→ 不注销 agent，交给新版；新版启动按登记指纹变化 `unregister → register` |
| 更新器在 AppTranslocation 只读副本里 `exit(0)`（不走 `willTerminate`） | `atexit` 兜底删标记 → 不误判异常退出 |
| 新版启动中（旧版刚退） | 守护看到同路径主进程在跑 → `.idle`；宽限期兜底 |
| 更新失败回滚旧版 | 照常守护；登记指纹再变回去 → 下次启动再 `unregister → register` |
| AppUpdater 等替换方在替换前（新版起前 / 停旧版后） | 调 `WatchdogMaintenance.prepareForReplacement(...)`：先 `launchctl bootout gui/<uid>/<label>` 停旧守护，再删掉属于旧主进程（`runningPID`）或 owner 已死的 `running.json`（`state.json` 不碰）→ 守护不会在替换中途拉起旧 app、也不会误计异常退出；替换后新 app 启动 `WatchdogController` 按指纹重登记 |
| `install.sh`（shell 安装脚本）覆盖安装（只 SIGTERM 旧进程） | 脚本自己 `launchctl bootout gui/$(id -u)/<label>` + 确认旧进程退出后删掉**属于它 pid** 的 `running.json`（与 `WatchdogMaintenance` 同一语义；字段约定 `running.json` 里 `"pid": <数字>`）；`state.json` 不碰；新版启动按指纹重登记 |

---

## 快速接入（5 步）

### 0. `Package.swift`

```swift
dependencies: [
    // 开发期用本地路径；正式用 git URL + tag
    .package(path: "../AppWatchdog"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "AppWatchdog", package: "AppWatchdog"),
    ]),
]
```

### 1. 配置 + 主入口最前面拦截守护模式

```swift
import AppWatchdog

let watchdogConfiguration = WatchdogConfiguration(
    bundleIdentifier: "io.github.example.MyApp",
    executableName: "MyApp",
    applicationSupportSubdirectory: "MyApp"   // 想沿用已有数据目录名时显式传
)

@main
enum Launcher {
    static func main() {
        // 必须放在 CLI / --self-test / 数据迁移 / 任何界面初始化之前：
        // 守护模式不建 NSApplication、不加载 SwiftUI，只跑纯 Foundation 的 1 秒一跳循环。
        if WatchdogAgent.shouldRun(configuration: watchdogConfiguration) {
            WatchdogAgent(configuration: watchdogConfiguration).runAndExit()
        }
        // ... CLIEntry / SelfTestEntry / AppDataMigration ...
        MyApp.main()
    }
}
```

### 2. App 启动：写 running 标记 + 登记 LaunchAgent

```swift
final class AppDelegate: NSObject, NSApplicationDelegate {
    let watchdog = WatchdogController(configuration: watchdogConfiguration)

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchdog.applicationDidFinishLaunching()
        // ... 其余启动逻辑
    }
}
```

### 3. 正常退出：删标记 + 注销 agent（`atexit` 兜底已在 controller 内自动装）

```swift
    func applicationWillTerminate(_ notification: Notification) {
        watchdog.applicationWillTerminate()
    }
}
```

### 4. 设置开关 + 状态映射（宿主负责本地化文案）

```swift
// controller 是 ObservableObject：SwiftUI 里直接 @StateObject / @ObservedObject 订阅
Toggle("异常退出后自动重新打开", isOn: Binding(
    get: { watchdog.enabled },
    set: { watchdog.setEnabled($0) }
))
Text(hostStatusText(watchdog.status))
if watchdog.pausedRecoveredAtLaunch {
    Text("上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用。")
}
```

```swift
func hostStatusText(_ status: WatchdogController.Status) -> String {
    switch status {
    case .unsupported:      return L10n.t("当前构建不支持（需为打包后的 .app）", "Not available in this build")
    case .disabled:         return L10n.t("已关闭", "Off")
    case .enabled:          return L10n.t("运行中（系统后台已登记）", "Active (registered with the system)")
    case .requiresApproval: return L10n.t("需在「系统设置 → 通用 → 登录项与扩展」允许在后台运行", "Allow background running in System Settings")
    case .notRegistered:    return L10n.t("未登记", "Not registered")
    case .failed(let m):    return L10n.t("登记失败：\(m)", "Registration failed: \(m)")
    }
}
```

### 5. 打包：渲染 plist → 拷进 bundle（签名之前）→ 签名

```sh
# 生成仓库里的 plist 源文件（进 git；之后每次发版沿用）
Scripts/render-watchdog-plist.sh \
    --bundle-id io.github.example.MyApp \
    --executable MyApp \
    --output Config/io.github.example.MyApp.watchdog.plist
```

打包脚本里（direct 变体）：

```sh
WATCHDOG_LABEL="io.github.example.MyApp.watchdog"
mkdir -p "${CONTENTS}/Library/LaunchAgents"
cp "Config/${WATCHDOG_LABEL}.plist" "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
plutil -lint "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
# ↑ 必须在 codesign 之前（签名会封存 bundle 内容）
```

store / 沙盒变体：**不打包** `Contents/Library/LaunchAgents`，对应源码用编译条件整块裁掉（不要 import AppWatchdog / 不要调用 controller）；打包脚本断言 store 产物里没有该目录。

---

## 更新替换：AppUpdater / 安装器怎么调（`WatchdogMaintenance`）

API 在包里、纯 Foundation + Darwin，`AppUpdaterCore` / `AppUpdaterUI` 可以直接 `import AppWatchdog` 调用；包本身不依赖 AppUpdater。约定：

- **AppUpdater 更新替换前**（准备停掉旧主进程 / 替换 bundle 之前）调 `WatchdogMaintenance.prepareForReplacement(...)`：
  ① best-effort `launchctl bootout gui/<uid>/<label>`（没登记 / 已停 / launchctl 非 0 都**不抛错**，只记退出码）；
  ② 清掉旧主进程的 `running.json`（只删 owner pid 匹配 `runningPID` 或 owner 已死的标记；`state.json` 一律不碰）。
- **替换后**由**新 app 自己启动**（`WatchdogController.applicationDidFinishLaunching`）按登记指纹 `unregister → register` 重新登记 LaunchAgent。
- **`install.sh`**（shell 安装脚本）仍按 shell 约定自己 `launchctl bootout` + 清 `running.json`（同一语义，不依赖 Swift API）。

```swift
import AppWatchdog

// 更新替换前：
let report = WatchdogMaintenance.prepareForReplacement(
    appAt: targetAppURL,          // /Applications/MyApp.app —— 用来读 Info.plist 的 bundle id / 可执行名 / plist Label
    bundleIdentifier: nil,        // 也可直接给；不给就从 app 的 Info.plist 读
    applicationSupportSubdirectory: nil,   // nil = 按 [bundle id, 可执行名, 应用名] 候选找；知道确切目录就传
    runningPID: oldMainProcessPID // 可选：标记里 pid 等于它时即使进程还活着也删
)
// report.bootoutCommand / report.bootoutExitCode / report.removedMarkerPaths / report.keptMarkerPaths
// report.label / report.bundleIdentifier / report.appHasWatchdogPlist
```

| API | 作用 |
|---|---|
| `WatchdogMaintenance.prepareForReplacement(appAt:bundleIdentifier:applicationSupportSubdirectory:runningPID:label:uid:commandRunner:isProcessAlive:applicationSupportDirectory:fileManager:)` | 一步做完 ① + ②，返回 `WatchdogMaintenanceReport` |
| `WatchdogMaintenance.clearRunningMarker(appAt:bundleIdentifier:applicationSupportSubdirectory:runningPID:isProcessAlive:applicationSupportDirectory:fileManager:)` | 只清 `running.json`（不 bootout、不碰 `state.json`）→ `(removed, kept)` |
| `WatchdogMaintenance.bootoutCommand(label:uid:)` | 生成 `launchctl bootout gui/<uid>/<label>` 命令（诊断 / 日志 / 自己执行） |
| `WatchdogMaintenance.hasWatchdog(appAt:bundleIdentifier:fileManager:)` / `watchdogPlistURL(appAt:bundleIdentifier:fileManager:)` | target app bundle 里是否有守护 LaunchAgent plist |
| `WatchdogMaintenance.watchdogLabel(appAt:bundleIdentifier:fileManager:)` | label：bundle 内 plist 的 `Label` → 否则 `<bundleIdentifier>.watchdog` |
| `WatchdogMaintenance.candidateWatchdogDirectories(appAt:bundleIdentifier:applicationSupportSubdirectory:watchdogDirectoryName:applicationSupportDirectory:fileManager:)` | 该 app 可能的 `~/Library/Application Support/<subdir>/watchdog` 目录（按顺序、去重） |

细节：

- `label` 默认取目标 app bundle 内 `Contents/Library/LaunchAgents/*.watchdog.plist` 的 `Label`（与 `SMAppService` 登记的完全一致），没有 plist 才退到 `<bundleIdentifier>.watchdog`；可用 `label:` 显式覆盖。
- `runningPID` 传 nil = 只删 owner 已死的标记；传了 = 标记 pid 等于它（即将被替换的旧进程）也删。
- 标记文件存在但读不出有效 pid（坏 JSON / 没 pid）→ **不动**（守护也把它当「没有标记」，不会误拉起）。
- 命令执行走 `WatchdogCommandRunner`（默认 `Process` 直接传参数数组，不经 shell）；测试注入假 runner 记录调用。
- 这个 API **不写标记、不登记、不删 `state.json`**。

---

## 文件与持久化约定

默认目录（非沙盒）：`~/Library/Application Support/<applicationSupportSubdirectory>/watchdog/`，目录 0700。

| 文件 | 内容 / 谁写 |
|---|---|
| `running.json` | `{ "schemaVersion": 1, "pid": …, "startedAt": …, "version": "…" }`；主进程启动写、正常退出删（0600）。字段名是跨进程约定（守护读它、安装脚本按 `"pid"` 匹配清理） |
| `state.json` | `{ "schemaVersion", "abnormalExits": [unix 秒…], "paused", "pausedAt", "lastRelaunchAt", "relaunchCount" }`；守护写，手动启动 / 关闭守护 / 正常退出时删除（0600） |
| LaunchAgent | 由 `SMAppService.agent(plistName:)` 按 bundle 内 plist 维护登记项（`launchctl print gui/$UID/<label>` 可查）；不要手写 `~/Library/LaunchAgents` 里的文件 |
| 日志 | 统一日志 `subsystem = <bundleIdentifier>`，`category = <logCategory>`（默认 `Watchdog`）；不打印秘密 |

坏文件 / 缺字段 / 未知字段一律容错：标记读不出当没有标记（不拉起）；状态读不出当默认状态（零计数、未暂停），不崩。

偏好键（`UserDefaults`）：

| 键 | 默认值 | 说明 |
|---|---|---|
| `crashWatchdogEnabled` | 缺键 / 非布尔值 → **true** | 设置开关；可在 `WatchdogConfiguration.enabledDefaultsKey` 自定义 |
| `crashWatchdog.registeredBundleFingerprint` | 无 | 上次成功登记时的指纹 = `版本 (build)|可执行文件大小|修改时间秒`；可在 `registeredFingerprintDefaultsKey` 自定义 |

默认命名（`WatchdogConfiguration` 派生）：

| 字段 | 默认值 |
|---|---|
| `label` | `<bundleIdentifier>.watchdog` |
| `plistName` | `<label>.plist` |
| `plistRelativePathInBundle` | `Contents/Library/LaunchAgents/<plistName>` |
| `bundleProgramRelativePath` | `Contents/MacOS/<executableName>` |
| `agentEnvironmentKey` | bundle id 最后一段大写（非字母数字 → `_`）+ `_WATCHDOG_AGENT`（`io.github.example.MyApp` → `MYAPP_WATCHDOG_AGENT`；推不出 → `APPWATCHDOG_AGENT`） |
| `applicationSupportSubdirectory` | `<bundleIdentifier>`（想沿用已有目录名就显式传） |

`SMAppService.agent` 的硬性要求（决定了默认命名）：

- plist 必须在调用方 app bundle 的 `Contents/Library/LaunchAgents/<plistName>`；`plistName` = `<label>.plist`；
- plist 用 `BundleProgram`（bundle 相对路径 `Contents/MacOS/<executableName>`）而不是绝对路径 `ProgramArguments`；同二进制靠环境变量进守护模式；
- 必须代码签名；app 更新了 plist 或可执行文件后要重新登记（先注销再登记）——由登记指纹自动处理；
- `requiresApproval`（用户在「系统设置 → 通用 → 登录项与扩展」关了后台运行）→ 不重复 register，状态提示。

`isSupported`（`WatchdogAgentRegistration.isSupported` / `WatchdogController.isSupported`）：只有「打包成 `.app` 且 bundle 内有那个 plist」才可能登记；测试 runner / 裸可执行文件 / 未打包 plist 的构建 → `false`，所有 `SMAppService` 调用跳过，`WatchdogController` 在 `applicationDidFinishLaunching` 直接落到 `.unsupported`（不写标记、不登记）。

---

## 明确不做 / 局限

- 不恢复进行中的操作：重启就是普通冷启动，只恢复磁盘上已持久化的状态。
- 不做 helper / 子进程级守护：helper 由主进程按需拉起 / 用完自退；崩溃由主进程按自己的错误处理（大多数场景重拉一次就够）。
- `kill -9` / 活动监视器「强制退出」算异常退出并被拉起（设计定义内）；不想被拉起：⌘Q 正常退出，或关掉开关。
- 主进程在启动极早期就崩（`applicationDidFinishLaunching` 写标记之前）不会触发拉起（没有标记 = 视为干净状态），这是留白。
- 会话级：登记在本次运行期间有效（正常退出会注销）；不跨登录残留。若 app 被直接拖进废纸篓而未正常退出，系统「登录项与扩展」里可能留一条失效后台项，可在系统设置里移除；重装后正常退出一次也会注销。
- 卸载残留 / 开发机 ad-hoc 包多副本被 BTM 拒登记等系统级现象，见 [docs/INTEGRATION.md](docs/INTEGRATION.md) 的「已知坑」一节。

---

## 测试

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

90 个 XCTest（7 个测试类 + 公共 TestSupport），覆盖：

| 测试类 | 数量 | 覆盖 |
|---|---|---|
| `WatchdogPolicyTests` | 18 | 配置派生（label / plist / env key）、默认目录、`.app` 路径推导、主进程在跑 idle、无标记 idle（正常退出不恢复）、宽限期→拉起、标记 `startedAt`、退避序列 2/5/10/30 逐档、窗口滑出回第 1 档、3 次 / 60 秒暂停、暂停后 idle、手动清零恢复、窗口边界、自定义窗口 / 上限、更新交接 |
| `WatchdogStoreTests` | 11 | 标记 / 状态往返 + 0600 + 0700 目录、坏 JSON / 缺字段 / 未知字段容错、只删自己的标记、陈旧标记清理（owner 存活不删 / 已死才删 / 不动 `state.json`）、偏好默认开 + 持久化 + 自定义键 |
| `WatchdogAgentLoopTests` | 14 | `shouldRun` 环境变量 / 参数防御、自定义键 / 值、tick idle / 等待→拉起 / 拉起请求参数 / 去掉守护环境变量（含自定义键）/ 拉起失败回写标记并重试 / 第 3 次暂停 / 每跳从磁盘重读暂停状态 / 裸可执行文件不拉起、状态不变不重写、`WatchdogRelaunchRequest`、`makeLoop` 接线、真实 libproc / `kill` 探针 |
| `WatchdogRegistrationTests` | 12 | 非 .app / bundle 缺 plist → 不支持、首次登记、指纹一致跳过、指纹变化 `unregister→register`、无指纹重登记、`notFound` 登记、`requiresApproval` / `unknown` 不登记、登记失败不记指纹、注销清指纹且静默、自定义 plist 名 / 指纹键 |
| `WatchdogControllerTests` | 16 | 初始状态、启动写标记 + 登记、手动启动清零 + 暂停提示、守护拉起保留计数、关掉开关清理、开关切换、同值 no-op、自定义偏好键、正常退出删标记 + 清状态 + 注销、更新交接（新版在跑 → 不注销不删新版标记；交接 owner 不在跑 → 照常注销）、不支持 bundle 不写不登记、登记失败 / `requiresApproval` 状态、指纹变化重登记、版本 / 指纹格式 |
| `WatchdogPlistTemplateTests` | 5 | 模板占位符、渲染脚本（`sh` 实跑）产物与 `WatchdogConfiguration` 常量一致、覆盖参数、环境变量名推导与 Swift 一致、缺参 / 非法参数报错 |
| `WatchdogMaintenanceTests` | 14 | 更新替换 API：bootout 命令 + 退出码记录、bootout 失败 best-effort、先 bootout 再清标记的顺序、owner 存活保留 / `runningPID` 匹配删除 / 不匹配保留、`state.json` 不碰、坏标记不动、无身份信息 no-op、从 app bundle 解析 bundle id / plist label / 自定义 label 覆盖、无 subdirectory 时按可执行名候选找、显式 subdirectory 只动指定目录、`hasWatchdog` / `watchdogPlistURL` / `watchdogLabel`、候选目录去重、命令 runner 真实执行（`/usr/bin/true` → 0；不存在 → -1） |

未在单测里覆盖的：`WatchdogLoop.runForever()`（无限循环，只测了 `tick`）、`atexit` 回调本身（`atexit` 只接受无捕获 C 函数指针；逻辑与 `applicationWillTerminate` 的删标记相同）、真实 `SMAppService.agent` 登记 / launchd 拉起 / `kill -9` 恢复 / 真实 `launchctl bootout`（要接进真实签名 .app 后真机验，见 docs/INTEGRATION.md「真机验收清单」）。

---

## 目录结构

```
AppWatchdog/
├── Package.swift
├── LICENSE                     Apache-2.0
├── README.md
├── CHANGELOG.md
├── Sources/AppWatchdog/
│   ├── WatchdogConfiguration.swift
│   ├── WatchdogModels.swift            running 标记 / 状态 / 判定结果 / 拉起请求 / 命令
│   ├── WatchdogPolicy.swift            判定纯函数 + .app 路径推导
│   ├── WatchdogStore.swift             running.json / state.json 读写
│   ├── WatchdogPreferences.swift       开关（默认开）
│   ├── WatchdogProcessProbe.swift      libproc / kill 探测（可注入）
│   ├── WatchdogAgent.swift             守护入口 + WatchdogLoop
│   ├── WatchdogService.swift           SMAppService.agent 封装 + 登记
│   ├── WatchdogController.swift        主进程接线（@MainActor ObservableObject）
│   └── WatchdogMaintenance.swift       更新替换 / 安装辅助（bootout + 清标记 + 识别）
├── Templates/watchdog.plist.template
├── Scripts/render-watchdog-plist.sh
├── Tests/AppWatchdogTests/     7 个测试文件 + TestSupport
└── docs/INTEGRATION.md
```

## License

Apache-2.0，见 [LICENSE](LICENSE)。
