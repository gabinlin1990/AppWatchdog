# 接入指南（INTEGRATION）

> 返回 [README](../README.md)

本文细说把 AppWatchdog 接进一个 macOS app 的每一步、从「内嵌实现」迁移的对照表、AppUpdater 的调用方式、`install.sh` 约定、已知坑和真机验收清单。总览与 API 表见 [README](../README.md)。

---

## 1. 宿主侧要提供什么

| 项 | 谁提供 | 说明 |
|---|---|---|
| `WatchdogConfiguration` | 宿主 | bundle id、可执行文件名、应用数据目录名、（可选）label / 偏好键 / 节奏 |
| 主入口的守护模式拦截 | 宿主 | `if WatchdogAgent.shouldRun(configuration:) { WatchdogAgent(configuration:).runAndExit() }`，必须在 CLI / 自检 / 迁移 / 界面初始化之前 |
| `applicationDidFinishLaunching` / `applicationWillTerminate` 调用 | 宿主 | `WatchdogController` 两个方法 |
| 设置页开关 + 状态文案 | 宿主 | `controller.enabled` / `setEnabled(_:)` / `status` / `pausedRecoveredAtLaunch`；**包内没有任何文案** |
| LaunchAgent plist | 宿主打包脚本 | `Scripts/render-watchdog-plist.sh` 生成 `Config/<label>.plist` → 拷进 `Contents/Library/LaunchAgents/`（签名之前） |
| store 变体裁剪 | 宿主 | 编译条件整块裁掉（或干脆不 import / 不调用）；不打包 plist；打包脚本断言 store 产物没有 `Library/LaunchAgents` |
| 更新替换前的维护调用 | AppUpdater 或宿主 | `WatchdogMaintenance.prepareForReplacement(...)`；或 `install.sh` 走 shell 约定 |

包里**不会**出现的东西（这些留在各 app）：L10n 文案、设置页视图、开关默认值在设置 UI 上的呈现、plist 实例文件、`AppVariant` / 编译条件宏。

---

## 2. 接入步骤（详细）

### 2.1 依赖

```swift
// Package.swift
.package(path: "../AppWatchdog")          // 开发期
// 或 .package(url: "https://github.com/<org>/AppWatchdog.git", from: "0.1.0")
```

Xcode 工程：把本地包加入 Package Dependencies，目标里链接 `AppWatchdog` 产品。

### 2.2 配置

```swift
import AppWatchdog

enum WatchdogSetup {
    static let configuration = WatchdogConfiguration(
        bundleIdentifier: "io.github.example.MyApp",
        executableName: "MyApp",                  // Contents/MacOS/<这个名字>
        applicationSupportSubdirectory: "MyApp"   // 见 §3 迁移表：想沿用已有目录名必须显式传
    )
}
```

`WatchdogConfiguration` 字段全表：

| 字段 | 默认值 | 何时改 |
|---|---|---|
| `bundleIdentifier` | 必填 | — |
| `executableName` | 必填 | — |
| `applicationSupportSubdirectory` | `bundleIdentifier` | 沿用已有数据目录名（如 `tRequest` / `tShot` / `tDb`） |
| `watchdogDirectoryName` | `watchdog` | 一般不改（文件布局约定） |
| `label` | `<bundleIdentifier>.watchdog` | 已有登记换了 label 时 |
| `plistName` | `<label>.plist` | 同上 |
| `plistRelativePathInBundle` | `Contents/Library/LaunchAgents/<plistName>` | 不改（SMAppService 硬性要求） |
| `bundleProgramRelativePath` | `Contents/MacOS/<executableName>` | 不改（plist 的 BundleProgram） |
| `agentEnvironmentKey` | `<EXE 大写>_WATCHDOG_AGENT` | 已有环境变量名不同时；不要改已发布的值（plist 与二进制要一致） |
| `agentEnvironmentValue` | `1` | 一般不改 |
| `relaunchArgument` | `--watchdog-relaunch` | 不改（已发布约定） |
| `enabledDefaultsKey` | `crashWatchdogEnabled` | 想按应用隔开偏好键时；沿用已有键就别改 |
| `registeredFingerprintDefaultsKey` | `crashWatchdog.registeredBundleFingerprint` | 同上 |
| `logCategory` | `Watchdog` | 日志分类名（`log stream --predicate 'category == "Watchdog"'`） |
| `tickInterval` | `1.0` | 守护轮询间隔 |
| `relaunchGrace` | `2.0` | 首次宽限期；`backoffSequence` 为空时全程用它 |
| `backoffSequence` | `[2, 5, 10, 30]` | 连续异常退出的退避；**传 `[]` = 恒定 `relaunchGrace`**（旧语义） |
| `crashWindow` | `60.0` | 崩溃计数窗口 |
| `maxAbnormalExits` | `3` | 窗口内上限 → 暂停 |

