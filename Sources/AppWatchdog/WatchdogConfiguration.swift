import Foundation

/// 进程守护的全部可注入参数：bundle id、文件 / LaunchAgent 命名、环境变量、偏好键、tick / 宽限 / 退避 / 崩溃窗口。
///
/// 包内**不硬编码**任何应用特定值；宿主用 `WatchdogConfiguration(bundleIdentifier:executableName:...)` 注入。
/// 命名规则（默认值）：
/// - `label` = `<bundleIdentifier>.watchdog`
/// - `plistName` = `<label>.plist`，位于 bundle 内 `Contents/Library/LaunchAgents/<plistName>`
/// - `bundleProgramRelativePath` = `Contents/MacOS/<executableName>`（plist 的 `BundleProgram`）
/// - `agentEnvironmentKey` = bundle id 最后一段大写（非字母数字 → `_`）+ `_WATCHDOG_AGENT`
///   （例：`io.github.example.MyApp` → `MYAPP_WATCHDOG_AGENT`）
/// - `applicationSupportSubdirectory` = `<bundleIdentifier>`（想沿用已有目录名时显式传，例如沿用旧实现的目录）
///
/// 默认偏好键与文件字段名保持与既有实现（`crashWatchdogEnabled` / `crashWatchdog.registeredBundleFingerprint`、
/// `running.json` / `state.json`）一致，宿主切换过来时已有的偏好与登记指纹不失效。
public struct WatchdogConfiguration: Equatable, Sendable {
    // MARK: - 默认值

    public static let defaultWatchdogDirectoryName = "watchdog"
    public static let defaultEnabledDefaultsKey = "crashWatchdogEnabled"
    public static let defaultRegisteredFingerprintDefaultsKey = "crashWatchdog.registeredBundleFingerprint"
    public static let defaultAgentEnvironmentValue = "1"
    public static let defaultRelaunchArgument = "--watchdog-relaunch"
    public static let defaultTickInterval: TimeInterval = 1.0
    /// 崩溃计数窗口（秒）：窗口内异常退出达到 `maxAbnormalExits` 次 → 暂停自动恢复。
    public static let defaultCrashWindow: TimeInterval = 60.0
    /// 崩溃循环上限：窗口内异常退出达到这个次数 → 暂停自动恢复（下次手动启动清零）。
    public static let defaultMaxAbnormalExits = 3
    /// 退避序列（秒）：第 n 次异常退出前的等待时长（最后一档饱和）。全局规范示例：2 / 5 / 10 / 30。
    public static let defaultBackoffSequence: [TimeInterval] = [2, 5, 10, 30]
    /// 首次宽限期（退避序列为空时全程使用这一档）。
    public static let defaultRelaunchGrace: TimeInterval = 2.0
    /// LaunchAgent plist 的 `ThrottleInterval`（守护自身异常退出时 launchd 的重启限速，秒）。
    public static let defaultThrottleInterval = 10
    public static let defaultLogCategory = "Watchdog"
    /// 兜底的守护环境变量名（bundle id 推不出可用名字时用）。
    public static let fallbackAgentEnvironmentKey = "APPWATCHDOG_AGENT"

    // MARK: - 标识 / 命名

    /// 应用 bundle id；同时是 os.Logger 的 subsystem。
    public var bundleIdentifier: String
    /// `~/Library/Application Support/<subdirectory>/<watchdogDirectoryName>/` 的第一段目录名。
    public var applicationSupportSubdirectory: String
    /// 守护数据目录名（`running.json` / `state.json` 所在）。
    public var watchdogDirectoryName: String
    /// LaunchAgent 标签（= bundle 内 plist 文件名去掉 `.plist`）。
    public var label: String
    /// `SMAppService.agent(plistName:)` 与 bundle 内 plist 的文件名。
    public var plistName: String
    /// LaunchAgent plist 在 .app bundle 里的相对路径。
    public var plistRelativePathInBundle: String
    /// .app 里主可执行文件的相对路径（plist 的 `BundleProgram`）。
    public var bundleProgramRelativePath: String
    /// 主可执行文件名（`Contents/MacOS/<executableName>`）。
    public var executableName: String

    // MARK: - 守护入口 / 拉起

    /// LaunchAgent 注入守护（agent）模式的环境变量名。
    public var agentEnvironmentKey: String
    public var agentEnvironmentValue: String
    /// 守护拉起主进程时传的命令行参数（`open -g <app> --args <relaunchArgument>`）。
    public var relaunchArgument: String

    // MARK: - 偏好

    /// 设置开关的 UserDefaults 键（缺键 / 非布尔值 → 默认开）。
    public var enabledDefaultsKey: String
    /// 已登记 LaunchAgent 的指纹键（版本 + 可执行文件大小 + 修改时间）。
    public var registeredFingerprintDefaultsKey: String

    // MARK: - 日志

    public var logCategory: String

    // MARK: - 节奏

