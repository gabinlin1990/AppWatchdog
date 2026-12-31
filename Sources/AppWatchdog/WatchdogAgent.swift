import Foundation
import os

/// 守护循环的可注入钩子（探测 / 拉起 / 睡 / 时钟 / 环境 / 日志）。默认实现走真实系统调用。
public struct WatchdogLoopHooks {
    public var probe: WatchdogProcessProbing
    /// 真正执行拉起（默认 `WatchdogRelaunchRequest.run`）。
    public var relaunch: (WatchdogRelaunchRequest) -> Bool
    /// 每跳之后的睡眠（默认 `usleep`）。
    public var sleep: (TimeInterval) -> Void
    public var now: () -> Double
    /// 拉起时传给 `open` 的基础环境（默认 `ProcessInfo.processInfo.environment`；循环会去掉守护入口变量）。
    public var environment: () -> [String: String]
    public var log: (String) -> Void

    public init(
        probe: WatchdogProcessProbing = .live,
        relaunch: @escaping (WatchdogRelaunchRequest) -> Bool = WatchdogRelaunchRequest.run,
        sleep: @escaping (TimeInterval) -> Void = { seconds in
            let micros = UInt32(max(0, min(seconds, 3600)) * 1_000_000)
            usleep(micros)
        },
        now: @escaping () -> Double = { Date().timeIntervalSince1970 },
        environment: @escaping () -> [String: String] = { ProcessInfo.processInfo.environment },
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.probe = probe
        self.relaunch = relaunch
        self.sleep = sleep
        self.now = now
        self.environment = environment
        self.log = log
    }

    /// 生产环境：日志走统一日志（subsystem = bundleIdentifier，category = configuration.logCategory）。
    public static func live(configuration: WatchdogConfiguration) -> WatchdogLoopHooks {
        let logger = Logger(subsystem: configuration.bundleIdentifier, category: configuration.logCategory)
        return WatchdogLoopHooks(
            log: { message in logger.notice("\(message, privacy: .public)") }
        )
    }
}

/// 守护（agent）入口辅助：判断是否以守护模式运行，以及直接跑守护循环。
///
/// 用法（宿主主入口最前面，早于 CLI / 自检 / 任何界面初始化）：
/// ```swift
/// if WatchdogAgent.shouldRun(configuration: configuration) {
///     WatchdogAgent(configuration: configuration).runAndExit()
/// }
/// ```
/// 守护由 launchd（`SMAppService.agent`）拉起同一个二进制 + 环境变量进入；不建 NSApplication、不加载界面。
public struct WatchdogAgent {
    public let configuration: WatchdogConfiguration
    public let directory: URL

    public init(configuration: WatchdogConfiguration, directory: URL? = nil) {
        self.configuration = configuration
        self.directory = directory ?? WatchdogStore.defaultDirectory(configuration: configuration)
    }

    /// 环境变量命中守护入口值 **且** 命令行不带 `relaunchArgument` 时为真。
    ///
    /// 防御：守护用 `open -g <app> --args <relaunchArgument>` 拉起主进程时已经会从子进程环境里去掉
    /// 守护入口变量（见 `WatchdogLoop.relaunchRequest`），但万一被别的方式带进来，
    /// 带 `--watchdog-relaunch` 参数的进程一定是主进程（不能在守护循环里跑主进程）。
    public static func shouldRun(
        configuration: WatchdogConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        guard environment[configuration.agentEnvironmentKey] == configuration.agentEnvironmentValue else {
            return false
        }
        return !arguments.contains(configuration.relaunchArgument)
    }

    public func shouldRun(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        Self.shouldRun(configuration: configuration, environment: environment, arguments: arguments)
    }

    /// 跑守护循环（永不返回；进程被 launchd / `SMAppService.unregister` / `launchctl bootout` 结束时由系统杀掉）。
    public func runAndExit() -> Never {
        WatchdogLoop(configuration: configuration, directory: directory).runForever()
    }

    /// 构造守护循环（测试 / 自定义 hooks 用）。
    public func makeLoop(ownPid: Int32 = getpid(), hooks: WatchdogLoopHooks? = nil) -> WatchdogLoop {
        WatchdogLoop(configuration: configuration, directory: directory, ownPid: ownPid, hooks: hooks)
    }
}