### 2.3 主入口（守护模式）

```swift
@main
enum MyAppLauncher {
    static func main() {
        #if !MYAPP_STORE
        if WatchdogAgent.shouldRun(configuration: WatchdogSetup.configuration) {
            WatchdogAgent(configuration: WatchdogSetup.configuration).runAndExit()
        }
        #endif
        if let code = CLIEntry.runIfRequested(arguments: CommandLine.arguments) { exit(code) }
        if let code = SelfTestEntry.runIfRequested(arguments: CommandLine.arguments) { exit(code) }
        #if !MYAPP_STORE
        AppDataMigration.runIfNeeded()
        #endif
        MyApp.main()
    }
}
```

- 守护分支返回 `Never`（`runForever` 里的 `while true`），不会走到后面的代码；不建 `NSApplication`、不加载界面。
- 环境变量 + `--watchdog-relaunch` 双条件：守护拉起的**主进程**即使继承了环境变量也不会再进守护模式。

### 2.4 AppDelegate

```swift
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let watchdog: WatchdogController

    override init() {
        watchdog = WatchdogController(configuration: WatchdogSetup.configuration)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        #if !MYAPP_STORE
        watchdog.applicationDidFinishLaunching()
        #endif
        // ...
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if !MYAPP_STORE
        watchdog.applicationWillTerminate()
        #endif
        // ...
    }
}
```

`WatchdogController` 的线程 / 隔离：`@MainActor`（`ObservableObject`，`@Published enabled/status/pausedRecoveredAtLaunch`）；`applicationDidFinishLaunching` / `applicationWillTerminate` / `setEnabled` / `refreshRegistrationStatus` 都在主线程调。

`atexit` 兜底：`applicationDidFinishLaunching`（开关开时）会装一次 `atexit(watchdogAtexitCleanup)`（删自己的 running 标记）。想关掉（比如测试里）→ `WatchdogController(..., installsAtexitHandler: false)`。

### 2.5 设置页

```swift
struct WatchdogSettingsSection: View {
    @ObservedObject var watchdog: WatchdogController
    var body: some View {
        Section("进程守护") {
            Toggle("异常退出后自动重新打开", isOn: Binding(
                get: { watchdog.enabled },
                set: { watchdog.setEnabled($0) }
            ))
            Text(statusText(watchdog.status))
            if watchdog.pausedRecoveredAtLaunch {
                Text("上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用。")
            }
        }
    }
}
```

`WatchdogController.Status` → 宿主文案（示例见 README §4；文案全部归宿主，包内不硬编码）。

### 2.6 打包

1. 生成 plist 源（提交进 git）：

```sh
Scripts/render-watchdog-plist.sh \
    --bundle-id io.github.example.MyApp \
    --executable MyApp \
    --output Config/io.github.example.MyApp.watchdog.plist
```

2. 构建脚本（direct 变体）——**先拷 plist 再签名**：

```sh
WATCHDOG_LABEL="io.github.example.MyApp.watchdog"
if [ -f "Config/${WATCHDOG_LABEL}.plist" ]; then
  mkdir -p "${CONTENTS}/Library/LaunchAgents"
  cp "Config/${WATCHDOG_LABEL}.plist" "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  plutil -lint "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  codesign --force --options runtime ... "${APP_PATH}"     # 在拷贝之后
else
  echo "direct 变体缺少进程守护 plist" >&2; exit 1
fi
```

3. 打包断言（建议照做，参考已接入项目的 CI）：

- direct 产物：`Contents/Library/LaunchAgents/<label>.plist` 存在；`plist["Label"] == <label>`；`BundleProgram == Contents/MacOS/<exe>`；`EnvironmentVariables == { <env key>: <env value> }`（且只有这一项）；`RunAtLoad = true`、`KeepAlive = true`、`ThrottleInterval = 10`、`LimitLoadToSessionType = Aqua`、`ProcessType = Background`；没有 `ProgramArguments`；二进制里含环境变量键字符串。
- store 产物：没有 `Contents/Library/LaunchAgents` 目录；二进制里没有守护常量 / 符号 / 环境变量键字符串（编译期 `#if !<APP>_STORE` 整块裁掉）。

### 2.7 store / 沙盒变体

