import XCTest
@testable import AppWatchdog

/// 配置派生 / 默认目录 / 路径推导 / 异常退出判定（宽限期、退避、崩溃窗口、暂停、更新交接）。
/// 纯函数，不碰进程表、文件系统（除默认目录推导）。
final class WatchdogPolicyTests: WatchdogTestCase {
    // MARK: - 配置派生

    func testConfigurationDefaultsDeriveLabelPlistProgramAndEnvironmentKey() {
        let configuration = WatchdogConfiguration(
            bundleIdentifier: "io.github.example.MyApp",
            executableName: "MyApp"
        )
        XCTAssertEqual(configuration.label, "io.github.example.MyApp.watchdog")
        XCTAssertEqual(configuration.plistName, "io.github.example.MyApp.watchdog.plist")
        XCTAssertEqual(
            configuration.plistRelativePathInBundle,
            "Contents/Library/LaunchAgents/io.github.example.MyApp.watchdog.plist"
        )
        XCTAssertEqual(configuration.bundleProgramRelativePath, "Contents/MacOS/MyApp")
        XCTAssertEqual(configuration.agentEnvironmentKey, "MYAPP_WATCHDOG_AGENT")
        XCTAssertEqual(configuration.agentEnvironmentValue, "1")
        XCTAssertEqual(configuration.relaunchArgument, "--watchdog-relaunch")
        XCTAssertEqual(configuration.enabledDefaultsKey, "crashWatchdogEnabled")
        XCTAssertEqual(configuration.registeredFingerprintDefaultsKey, "crashWatchdog.registeredBundleFingerprint")
        XCTAssertEqual(configuration.applicationSupportSubdirectory, "io.github.example.MyApp")
        XCTAssertEqual(configuration.watchdogDirectoryName, "watchdog")
        XCTAssertEqual(configuration.logCategory, "Watchdog")
        // 节奏默认值 = 全局规范：退避 2/5/10/30 秒、3 次 / 60 秒上限、1 秒一跳。
        XCTAssertEqual(configuration.tickInterval, 1.0)
        XCTAssertEqual(configuration.relaunchGrace, 2.0)
        XCTAssertEqual(configuration.backoffSequence, [2, 5, 10, 30])
        XCTAssertEqual(configuration.crashWindow, 60.0)
        XCTAssertEqual(configuration.maxAbnormalExits, 3)
    }