/// 守护主循环（默认 1 秒一跳）。不依赖 AppKit / SwiftUI，只用 Foundation + libproc。
///
/// 每个 tick：读磁盘上的 `state.json` / `running.json` → 探测主进程是否在跑 → `WatchdogPolicy.evaluate` 判定 →
/// 需要时写状态 / 删标记 / 用 `open -g` 拉起主进程。
/// 状态文件**每跳都从磁盘重读**：主进程手动启动时会把 `state.json` 删掉（清零暂停 / 崩溃计数），
/// 守护不能靠内存里的旧 `paused = true` 一直不拉起。
public final class WatchdogLoop {
    public let configuration: WatchdogConfiguration
    public let directory: URL
    private let ownPid: Int32
    /// 主进程可执行文件路径 = 本进程（同一二进制）自己的可执行路径。
    private let mainExecutablePath: String
    /// 主进程 .app bundle 路径（`open -g` 拉起用）；裸可执行文件（非 .app）时为 nil → 不拉起。
    private let bundlePath: String?
    private let hooks: WatchdogLoopHooks

    public init(
        configuration: WatchdogConfiguration,
        directory: URL? = nil,
        ownPid: Int32 = getpid(),
        hooks: WatchdogLoopHooks? = nil
    ) {
        let resolvedHooks = hooks ?? .live(configuration: configuration)
        self.configuration = configuration
        self.directory = directory ?? WatchdogStore.defaultDirectory(configuration: configuration)
        self.ownPid = ownPid
        self.hooks = resolvedHooks
        let selfPath = resolvedHooks.probe.executablePath(ownPid) ?? ""
        self.mainExecutablePath = selfPath
        self.bundlePath = WatchdogPaths.bundlePath(forExecutablePath: selfPath)
    }

    /// 守护循环主体。`while true` 里每跳：判定 → 更新状态 → 必要时拉起 → 睡到下一跳。
    public func runForever() -> Never {
        var absentSince: Double?
        hooks.log("watchdog agent 启动 pid=\(ownPid) main=\(mainExecutablePath) bundle=\(bundlePath ?? "nil")")
        while true {
            tick(absentSince: &absentSince)
            hooks.sleep(configuration.tickInterval)
        }
    }

    /// 单个 tick（抽出来便于对照单测 / 调试）。`now` 传 nil 用注入的时钟。
    @discardableResult
    public func tick(now: Double? = nil, absentSince: inout Double?) -> WatchdogEvaluation {
        let timestamp = now ?? hooks.now()
        let state = WatchdogStore.readState(in: directory)
        let marker = WatchdogStore.readMarker(in: directory)
        let mainRunning = hooks.probe.isRunning(mainExecutablePath, ownPid, marker?.pid)
        let evaluation = WatchdogPolicy.evaluate(
            now: timestamp,
            mainRunning: mainRunning,
            marker: marker,
            state: state,
            absentSince: absentSince,
            configuration: configuration
        )
        absentSince = evaluation.absentSince
        if evaluation.state != state {
            do {
                try WatchdogStore.writeState(evaluation.state, in: directory)
            } catch {
                hooks.log("watchdog 写状态文件失败：\(error.localizedDescription)")
            }
        }
        switch evaluation.action {
        case .idle, .wait:
            break
        case .pause:
            hooks.log("watchdog: \(Int(configuration.crashWindow)) 秒内异常退出 \(evaluation.state.abnormalExits.count) 次，暂停自动恢复（下次手动启动清零）")
        case .relaunch:
            if evaluation.removeMarker { WatchdogStore.removeMarker(in: directory) }
            let relaunched: Bool
            if let bundlePath {
                relaunched = hooks.relaunch(relaunchRequest(bundlePath: bundlePath))
            } else {
                hooks.log("watchdog: 非 .app 包（\(mainExecutablePath)），不拉起")
                relaunched = false
            }
            if relaunched {
                hooks.log("watchdog: 主进程异常退出（pid \(marker?.pid ?? 0)），已重新拉起（最近窗口内第 \(evaluation.state.abnormalExits.count) 次）")
            } else {
                // 拉起命令失败：把刚才的标记写回去，下一轮（宽限期后）重试（计入异常退出次数，达到上限同样会暂停）。
                restoreMarker(marker)
                hooks.log("watchdog: 重新拉起主进程失败，稍后重试")
            }
        }
        return evaluation
    }

    /// 构造拉起请求（`/usr/bin/open -g <bundle> --args <relaunchArgument>`，环境里去掉守护入口变量）。
    /// `open` 会把调用方环境传给被拉起的 app：必须去掉守护自己的环境变量，
    /// 否则新主进程会继承它又进守护模式（不建窗口、不写标记）。
    public func relaunchRequest(bundlePath: String) -> WatchdogRelaunchRequest {
        WatchdogRelaunchRequest(
            bundlePath: bundlePath,
            relaunchArgument: configuration.relaunchArgument,
            environment: hooks.environment(),
            agentEnvironmentKey: configuration.agentEnvironmentKey
        )
    }

    private func restoreMarker(_ marker: WatchdogRunningMarker?) {
        guard let marker else { return }
        _ = try? WatchdogStore.writeMarker(
            pid: marker.pid,
            startedAt: marker.startedAt,
            version: marker.version,
            in: directory
        )
    }
}
