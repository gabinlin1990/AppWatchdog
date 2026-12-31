import Foundation

/// 异常退出判定（纯函数，时钟注入可测）：给定「当前时刻 / 主进程是否在跑 / running 标记 / 状态 / 宽限期起点 / 配置」，
/// 决定下一步动作。
///
/// 判定顺序（与既有实现一致）：
/// 1. 主进程在跑 → `.idle`（宽限期起点清零）。
/// 2. 没有 running 标记 → `.idle`（上次正常退出 / 从未启动 / 标记已被删）——**不拉起**。
/// 3. `state.paused` → `.idle`（等用户手动启动主进程；启动时清状态）。
/// 4. 宽限期未满（首次发现时刻起算 `configuration.relaunchWait(priorAbnormalExits:)`）→ `.wait`。
/// 5. 窗口内异常退出（含这一次）达到 `configuration.maxAbnormalExits` → `.pause`（写 `paused = true`）。
/// 6. 否则 → `.relaunch`（记一次异常退出、`relaunchCount + 1`、删残留标记）。
public enum WatchdogPolicy {
    /// 单个 tick 的判定。`absentSince` 由调用方（守护循环）保存并在下一个 tick 传回；
    /// 主进程在跑 / 没有标记 / 已暂停时返回 `nil`（宽限期重新计时）。
    public static func evaluate(
        now: Double,
        mainRunning: Bool,
        marker: WatchdogRunningMarker?,
        state: WatchdogState,
        absentSince: Double?,
        configuration: WatchdogConfiguration
    ) -> WatchdogEvaluation {
        func idle(_ since: Double? = nil) -> WatchdogEvaluation {
            WatchdogEvaluation(action: .idle, state: state, absentSince: since, removeMarker: false)
        }

        // 主进程在跑：没事。宽限期起点清掉。
        if mainRunning { return idle() }
        // 没有 running 标记 = 上次正常退出（或从未启动）→ 不拉起。
        guard let marker else { return idle() }
        // 已因崩溃循环暂停：什么都不做，等用户手动启动主进程（启动时清零状态）。
        if state.paused { return idle() }

        // 窗口内已有的异常退出次数（决定这次要等的退避档位）。
        let recent = state.abnormalExits.filter { now - $0 <= configuration.crashWindow }

        // 宽限期 / 退避：从第一次发现「主进程不在 + 标记残留」开始算；标记刚写（闪现启动）也至少等满宽限期。
        let since = absentSince ?? max(now, marker.startedAt)
        let requiredWait = configuration.relaunchWait(priorAbnormalExits: recent.count)
        if now - since < requiredWait {
            return WatchdogEvaluation(action: .wait, state: state, absentSince: since, removeMarker: false)
        }

        // 窗口内异常退出次数（包含这一次）。
        let exits = recent + [now]
        var next = state
        let limit = configuration.effectiveMaxAbnormalExits
        if exits.count >= limit {
            next.abnormalExits = Array(exits.suffix(limit))
            next.paused = true
            next.pausedAt = now
            return WatchdogEvaluation(action: .pause, state: next, absentSince: nil, removeMarker: false)
        }
        next.abnormalExits = exits
        next.lastRelaunchAt = now
        next.relaunchCount += 1
        return WatchdogEvaluation(action: .relaunch, state: next, absentSince: nil, removeMarker: true)
    }

    /// 主进程正常退出时：running 标记是不是**另一个**主进程写的（= 更新替换交接中，新版已经在跑）。
    /// 是 → 旧版退出不要注销 LaunchAgent（交给新版接管）；否（标记是自己的 / 已被自己删掉 / 没有标记）→ 照常注销。
    public static func isHandoffToAnotherInstance(ownPid: Int32, marker: WatchdogRunningMarker?) -> Bool {
        guard let marker else { return false }
        return marker.pid != ownPid && marker.pid > 0
    }
}

/// 路径推导（纯函数，可单测）。
public enum WatchdogPaths {
    /// 由可执行文件路径推出所在 .app bundle：`/x/MyApp.app/Contents/MacOS/MyApp` → `/x/MyApp.app`。
    /// 不符合 `<任意>.app/Contents/MacOS/<exe>` 结构（例如裸 SwiftPM 可执行文件）→ `nil`（守护不启用）。
    public static func bundlePath(forExecutablePath executablePath: String) -> String? {
        let url = URL(fileURLWithPath: executablePath)
        let executableDirectory = url.deletingLastPathComponent()          // Contents/MacOS
        let contentsDirectory = executableDirectory.deletingLastPathComponent() // Contents
        let bundle = contentsDirectory.deletingLastPathComponent()         // X.app
        guard executableDirectory.lastPathComponent == "MacOS",
              contentsDirectory.lastPathComponent == "Contents",
              bundle.pathExtension == "app" else { return nil }
        return bundle.path
    }
}