- 不打包 LaunchAgent plist（打包脚本断言）。
- 用编译条件把「import AppWatchdog / WatchdogAgent / WatchdogController / WatchdogMaintenance」整块裁掉；要么整仓不链接这个包（更彻底）。
- 沙盒里 `SMAppService.agent` 的可用性 / 上架审核风险另说——本包按 direct 变体设计。

---

## 3. 从内嵌实现迁移

已有内嵌守护实现的 app（例如把 `ProcessWatchdog.swift` + `WatchdogAgent.swift` + `WatchdogController.swift` 放在 app 内）切到本包时的对照：

| 内嵌实现 | 本包 | 说明 |
|---|---|---|
| 常量 `label` / `plistName` / `plistRelativePathInBundle` / `bundleProgramRelativePath` / `agentEnvironmentKey` / `relaunchArgument` / `enabledDefaultsKey` / `registeredFingerprintDefaultsKey` | `WatchdogConfiguration` 同名字段 | 默认值与已发布约定一致；不同就显式传 |
| `WatchdogConstants.tickInterval` / `relaunchGrace` / `crashWindow` / `maxAbnormalExits` | 配置同名字段 | 旧实现恒定 3 秒宽限期 → 传 `relaunchGrace: 3.0, backoffSequence: []`（等于旧语义）；想用 2/5/10/30 退避就用默认 |
| 目录 `~/Library/Application Support/<AppName>/watchdog/`（如 `tRequest`） | `applicationSupportSubdirectory: "<AppName>"` | 必须显式传，否则默认是 bundle id，旧数据 / 旧标记找不到 |
| `WatchdogRunningMarker` / `WatchdogState` / `WatchdogEvaluation` | 同名同字段 | `running.json` / `state.json` 文件名、JSON 字段名不变 → 已有文件直接可读、install 脚本的 `"pid"` 匹配继续有效 |
| `WatchdogPolicy.evaluate(now:mainRunning:marker:state:absentSince:)` | 多一个 `configuration:` 参数 | 纯函数逻辑不变（退避序列为空时与恒定宽限期完全等价） |
| `WatchdogPolicy.isHandoffToAnotherInstance` | 同名 | — |
| `WatchdogPaths.bundlePath(forExecutablePath:)` | 同名 | — |
| `WatchdogStore.defaultDirectory(applicationSupportDirectory:)` | `defaultDirectory(configuration:applicationSupportDirectory:)` | — |
| `WatchdogStore.*` 其余函数 | 同名（`removeMarkerIfOwned` 改为返回 `Bool`，`@discardableResult`） | 另加 `removeMarkerIfStale(in:isProcessAlive:)` |
| `WatchdogPreferences.isEnabled(defaults:)` / `setEnabled(_:defaults:)` | 同名可继续调（默认键 `crashWatchdogEnabled`）；也能传配置 | — |
| `WatchdogAgent.shouldRun(environment:arguments:)` / `runAndExit()` | `WatchdogAgent.shouldRun(configuration:...)`（static）/ `WatchdogAgent(configuration:).runAndExit()` | 实例方法 `shouldRun(environment:arguments:)` 也有 |
| `WatchdogLoop` | 同名，钩子注入化（`WatchdogLoopHooks` + `WatchdogProcessProbing`） | 生产用默认 `.live(configuration:)`；`defaultDirectory` 走配置 |
| `WatchdogProcessProbe` | 同名，另加 `isAlive(pid:)` 与 `WatchdogProcessProbing.live` | — |
| `WatchdogAgentRegistration`（依赖 app 的 `AppVariant.supportsProcessWatchdog`） | 同名 struct，不再看变体，只看 `isSupported`（`.app` + bundle 有 plist）；服务工厂可注入 | 变体门控交回宿主（编译期裁剪 / 不调用） |
| `WatchdogController`（依赖 `L10n` / `AppVariant`） | 同名 `@MainActor ObservableObject`，`Status` 枚举无文案；`bundle:` / `bundleURL:` / `probe:` / `registration:` 可注入 | 文案、设置 UI 留在宿主 |
| `WatchdogController.statusText(for:)` / `bundleVersion()` / `registrationFingerprint()` | `bundleVersion(bundle:)` / `registrationFingerprint(bundle:)` 保留；`statusText` 删除（宿主映射） | — |
| 打包脚本里的 plist 拷贝 / 断言 | `Templates/watchdog.plist.template` + `Scripts/render-watchdog-plist.sh` | 渲染结果与旧 `Config/<label>.plist` 语义一致（见下） |

一个照 tRequest 现有值配置的示例（迁移期用；等 tRequest 军师切换时照抄）：