    /// 守护循环轮询间隔（秒）。
    public var tickInterval: TimeInterval
    /// 首次宽限期（秒）：发现「主进程不在 + 标记残留」后至少等这么久才拉起。
    public var relaunchGrace: TimeInterval
    /// 退避序列（秒）：第 k 次异常退出**之前**已有 k 次窗口内异常退出时等待 `sequence[min(k, count-1)]`。
    /// 空数组 = 始终用 `relaunchGrace`。
    public var backoffSequence: [TimeInterval]
    /// 崩溃计数窗口（秒）。
    public var crashWindow: TimeInterval
    /// 窗口内异常退出达到这个次数 → 暂停自动恢复。
    public var maxAbnormalExits: Int

    // MARK: - Init

    /// 完整初始化（所有派生字段可省略，传 nil 按默认规则推导）。
    public init(
        bundleIdentifier: String,
        executableName: String,
        applicationSupportSubdirectory: String? = nil,
        label: String? = nil,
        plistName: String? = nil,
        bundleProgramRelativePath: String? = nil,
        agentEnvironmentKey: String? = nil,
        agentEnvironmentValue: String = WatchdogConfiguration.defaultAgentEnvironmentValue,
        relaunchArgument: String = WatchdogConfiguration.defaultRelaunchArgument,
        enabledDefaultsKey: String = WatchdogConfiguration.defaultEnabledDefaultsKey,
        registeredFingerprintDefaultsKey: String = WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey,
        logCategory: String = WatchdogConfiguration.defaultLogCategory,
        watchdogDirectoryName: String = WatchdogConfiguration.defaultWatchdogDirectoryName,
        tickInterval: TimeInterval = WatchdogConfiguration.defaultTickInterval,
        relaunchGrace: TimeInterval = WatchdogConfiguration.defaultRelaunchGrace,
        backoffSequence: [TimeInterval] = WatchdogConfiguration.defaultBackoffSequence,
        crashWindow: TimeInterval = WatchdogConfiguration.defaultCrashWindow,
        maxAbnormalExits: Int = WatchdogConfiguration.defaultMaxAbnormalExits
    ) {
        let resolvedLabel = label ?? Self.defaultLabel(bundleIdentifier: bundleIdentifier)
        let resolvedPlistName = plistName ?? resolvedLabel + ".plist"
        self.bundleIdentifier = bundleIdentifier
        self.executableName = executableName
        self.applicationSupportSubdirectory = applicationSupportSubdirectory ?? bundleIdentifier
        self.watchdogDirectoryName = watchdogDirectoryName
        self.label = resolvedLabel
        self.plistName = resolvedPlistName
        self.plistRelativePathInBundle = "Contents/Library/LaunchAgents/" + resolvedPlistName
        self.bundleProgramRelativePath = bundleProgramRelativePath ?? "Contents/MacOS/" + executableName
        self.agentEnvironmentKey = agentEnvironmentKey ?? Self.defaultAgentEnvironmentKey(bundleIdentifier: bundleIdentifier)
        self.agentEnvironmentValue = agentEnvironmentValue
        self.relaunchArgument = relaunchArgument
        self.enabledDefaultsKey = enabledDefaultsKey
        self.registeredFingerprintDefaultsKey = registeredFingerprintDefaultsKey
        self.logCategory = logCategory
        self.tickInterval = tickInterval
        self.relaunchGrace = relaunchGrace
        self.backoffSequence = backoffSequence
        self.crashWindow = crashWindow
        self.maxAbnormalExits = maxAbnormalExits
    }

    // MARK: - 派生

    /// 默认 LaunchAgent 标签：`<bundleIdentifier>.watchdog`。
    public static func defaultLabel(bundleIdentifier: String) -> String {
        bundleIdentifier + ".watchdog"
    }

    /// 默认守护环境变量名：bundle id 最后一段大写（非字母数字 → `_`）+ `_WATCHDOG_AGENT`。
    public static func defaultAgentEnvironmentKey(bundleIdentifier: String) -> String {
        let last = bundleIdentifier.split(separator: ".").last.map(String.init) ?? bundleIdentifier
        let sanitized = String(last.uppercased().map { character -> Character in
            guard character.isASCII, character.isLetter || character.isNumber else { return "_" }
            return character
        })
        guard !sanitized.isEmpty, sanitized.contains(where: { $0 != "_" }) else {
            return fallbackAgentEnvironmentKey
        }
        return sanitized + "_WATCHDOG_AGENT"
    }

    /// 实际生效的退避序列：`backoffSequence` 为空时退化成 `[relaunchGrace]`（恒定宽限期，兼容旧实现）。
    public var effectiveBackoffSequence: [TimeInterval] {
        backoffSequence.isEmpty ? [max(0, relaunchGrace)] : backoffSequence.map { max(0, $0) }
    }

    /// 第 n 次异常退出（窗口内已有 `priorAbnormalExits` 次）拉起前要等的时长（秒）。
    public func relaunchWait(priorAbnormalExits: Int) -> TimeInterval {
        let sequence = effectiveBackoffSequence
        guard !sequence.isEmpty else { return max(0, relaunchGrace) }
        let index = min(max(priorAbnormalExits, 0), sequence.count - 1)
        return sequence[index]
    }

    /// 崩溃窗口上限（至少 1，避免脏配置把第一次异常退出就当成暂停）。
    public var effectiveMaxAbnormalExits: Int {
        max(1, maxAbnormalExits)
    }
}
