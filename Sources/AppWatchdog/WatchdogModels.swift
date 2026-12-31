import Foundation

/// running 标记文件的内容（`running.json`；主进程启动时写，正常退出时删）。
///
/// 字段名是跨进程 / 跨版本约定（守护读主进程写的文件，install 脚本按 `"pid"` 匹配清理），不要改名。
public struct WatchdogRunningMarker: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var pid: Int32
    /// 主进程启动时刻（unix 秒）。
    public var startedAt: Double
    /// 主进程版本（诊断用，如 `1.2.3 (7)`）。
    public var version: String

    public init(schemaVersion: Int = 1, pid: Int32, startedAt: Double, version: String) {
        self.schemaVersion = schemaVersion
        self.pid = pid
        self.startedAt = startedAt
        self.version = version
    }

    /// 容错解码：缺字段 / 类型不对一律回退默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        pid = (try? container.decodeIfPresent(Int32.self, forKey: .pid)) ?? 0
        startedAt = (try? container.decodeIfPresent(Double.self, forKey: .startedAt)) ?? 0
        version = (try? container.decodeIfPresent(String.self, forKey: .version)) ?? ""
    }
}

/// 守护状态文件（`state.json`；守护写，主进程手动启动 / 关闭守护时清除）。
public struct WatchdogState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    /// 窗口内异常退出的发生时刻（unix 秒；升序）。
    public var abnormalExits: [Double]
    /// 是否已因崩溃循环暂停自动恢复（下次手动启动主进程清零）。
    public var paused: Bool
    public var pausedAt: Double?
    public var lastRelaunchAt: Double?
    /// 累计自动拉起次数（诊断用，不清零）。
    public var relaunchCount: Int

    public init(
        schemaVersion: Int = 1,
        abnormalExits: [Double] = [],
        paused: Bool = false,
        pausedAt: Double? = nil,
        lastRelaunchAt: Double? = nil,
        relaunchCount: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.abnormalExits = abnormalExits
        self.paused = paused
        self.pausedAt = pausedAt
        self.lastRelaunchAt = lastRelaunchAt
        self.relaunchCount = relaunchCount
    }

    /// 容错解码：缺字段 / 类型不对一律回退默认值，未知字段忽略（schemaVersion 未知也不崩）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        abnormalExits = (try? container.decodeIfPresent([Double].self, forKey: .abnormalExits)) ?? []
        paused = (try? container.decodeIfPresent(Bool.self, forKey: .paused)) ?? false
        pausedAt = try? container.decodeIfPresent(Double.self, forKey: .pausedAt)
        lastRelaunchAt = try? container.decodeIfPresent(Double.self, forKey: .lastRelaunchAt)
        relaunchCount = (try? container.decodeIfPresent(Int.self, forKey: .relaunchCount)) ?? 0
    }
}

/// 守护循环每个 tick 的判定结果。
public struct WatchdogEvaluation: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// 主进程在跑 / 没有 running 标记（上次正常退出）/ 已暂停 → 什么都不做。
        case idle
        /// 刚发现主进程不在（或退避还没到期），还在宽限期内观察。
        case wait
        /// 现在拉起主进程（先删 running 标记）。
        case relaunch
        /// 窗口内异常退出达到上限 → 写 `paused = true` 并暂停自动恢复。
        case pause
    }

    public var action: Action
    /// 更新后的状态（`action == .idle/.wait` 时等于输入状态）。
    public var state: WatchdogState
    /// 守护应把「发现主进程不在」的起始时刻记在内存里，下一个 tick 原样传回。
    public var absentSince: Double?
    /// 拉起前是否要删掉残留的 running 标记。
    public var removeMarker: Bool

    public init(action: Action, state: WatchdogState, absentSince: Double?, removeMarker: Bool) {
        self.action = action
        self.state = state
        self.absentSince = absentSince
        self.removeMarker = removeMarker
    }
}

/// 守护拉起主进程的请求（`/usr/bin/open -g <bundle> --args <relaunchArgument>`，`Process` 直接传数组、不拼 shell）。
public struct WatchdogRelaunchRequest: Equatable, Sendable {
    /// 拉起用的系统工具（走 LaunchServices 冷启动，不抢焦点）。
    public var launchToolPath: String
    public var arguments: [String]
    /// 拉起进程的环境变量：**已经去掉**守护自己的入口变量（否则新主进程会继承它又进守护模式）。
    public var environment: [String: String]

    public static let defaultLaunchToolPath = "/usr/bin/open"

    public init(
        bundlePath: String,
        relaunchArgument: String,
        environment: [String: String],
        agentEnvironmentKey: String,
        launchToolPath: String = WatchdogRelaunchRequest.defaultLaunchToolPath
    ) {
        self.launchToolPath = launchToolPath
        self.arguments = ["-g", bundlePath, "--args", relaunchArgument]
        self.environment = environment.filter { $0.key != agentEnvironmentKey }
    }

    /// 真正执行拉起（默认 hooks 用）。`open` 退出码非 0 → false。
    public static func run(_ request: WatchdogRelaunchRequest) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: request.launchToolPath)
        process.arguments = request.arguments
        process.environment = request.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