```swift
let configuration = WatchdogConfiguration(
    bundleIdentifier: "io.github.gabinlin1990.trequest",
    executableName: "tRequest",
    applicationSupportSubdirectory: "tRequest",   // 旧目录名，数据 / 标记 / 偏好全部复用
    relaunchGrace: 3.0,
    backoffSequence: []                            // 旧实现：恒定 3 秒宽限期
)
// 派生结果：label = io.github.gabinlin1990.trequest.watchdog
//           plistName = io.github.gabinlin1990.trequest.watchdog.plist
//           agentEnvironmentKey = TREQUEST_WATCHDOG_AGENT（与旧常量一致）
//           enabledDefaultsKey = crashWatchdogEnabled / registeredFingerprintDefaultsKey = crashWatchdog.registeredBundleFingerprint
```

注意：
- 旧 plist 是用 tRequest 仓库的 `Config/io.github.gabinlin1990.trequest.watchdog.plist` 打进去的；切换到本包后 plist 内容/命名不变，**已登记指纹与 launchd 登记不用变**（指纹只跟版本 + 可执行文件大小/mtime 有关）。
- 若宿主想改用 2/5/10/30 退避（全局规范示例），那是行为变更，需要各自决定（不在本包的迁移里替宿主决定）。

---

## 4. AppUpdater 如何调用（更新替换）

约定了这套动作归 AppUpdater：**AppUpdater 依赖本包**（`.package(url: ..., AppWatchdog)`），在准备停旧进程 / 替换 bundle 之前调：

```swift
import AppWatchdog

let report = WatchdogMaintenance.prepareForReplacement(
    appAt: installedAppURL,            // /Applications/MyApp.app（读 Info.plist + bundle 内 plist Label）
    bundleIdentifier: nil,             // 或直接给
    applicationSupportSubdirectory: nil, // nil = 按 [bundle id, 可执行名, 应用名] 候选找；知道确切目录就传
    runningPID: oldMainProcessPID      // 可选
)
// report.bootoutExitCode（nil = 没执行；非 0 = best-effort 失败 / 没登记，不抛错）
// report.removedMarkerPaths / report.keptMarkerPaths
```

顺序与行为（`prepareForReplacement` 内部保证）：

1. `label` = 目标 app bundle 内 `Contents/Library/LaunchAgents/*.watchdog.plist` 的 `Label`（没有 plist 才用 `<bundleIdentifier>.watchdog`）。
2. ① 执行 `/bin/launchctl bootout gui/<uid>/<label>`（`Process` 直接传参数数组）。没登记 / 已停 / 失败 → 只是退出码非 0，**不抛错**。
3. ② 清 `running.json`：候选目录 = 显式 `applicationSupportSubdirectory` 或 `[bundleIdentifier, CFBundleExecutable, CFBundleName, <app 文件名>]`；每个存在的 `running.json`：
   - 能读出有效 pid 且（`pid == runningPID` 或 `owner` 已死）→ 删；
   - owner 还活着且不是 `runningPID` → 保留；
   - 读不出有效 pid（坏 JSON / 没 pid）→ 不动。
4. `state.json` **一律不碰**；本 API 不写标记、不登记。

替换完成后由新 app 自己的 `WatchdogController.applicationDidFinishLaunching()` 按登记指纹（版本 + 可执行文件大小 + 修改时间）`unregister → register` 重新登记 agent——这一步不需要 AppUpdater 做任何事。

> AppUpdater 自己如果拿不到「旧主进程 pid」：可以不传 `runningPID`，但要确保是在旧进程**已经退出**之后再调 `prepareForReplacement`（否则 owner 还活着的标记会被保留——这是保守语义）。或者先停守护（bootout），再停旧进程，再调 `clearRunningMarker(...)` 单独清标记（此时旧 pid 已死 → 会删）。

### 4.1 `install.sh` 约定（shell，不依赖 Swift API）

```sh
WATCHDOG_LABEL="<bundle id>.watchdog"                       # 或从 bundle 内 plist 读 Label
WATCHDOG_MARKER="${HOME}/Library/Application Support/<subdir>/watchdog/running.json"

# ① 先停守护（没登记时 launchctl 会报错 → 忽略）
launchctl bootout "gui/$(id -u)/${WATCHDOG_LABEL}" 2>/dev/null || true

# ② 停旧进程并等它退出后，只删属于这些 pid 的 running.json（state.json 不动）
OLD_PIDS="..."   # 从目标路径匹配到的旧主进程
kill -TERM $OLD_PIDS 2>/dev/null || true
# ... 等待退出 ...
if [ -f "$WATCHDOG_MARKER" ]; then
  MARKER_PID="$(sed -nE 's/.*"pid"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$WATCHDOG_MARKER" | head -1)"
  for pid in $OLD_PIDS; do
    if [ "$MARKER_PID" = "$pid" ]; then rm -f "$WATCHDOG_MARKER"; break; fi
  done
fi
```