    func testConfigurationOverridesKeepExistingConventions() {
        // 宿主沿用既有实现的命名与节奏（目录名、环境变量键、恒定 3 秒宽限期）。
        let configuration = WatchdogConfiguration(
            bundleIdentifier: "io.github.example.Tools",
            executableName: "Tools",
            applicationSupportSubdirectory: "Tools",
            agentEnvironmentKey: "TOOLS_WATCHDOG_AGENT",
            relaunchGrace: 3.0,
            backoffSequence: []
        )
        XCTAssertEqual(configuration.label, "io.github.example.Tools.watchdog")
        XCTAssertEqual(configuration.plistName, "io.github.example.Tools.watchdog.plist")
        XCTAssertEqual(configuration.bundleProgramRelativePath, "Contents/MacOS/Tools")
        XCTAssertEqual(configuration.agentEnvironmentKey, "TOOLS_WATCHDOG_AGENT")
        XCTAssertEqual(configuration.applicationSupportSubdirectory, "Tools")
        // backoffSequence 为空 → 退化成恒定宽限期（旧语义）。
        XCTAssertEqual(configuration.effectiveBackoffSequence, [3.0])
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 0), 3.0)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 2), 3.0)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 99), 3.0)
        // 显式 label / plistName 会连带 plist 路径。
        let customized = WatchdogConfiguration(
            bundleIdentifier: "io.github.example.Tools",
            executableName: "Tools",
            label: "com.example.custom-watchdog",
            plistName: "com.example.custom.plist"
        )
        XCTAssertEqual(customized.plistRelativePathInBundle, "Contents/Library/LaunchAgents/com.example.custom.plist")
    }

    func testDefaultAgentEnvironmentKeyDerivation() {
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: "io.github.example.MyApp"), "MYAPP_WATCHDOG_AGENT")
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: "com.example.my-app"), "MY_APP_WATCHDOG_AGENT")
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: "com.example.123app"), "123APP_WATCHDOG_AGENT")
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: "solo"), "SOLO_WATCHDOG_AGENT")
        // 推不出可用名字（全是标点 / 空）→ 兜底名。
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: "com.example.___"), "APPWATCHDOG_AGENT")
    }

    func testBackoffSequenceIndexingSaturatesAtLastElement() {
        let configuration = makeConfiguration(relaunchGrace: 2.0, backoffSequence: [2, 5, 10, 30])
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 0), 2)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 1), 5)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 2), 10)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 3), 30)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: 99), 30)
        XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: -3), 2)
        // 负数 / 上限 <= 0 的脏配置被收敛。
        let dirty = makeConfiguration(backoffSequence: [-1, -2], maxAbnormalExits: 0)
        XCTAssertEqual(dirty.effectiveMaxAbnormalExits, 1)
        XCTAssertEqual(dirty.relaunchWait(priorAbnormalExits: 0), 0)
    }

    func testDefaultDirectoryLayoutFollowsConfiguration() {
        let support = makeDirectory().appendingPathComponent("Application Support", isDirectory: true)
        let configuration = makeConfiguration(applicationSupportSubdirectory: "MyApp")
        XCTAssertEqual(
            WatchdogStore.defaultDirectory(configuration: configuration, applicationSupportDirectory: support).path,
            support.appendingPathComponent("MyApp/watchdog").path
        )
        let custom = makeConfiguration(applicationSupportSubdirectory: "Other", watchdogDirectoryName: "guard")
        XCTAssertEqual(
            WatchdogStore.defaultDirectory(configuration: custom, applicationSupportDirectory: support).path,
            support.appendingPathComponent("Other/guard").path
        )
    }

    func testBundlePathDerivationFromExecutablePath() {
        XCTAssertEqual(
            WatchdogPaths.bundlePath(forExecutablePath: "/Applications/MyApp.app/Contents/MacOS/MyApp"),
            "/Applications/MyApp.app"
        )
        XCTAssertEqual(
            WatchdogPaths.bundlePath(forExecutablePath: "/Users/me/Projects/MyApp/build/MyApp.app/Contents/MacOS/MyApp"),
            "/Users/me/Projects/MyApp/build/MyApp.app"
        )
        // 裸 SwiftPM 可执行文件（非 .app 结构）/ 其它结构 → nil（守护不启用）
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/Users/me/Projects/MyApp/.build/debug/MyApp"))
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/Applications/Foo.app/Contents/Resources/tool"))
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/tmp/X.framework/Contents/MacOS/MyApp"))
    }

    // MARK: - 占位 / 正常退出不恢复

    func testIdleWhenMainProcessRunning() {
        let configuration = makeConfiguration()
        let state = WatchdogState(abnormalExits: [100])
        let evaluation = WatchdogPolicy.evaluate(
            now: 200, mainRunning: true, marker: marker(), state: state, absentSince: 150, configuration: configuration
        )
        XCTAssertEqual(evaluation.action, .idle)
        XCTAssertNil(evaluation.absentSince, "主进程在跑 → 宽限期起点清零")
        XCTAssertEqual(evaluation.state, state)
        XCTAssertFalse(evaluation.removeMarker)
    }

    func testIdleWhenNoMarkerIsCleanExit() {
        // 正常退出（⌘Q / 更新替换删标记）→ 没有 running 标记 → 不拉起。
        let evaluation = WatchdogPolicy.evaluate(
            now: 500, mainRunning: false, marker: nil, state: WatchdogState(), absentSince: nil, configuration: makeConfiguration()
        )
        XCTAssertEqual(evaluation.action, .idle)
        XCTAssertNil(evaluation.absentSince)
        XCTAssertFalse(evaluation.removeMarker)
        XCTAssertEqual(evaluation.state, WatchdogState())
    }

    // MARK: - 宽限期与拉起

    func testGracePeriodThenRelaunch() {
        let configuration = makeConfiguration(relaunchGrace: 3.0, backoffSequence: [])
        let crashed = marker(pid: 777, startedAt: 1_000)
        // 第一跳发现「主进程不在 + 标记残留」→ 只记宽限期起点。
        let first = WatchdogPolicy.evaluate(
            now: 2_000, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: nil, configuration: configuration
        )
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(first.absentSince, 2_000)
        XCTAssertFalse(first.removeMarker)

        // 宽限期内继续等。
        let during = WatchdogPolicy.evaluate(
            now: 2_000 + configuration.relaunchGrace - 0.1,
            mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000, configuration: configuration
        )
        XCTAssertEqual(during.action, .wait)
        XCTAssertEqual(during.absentSince, 2_000, "宽限期起点不变")

        // 宽限期满 → 拉起主进程，删残留标记，记一次异常退出。
        let relaunch = WatchdogPolicy.evaluate(
            now: 2_000 + configuration.relaunchGrace,
            mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000, configuration: configuration
        )
        XCTAssertEqual(relaunch.action, .relaunch)
        XCTAssertTrue(relaunch.removeMarker)
        XCTAssertNil(relaunch.absentSince, "拉起后宽限期重新计时")
        XCTAssertEqual(relaunch.state.abnormalExits, [2_000 + configuration.relaunchGrace])
        XCTAssertEqual(relaunch.state.relaunchCount, 1)
        XCTAssertEqual(relaunch.state.lastRelaunchAt, 2_000 + configuration.relaunchGrace)
        XCTAssertFalse(relaunch.state.paused)
    }

    func testFreshMarkerStillWaitsFullGracePeriod() {
        // 标记刚写（主进程闪现启动 / 刚一起步就崩）→ 从发现的时刻起算满宽限期才拉起。
        let configuration = makeConfiguration(relaunchGrace: 3.0, backoffSequence: [])
        let flash = marker(pid: 778, startedAt: 5_000)
        let first = WatchdogPolicy.evaluate(
            now: 5_000.5, mainRunning: false, marker: flash, state: WatchdogState(), absentSince: nil, configuration: configuration
        )
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(first.absentSince, 5_000.5)

        let early = WatchdogPolicy.evaluate(
            now: 5_000.5 + 2.99, mainRunning: false, marker: flash, state: WatchdogState(), absentSince: 5_000.5, configuration: configuration
        )
        XCTAssertEqual(early.action, .wait)

        let due = WatchdogPolicy.evaluate(
            now: 5_000.5 + 3.0, mainRunning: false, marker: flash, state: WatchdogState(), absentSince: 5_000.5, configuration: configuration
        )
        XCTAssertEqual(due.action, .relaunch)
    }

    // MARK: - 退避序列（2 / 5 / 10 / 30）

    func testEscalatingBackoffDelaysEachRelaunch() {
        let configuration = makeConfiguration(relaunchGrace: 2.0, backoffSequence: [2, 5, 10, 30], maxAbnormalExits: 10)
        let crashed = marker(pid: 800, startedAt: 1_000)

        // 第 1 次异常退出前：等 2 秒（退避第 1 档）。
        let first = WatchdogPolicy.evaluate(
            now: 1_000, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: nil, configuration: configuration
        )
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(first.absentSince, 1_000)
        let firstEarly = WatchdogPolicy.evaluate(
            now: 1_001.9, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 1_000, configuration: configuration
        )
        XCTAssertEqual(firstEarly.action, .wait, "第 1 档是 2 秒")
        let firstDue = WatchdogPolicy.evaluate(
            now: 1_002, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 1_000, configuration: configuration
        )
        XCTAssertEqual(firstDue.action, .relaunch)
        XCTAssertEqual(firstDue.state.abnormalExits, [1_002])

        // 第 2 次异常退出前：窗口内已有 1 次 → 等 5 秒（退避第 2 档）。
        let secondState = firstDue.state
        let secondStart: Double = 1_010
        let second = WatchdogPolicy.evaluate(
            now: secondStart, mainRunning: false, marker: crashed, state: secondState, absentSince: nil, configuration: configuration
        )
        XCTAssertEqual(second.action, .wait)
        let secondEarly = WatchdogPolicy.evaluate(
            now: secondStart + 4.9, mainRunning: false, marker: crashed, state: secondState, absentSince: secondStart, configuration: configuration
        )
        XCTAssertEqual(secondEarly.action, .wait, "第 2 档是 5 秒")
        let secondDue = WatchdogPolicy.evaluate(
            now: secondStart + 5.0, mainRunning: false, marker: crashed, state: secondState, absentSince: secondStart, configuration: configuration
        )
        XCTAssertEqual(secondDue.action, .relaunch)
        XCTAssertEqual(secondDue.state.relaunchCount, 2)

        // 第 3 次异常退出前：窗口内已有 2 次 → 等 10 秒。
        let thirdStart: Double = 1_030
        let thirdEarly = WatchdogPolicy.evaluate(
            now: thirdStart + 9.5, mainRunning: false, marker: crashed, state: secondDue.state, absentSince: thirdStart, configuration: configuration
        )
        XCTAssertEqual(thirdEarly.action, .wait, "第 3 档是 10 秒")
        let thirdDue = WatchdogPolicy.evaluate(
            now: thirdStart + 10.0, mainRunning: false, marker: crashed, state: secondDue.state, absentSince: thirdStart, configuration: configuration
        )
        XCTAssertEqual(thirdDue.action, .relaunch)
        XCTAssertEqual(thirdDue.state.relaunchCount, 3)
    }

    func testBackoffSaturatesOnLastStepAfterWindowSlides() {
        // 窗口滑出后计数从 0 重新开始 → 退避也回到第 1 档。
        let configuration = makeConfiguration(relaunchGrace: 2.0, backoffSequence: [2, 5, 10, 30], maxAbnormalExits: 10)
        let crashed = marker(pid: 801, startedAt: 1_000)
        let state = WatchdogState(abnormalExits: [10, 20], relaunchCount: 2)
        // now = 10 + 60 + 30 = 100：两次旧记录都在窗口外 → 退避回到第 1 档（2 秒）。
        let stillWaiting = WatchdogPolicy.evaluate(
            now: 100, mainRunning: false, marker: crashed, state: state, absentSince: 100, configuration: configuration
        )
        XCTAssertEqual(stillWaiting.action, .wait, "窗口外旧记录不算当前退避档位 → 只需等第 1 档 2 秒")
        let evaluation = WatchdogPolicy.evaluate(
            now: 100, mainRunning: false, marker: crashed, state: state, absentSince: 98, configuration: configuration
        )
        XCTAssertEqual(evaluation.action, .relaunch, "窗口外旧记录不算当前退避档位")
        XCTAssertEqual(evaluation.state.abnormalExits, [100])
    }

    // MARK: - 崩溃循环上限

    func testThirdAbnormalExitWithinWindowPausesAutoRecovery() {
        let configuration = makeConfiguration()
        let crashed = marker(pid: 900, startedAt: 1_000)
        // 第 1 次异常退出 → 拉起
        let first = WatchdogPolicy.evaluate(now: 2_003, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000, configuration: configuration)
        XCTAssertEqual(first.action, .relaunch)
        XCTAssertEqual(first.state.abnormalExits.count, 1)

        // 第 2 次（60 秒窗口内）→ 拉起
        let second = WatchdogPolicy.evaluate(now: 2_010.003, mainRunning: false, marker: crashed, state: first.state, absentSince: 2_007.003, configuration: configuration)
        XCTAssertEqual(second.action, .relaunch)
        XCTAssertEqual(second.state.abnormalExits, [2_003, 2_010.003])
        XCTAssertEqual(second.state.relaunchCount, 2)

        // 第 3 次（窗口内，达到上限 3）→ 暂停，不再拉起
        let third = WatchdogPolicy.evaluate(now: 2_020.003, mainRunning: false, marker: crashed, state: second.state, absentSince: 2_017.003, configuration: configuration)
        XCTAssertEqual(third.action, .pause)
        XCTAssertTrue(third.state.paused)
        XCTAssertEqual(third.state.pausedAt, 2_020.003)
        XCTAssertEqual(third.state.abnormalExits.count, 3)
        XCTAssertEqual(third.state.relaunchCount, 2, "暂停的那次不算拉起")
        XCTAssertFalse(third.removeMarker)
    }

    func testPausedStaysIdleUntilManualLaunchClearsState() {
        let configuration = makeConfiguration()
        let paused = WatchdogState(abnormalExits: [2_003, 10_003, 20_003], paused: true, pausedAt: 20_003, relaunchCount: 2)
        let crashed = marker(pid: 900, startedAt: 1_000)
        // 已暂停：不管过多久、宽限期是否满足，都不再拉起。
        let later = WatchdogPolicy.evaluate(now: 999_999, mainRunning: false, marker: crashed, state: paused, absentSince: nil, configuration: configuration)
        XCTAssertEqual(later.action, .idle)
        XCTAssertEqual(later.state, paused)
        XCTAssertFalse(later.removeMarker)
        // 「手动启动清零」= 主进程把状态文件清掉（WatchdogState()），下一次异常退出重新从 1 计数。
        let afterManual = WatchdogPolicy.evaluate(now: 1_000_003, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 1_000_000, configuration: configuration)
        XCTAssertEqual(afterManual.action, .relaunch)
        XCTAssertEqual(afterManual.state.abnormalExits, [1_000_003])
    }

    func testExitsOutsideWindowArePrunedSoLongRunningAppCanRecoverAgain() {
        // 两次异常退出后稳定运行超过 60 秒 → 窗口滑出，下一次异常退出只算第 1 次（仍会拉起）。
        let configuration = makeConfiguration()
        let state = WatchdogState(abnormalExits: [0, 10], relaunchCount: 2)
        let crashed = marker(pid: 901, startedAt: 500)
        let evaluation = WatchdogPolicy.evaluate(
            now: 10 + configuration.crashWindow + 5,   // 距上次异常退出 > 60s
            mainRunning: false, marker: crashed, state: state, absentSince: 10 + configuration.crashWindow + 2, configuration: configuration
        )
        XCTAssertEqual(evaluation.action, .relaunch)
        XCTAssertEqual(evaluation.state.abnormalExits.count, 1)
        XCTAssertEqual(evaluation.state.abnormalExits.last, 10 + configuration.crashWindow + 5)
        XCTAssertEqual(evaluation.state.relaunchCount, 3)
        XCTAssertFalse(evaluation.state.paused)
    }

    func testBoundaryOfCrashWindowIsInclusive() {
        // 恰好等于窗口边界（now - t == crashWindow）仍算窗口内：10 + 20 这两次 + 这一次 = 3 次 → 暂停。
        let configuration = makeConfiguration()
        let state = WatchdogState(abnormalExits: [10, 20])
        let crashed = marker(pid: 902, startedAt: 1)
        let evaluation = WatchdogPolicy.evaluate(
            now: 70,   // 70 - 10 = 60 = window → 10 仍在窗口内；70 - 20 = 50 也在
            mainRunning: false, marker: crashed, state: state, absentSince: 67, configuration: configuration
        )
        XCTAssertEqual(evaluation.action, .pause)
    }

    func testCustomMaxAbnormalExitsAndWindowHonorConfiguration() {
        // 5 次 / 30 秒窗口：前 4 次拉起，第 5 次暂停。
        let configuration = makeConfiguration(crashWindow: 30, maxAbnormalExits: 5)
        let crashed = marker(pid: 903, startedAt: 1)
        var state = WatchdogState()
        for index in 0..<4 {
            let now = Double(index * 2) + 1   // 1, 3, 5, 7 —— 相邻间隔 2 秒，全在 30 秒窗口内
            let evaluation = WatchdogPolicy.evaluate(now: now, mainRunning: false, marker: crashed, state: state, absentSince: now - 3, configuration: configuration)
            XCTAssertEqual(evaluation.action, .relaunch, "第 \(index + 1) 次应拉起")
            state = evaluation.state
        }
        XCTAssertEqual(state.relaunchCount, 4)
        let fifth = WatchdogPolicy.evaluate(now: 9, mainRunning: false, marker: crashed, state: state, absentSince: 6, configuration: configuration)
        XCTAssertEqual(fifth.action, .pause)
        XCTAssertTrue(fifth.state.paused)
        XCTAssertEqual(fifth.state.abnormalExits.count, 5)

        // 20 秒后（窗口外）旧记录滑出 → 可以继续恢复。
        let later = WatchdogPolicy.evaluate(now: 40, mainRunning: false, marker: crashed, state: WatchdogState(abnormalExits: [20], paused: false), absentSince: 37, configuration: configuration)
        XCTAssertEqual(later.action, .relaunch)
    }

    // MARK: - 更新交接

    func testHandoffDetectionUsesMarkerPidOfAnotherInstance() {
        // 更新交接：新版主进程把自己的 pid 写进标记 → 旧版退出判为交接（不注销 LaunchAgent）。
        let newer = WatchdogRunningMarker(pid: 222, startedAt: 10, version: "0.2.0 (2)")
        XCTAssertTrue(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: newer))
        // 正常退出：标记是自己的（或已被自己删掉 / 没有标记）→ 不算交接 → 注销 agent。
        let own = WatchdogRunningMarker(pid: 111, startedAt: 10, version: "0.1.0 (1)")
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: own))
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: nil))
        // pid 非法的标记不算交接。
        let invalid = WatchdogRunningMarker(pid: 0, startedAt: 10, version: "0.2.0 (2)")
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: invalid))
    }
}