语义与 `WatchdogMaintenance` 一致：不改 `state.json`、不删别人 pid 的标记。

---

## 5. 已知坑（来自已验证实现 + 本包泛化时确认）

1. **`open -g` 会传环境变量**：守护拉起主进程前必须去掉守护入口变量（`WatchdogLoop.relaunchRequest` 已做），`shouldRun` 另加 `--watchdog-relaunch` 防御。
2. **`paused` 不能缓存在内存**：手动启动清零 `state.json` 后守护仍须能拉起 → `tick` 每跳从磁盘重读（已做）。
3. **更新交接判断不能用「同路径别的进程在跑」**：守护自己与主进程同二进制同路径 → 永远误判 → 用 `running.json` 里的 pid 是不是另一个主进程（`isHandoffToAnotherInstance` + `hintPid` 校验，已做）。
4. **登记只记版本号不够**：本地重建同版本二进制后，旧登记（ad-hoc 按 cdhash 约束）对不上 → launchd 拒拉起（`EX_CONFIG 78`）→ 指纹 = 版本 + 可执行文件大小 + mtime，变了就 `unregister → register`（已做）。
5. **正常退出要清 `state.json`**（崩溃计数 / 暂停）。
6. **`SIGTERM` / `kill -9` 杀旧进程会残留标记**：安装脚本 / 替换工具必须 bootout + 清标记（本包 `WatchdogMaintenance` 提供），否则守护会在替换半途拉起旧 app、还计一次异常退出。
7. **开发机 ad-hoc + 同 bundle id 多副本**：BTM 可能拒绝再次登记（`Register rejected by BTM` / `cdhash ... status=-67050`）；重建后的 ad-hoc 包首次登记也可能被 `OS_REASON_CODESIGNING` 拒首跳，正常退出再打开一次恢复。Apple Development 签名的发布包 requirement 是证书 CN + `anchor apple generic`，正常单副本安装不受影响。`sfltool resetbtm` 会重置**所有**后台项，别随便跑。
8. **安装脚本清了标记还不够**：如果 `running.json` 所属目录不是 bundle id 而是可执行名（旧应用目录约定），AppUpdater 调 `prepareForReplacement(appAt:)` 会按候选自动找到；shell 脚本要自己用对 `<subdir>`（与它安装的 app 配置一致）。
9. **`atexit` 与 `applicationWillTerminate` 重复调用**：都删自己的标记，幂等。

---

## 6. 真机验收清单（接入后）

单测覆盖了判定 / 文件 / 登记逻辑（假服务）；以下必须在真实签名 `.app` 上验一次：

1. 首次启动：写 `~/Library/Application Support/<subdir>/watchdog/running.json`；`launchctl print gui/$UID/<label>` 有 job（state = running）；守护进程是同一个二进制、带环境变量。
2. `kill -9 <主进程>`：约 退避档位 + 1~2 秒后出现新主进程（pid 变、带 `--watchdog-relaunch`）；`state.json` `abnormalExits` +1、`relaunchCount` +1；守护进程不重启、不叠加。
3. 崩溃循环：60 秒内第 2 次 `kill -9` → 仍拉起；第 3 次 → `paused = true`，等 10 秒不再拉起。
4. 手动启动（`open <app>`，无 `--watchdog-relaunch`）→ `state.json` 被删（清零）；再 `kill -9` → 又能拉起。
5. 关开关 → 不写标记、不登记（`launchctl list` 无 job）；`kill -9` 等 10 秒无拉起。
6. 正常退出（⌘Q）→ 进程消失后不再出现；`launchctl list` 无 job；`running.json` / `state.json` 删除；登记指纹清掉。
7. 更新替换（AppUpdater 走 `WatchdogMaintenance.prepareForReplacement` 或 `install.sh`）：替换过程中旧守护不拉起旧 app；新版启动后 job 指向新二进制（指纹变了 → 重登记）；再 `kill -9` 新版能拉起。
8. 日志：`log stream --predicate 'subsystem == "<bundle id>" && category == "Watchdog"'` 有启动 / 拉起 / 暂停记录，无秘密。

---

## 7. 测试与自查命令

```sh
cd AppWatchdog
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift package dump-package
grep -rn "TRequest\|TSHOT\|L10n" Sources Scripts Templates   # 应为空（应用特定内容只在文档示例里）
```
