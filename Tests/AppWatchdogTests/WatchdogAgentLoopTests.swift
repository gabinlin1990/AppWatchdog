import XCTest
@testable import AppWatchdog

/// 守护入口判定（shouldRun）、守护循环 tick（等待 / 拉起 / 拉起失败回写 / 暂停 / 读磁盘状态）、
/// 拉起请求（参数 + 去掉守护环境变量）、进程探测。
final class WatchdogAgentLoopTests: WatchdogTestCase {
    final class LoopRecorder {
        var relaunchRequests: [WatchdogRelaunchRequest] = []
        var relaunchResult = true
        var logs: [String] = []
        var mainRunning = false
        var isRunningCalls: [(path: String, excluded: Int32, hint: Int32?)] = []
    }

    private let bundlePath = "/Applications/MyApp.app"
    private let appExecutablePath = "/Applications/MyApp.app/Contents/MacOS/MyApp"

    private func makeLoop(
        configuration: WatchdogConfiguration? = nil,
        directory: URL,
        ownPid: Int32 = 999,
        executablePath: String? = nil,
        environment: [String: String] = ["MYAPP_WATCHDOG_AGENT": "1", "HOME": "/Users/tester", "PATH": "/usr/bin"],
        recorder: LoopRecorder
    ) -> WatchdogLoop {
        let configuration = configuration ?? makeConfiguration()
        let resolvedExecutablePath = executablePath ?? appExecutablePath
        let probe = WatchdogProcessProbing(
            executablePath: { pid in pid == ownPid ? resolvedExecutablePath : nil },
            isRunning: { path, excluded, hint in
                recorder.isRunningCalls.append((path, excluded, hint))
                return recorder.mainRunning
            },
            isAlive: { _ in false }
        )
        let hooks = WatchdogLoopHooks(
            probe: probe,
            relaunch: { request in
                recorder.relaunchRequests.append(request)
                return recorder.relaunchResult
            },
            sleep: { _ in },
            now: { 0 },
            environment: { environment },
            log: { message in recorder.logs.append(message) }
        )
        return WatchdogLoop(configuration: configuration, directory: directory, ownPid: ownPid, hooks: hooks)
    }

    // MARK: - 守护入口判定

    func testAgentShouldRunOnlyWithEnvironmentFlag() {
        let configuration = makeConfiguration()
        XCTAssertTrue(WatchdogAgent.shouldRun(configuration: configuration, environment: ["MYAPP_WATCHDOG_AGENT": "1"], arguments: ["MyApp"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(configuration: configuration, environment: [:], arguments: ["MyApp"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(configuration: configuration, environment: ["MYAPP_WATCHDOG_AGENT": "0"], arguments: ["MyApp"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(configuration: configuration, environment: ["MYAPP_WATCHDOG_AGENT": "true"], arguments: ["MyApp"]))
        // 守护拉起的主进程即使继承了环境变量也不能再进守护模式（否则不建窗口、不写标记）。
        XCTAssertFalse(WatchdogAgent.shouldRun(
            configuration: configuration,
            environment: ["MYAPP_WATCHDOG_AGENT": "1"],
            arguments: ["MyApp", WatchdogConfiguration.defaultRelaunchArgument]
        ))
        // 实例方法等价。
        let agent = WatchdogAgent(configuration: configuration, directory: makeDirectory())
        XCTAssertTrue(agent.shouldRun(environment: ["MYAPP_WATCHDOG_AGENT": "1"], arguments: ["MyApp"]))
        XCTAssertFalse(agent.shouldRun(environment: ["MYAPP_WATCHDOG_AGENT": "1"], arguments: ["MyApp", "--watchdog-relaunch"]))
    }

    func testAgentShouldRunHonorsCustomKeyValueAndRelaunchArgument() {
        let configuration = makeConfiguration(
            agentEnvironmentKey: "TOOLS_WATCHDOG_AGENT",
            agentEnvironmentValue: "agent",
            relaunchArgument: "--respawn"
        )
        XCTAssertTrue(WatchdogAgent.shouldRun(configuration: configuration, environment: ["TOOLS_WATCHDOG_AGENT": "agent"], arguments: ["Tools"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(configuration: configuration, environment: ["MYAPP_WATCHDOG_AGENT": "1"], arguments: ["Tools"]))
        XCTAssertTrue(WatchdogAgent.shouldRun(configuration: configuration, environment: ["TOOLS_WATCHDOG_AGENT": "agent"], arguments: ["Tools", "--respawn-now"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(configuration: configuration, environment: ["TOOLS_WATCHDOG_AGENT": "agent"], arguments: ["Tools", "--respawn"]))
    }

    // MARK: - tick：判定与拉起

    func testTickIdleWhenMainProcessRunning() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        recorder.mainRunning = true
        let loop = makeLoop(directory: directory, recorder: recorder)
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "1.2.3 (7)", in: directory)
        let state = WatchdogState(abnormalExits: [100])
        try WatchdogStore.writeState(state, in: directory)

        var absentSince: Double? = 123
        let evaluation = loop.tick(now: 2_000, absentSince: &absentSince)
        XCTAssertEqual(evaluation.action, .idle)
        XCTAssertNil(absentSince, "主进程在跑 → 宽限期起点清零")
        XCTAssertTrue(recorder.relaunchRequests.isEmpty)
        XCTAssertEqual(WatchdogStore.readState(in: directory), state, "状态不变")
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 777, "标记不动")
        XCTAssertEqual(recorder.isRunningCalls.first?.path, appExecutablePath)
        XCTAssertEqual(recorder.isRunningCalls.first?.excluded, 999, "排除守护自己")
        XCTAssertEqual(recorder.isRunningCalls.first?.hint, 777, "用标记 pid 快速确认")
    }

    func testTickDoesNotRelaunchWithoutMarker() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(directory: directory, recorder: recorder)
        var absentSince: Double?
        let evaluation = loop.tick(now: 5_000, absentSince: &absentSince)
        XCTAssertEqual(evaluation.action, .idle, "没有 running 标记 = 上次正常退出 → 不拉起")
        XCTAssertTrue(recorder.relaunchRequests.isEmpty)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
    }

    func testTickWaitsThenRelaunchesAndStripsAgentEnvironment() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(directory: directory, recorder: recorder)
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "1.2.3 (7)", in: directory)

        var absentSince: Double?
        let first = loop.tick(now: 2_000, absentSince: &absentSince)
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(absentSince, 2_000)
        XCTAssertTrue(recorder.relaunchRequests.isEmpty)

        let stillWaiting = loop.tick(now: 2_002.5, absentSince: &absentSince)
        XCTAssertEqual(stillWaiting.action, .wait)
        XCTAssertTrue(recorder.relaunchRequests.isEmpty)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 777, "宽限期内不动标记")

        let relaunch = loop.tick(now: 2_003, absentSince: &absentSince)
        XCTAssertEqual(relaunch.action, .relaunch)
        XCTAssertNil(absentSince)
        XCTAssertEqual(recorder.relaunchRequests.count, 1)
        let request = try XCTUnwrap(recorder.relaunchRequests.first)
        XCTAssertEqual(request.launchToolPath, "/usr/bin/open")
        XCTAssertEqual(request.arguments, ["-g", bundlePath, "--args", "--watchdog-relaunch"])
        // 拉起 `open` 前必须去掉守护入口变量（open 会把调用方环境传给被拉起的 app）。
        XCTAssertNil(request.environment["MYAPP_WATCHDOG_AGENT"])
        XCTAssertEqual(request.environment["HOME"], "/Users/tester")
        XCTAssertEqual(request.environment["PATH"], "/usr/bin")

        XCTAssertNil(WatchdogStore.readMarker(in: directory), "拉起前删掉残留标记")
        let state = WatchdogStore.readState(in: directory)
        XCTAssertEqual(state.abnormalExits, [2_003])
        XCTAssertEqual(state.relaunchCount, 1)
        XCTAssertEqual(state.lastRelaunchAt, 2_003)
        XCTAssertFalse(state.paused)
        XCTAssertTrue(recorder.logs.contains { $0.contains("已重新拉起") })
    }

    func testTickRelaunchRequestStripsCustomAgentEnvironmentKey() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let configuration = makeConfiguration(agentEnvironmentKey: "TOOLS_WATCHDOG_AGENT")
        let loop = makeLoop(
            configuration: configuration,
            directory: directory,
            environment: ["TOOLS_WATCHDOG_AGENT": "1", "KEEP": "me"],
            recorder: recorder
        )
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "v", in: directory)
        var absentSince: Double? = 2_000
        let evaluation = loop.tick(now: 2_003, absentSince: &absentSince)
        XCTAssertEqual(evaluation.action, .relaunch)
        XCTAssertEqual(recorder.relaunchRequests.first?.environment, ["KEEP": "me"])
    }

    func testTickRelaunchFailureRestoresMarkerAndCountsExit() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        recorder.relaunchResult = false
        let loop = makeLoop(directory: directory, recorder: recorder)
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "1.2.3 (7)", in: directory)

        var absentSince: Double? = 2_000
        let evaluation = loop.tick(now: 2_003, absentSince: &absentSince)
        XCTAssertEqual(evaluation.action, .relaunch)
        // 拉起失败：标记写回去（下一轮宽限期后重试），这次同样计入异常退出。
        let marker = try XCTUnwrap(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(marker.pid, 777)
        XCTAssertEqual(marker.startedAt, 1_000)
        XCTAssertEqual(marker.version, "1.2.3 (7)")
        let state = WatchdogStore.readState(in: directory)
        XCTAssertEqual(state.abnormalExits, [2_003])
        XCTAssertEqual(state.relaunchCount, 1)

        // 下一轮：宽限期重新计时 → 先 wait，再成功拉起。
        recorder.relaunchResult = true
        let retryWait = loop.tick(now: 3_000, absentSince: &absentSince)
        XCTAssertEqual(retryWait.action, .wait)
        let retry = loop.tick(now: 3_003, absentSince: &absentSince)
        XCTAssertEqual(retry.action, .relaunch)
        XCTAssertEqual(recorder.relaunchRequests.count, 2)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(WatchdogStore.readState(in: directory).relaunchCount, 2)
    }

    func testTickPausesAfterThirdAbnormalExitWithinWindow() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(directory: directory, recorder: recorder)
        var absentSince: Double?

        func crash(at start: Double, markerPid: Int32) throws -> WatchdogEvaluation {
            try WatchdogStore.writeMarker(pid: markerPid, startedAt: start - 5, version: "v", in: directory)
            let wait = loop.tick(now: start, absentSince: &absentSince)
            XCTAssertEqual(wait.action, .wait)
            return loop.tick(now: start + 3, absentSince: &absentSince)
        }

        let first = try crash(at: 100, markerPid: 1001)
        XCTAssertEqual(first.action, .relaunch)
        let second = try crash(at: 110, markerPid: 1002)
        XCTAssertEqual(second.action, .relaunch)
        let third = try crash(at: 120, markerPid: 1003)
        XCTAssertEqual(third.action, .pause)

        XCTAssertEqual(recorder.relaunchRequests.count, 2, "暂停的那次不再拉起")
        let state = WatchdogStore.readState(in: directory)
        XCTAssertTrue(state.paused)
        XCTAssertEqual(state.pausedAt, 123)
        XCTAssertEqual(state.abnormalExits.count, 3)
        XCTAssertEqual(state.relaunchCount, 2)
        XCTAssertTrue(recorder.logs.contains { $0.contains("暂停自动恢复") })
        // 暂停后残留的标记不被删、也不再拉起。
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 1003)
        absentSince = nil
        let afterPause = loop.tick(now: 500, absentSince: &absentSince)
        XCTAssertEqual(afterPause.action, .idle)
        XCTAssertEqual(recorder.relaunchRequests.count, 2)
    }

    func testTickReadsPausedStateFromDiskAndRecoversAfterManualClear() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(directory: directory, recorder: recorder)
        try WatchdogStore.writeState(
            WatchdogState(abnormalExits: [10, 20, 30], paused: true, pausedAt: 30, relaunchCount: 2),
            in: directory
        )
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "v", in: directory)

        var absentSince: Double?
        let paused = loop.tick(now: 9_999, absentSince: &absentSince)
        XCTAssertEqual(paused.action, .idle, "已暂停 → 不再拉起")
        XCTAssertTrue(recorder.relaunchRequests.isEmpty)

        // 模拟手动启动：主进程把 state.json 清掉（守护每跳从磁盘重读，不会卡在内存里的 paused）。
        WatchdogStore.clearState(in: directory)
        let wait = loop.tick(now: 10_000, absentSince: &absentSince)
        XCTAssertEqual(wait.action, .wait)
        let relaunch = loop.tick(now: 10_003, absentSince: &absentSince)
        XCTAssertEqual(relaunch.action, .relaunch)
        XCTAssertEqual(recorder.relaunchRequests.count, 1)
        XCTAssertEqual(WatchdogStore.readState(in: directory).abnormalExits, [10_003])
    }

    func testTickSkipsRelaunchForBareExecutableAndRestoresMarker() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(
            directory: directory,
            executablePath: "/Users/me/Projects/MyApp/.build/debug/MyApp",
            recorder: recorder
        )
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "v", in: directory)
        var absentSince: Double? = 2_000
        let evaluation = loop.tick(now: 2_003, absentSince: &absentSince)
        XCTAssertEqual(evaluation.action, .relaunch)
        XCTAssertTrue(recorder.relaunchRequests.isEmpty, "裸可执行文件（非 .app）不拉起")
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 777, "失败后标记写回")
        XCTAssertEqual(WatchdogStore.readState(in: directory).relaunchCount, 1)
        XCTAssertTrue(recorder.logs.contains { $0.contains("非 .app 包") })
    }

    func testTickWritesStateOnlyWhenItChanges() throws {
        let directory = makeDirectory()
        let recorder = LoopRecorder()
        let loop = makeLoop(directory: directory, recorder: recorder)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], relaunchCount: 1), in: directory)
        try WatchdogStore.writeMarker(pid: 777, startedAt: 1_000, version: "v", in: directory)
        let before = try FileManager.default.attributesOfItem(atPath: WatchdogStore.stateURL(in: directory).path)[.modificationDate] as? Date
        var absentSince: Double? = 2_000
        let evaluation = loop.tick(now: 2_001, absentSince: &absentSince)   // 宽限期内 .wait → 状态不变
        XCTAssertEqual(evaluation.action, .wait)
        let after = try FileManager.default.attributesOfItem(atPath: WatchdogStore.stateURL(in: directory).path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "状态没变就不重写文件")
    }

    // MARK: - 拉起请求

    func testRelaunchRequestArgumentsAndEnvironmentFilter() {
        let request = WatchdogRelaunchRequest(
            bundlePath: "/Applications/MyApp.app",
            relaunchArgument: "--watchdog-relaunch",
            environment: ["MYAPP_WATCHDOG_AGENT": "1", "HOME": "/Users/tester"],
            agentEnvironmentKey: "MYAPP_WATCHDOG_AGENT"
        )
        XCTAssertEqual(request.launchToolPath, "/usr/bin/open")
        XCTAssertEqual(request.arguments, ["-g", "/Applications/MyApp.app", "--args", "--watchdog-relaunch"])
        XCTAssertEqual(request.environment, ["HOME": "/Users/tester"])
    }

    func testAgentMakeLoopWiresConfigurationAndDirectory() {
        let directory = makeDirectory()
        let configuration = makeConfiguration(tickInterval: 0.5, relaunchGrace: 2.0, backoffSequence: [2, 5])
        let agent = WatchdogAgent(configuration: configuration, directory: directory)
        let loop = agent.makeLoop(ownPid: 1, hooks: WatchdogLoopHooks(probe: .live, log: { _ in }))
        XCTAssertEqual(loop.configuration, configuration)
        XCTAssertEqual(loop.directory, directory)
        XCTAssertEqual(loop.configuration.tickInterval, 0.5)
        // 默认目录 = 配置推导的 `~/Library/Application Support/<subdir>/watchdog`。
        let defaultAgent = WatchdogAgent(configuration: configuration)
        XCTAssertEqual(
            defaultAgent.directory.path,
            WatchdogStore.defaultDirectory(configuration: configuration).path
        )
    }

    // MARK: - 进程探测（libproc / kill）

    func testProcessProbeLiveChecksExecutablePathAndLiveness() throws {
        // 拷一份 /bin/sleep 到唯一路径，避免系统里别的同名进程干扰「同可执行路径」判定。
        let directory = makeDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let uniqueExecutable = directory.appendingPathComponent("appwatchdog-probe-sleeper-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: uniqueExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uniqueExecutable.path)

        let process = Process()
        process.executableURL = uniqueExecutable
        process.arguments = ["30"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let pid = process.processIdentifier
        XCTAssertTrue(WatchdogProcessProbe.isAlive(pid: pid), "刚拉起的子进程应存活")
        let path = try XCTUnwrap(WatchdogProcessProbe.executablePath(of: pid))
        XCTAssertEqual(
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
            uniqueExecutable.resolvingSymlinksInPath().path,
            "proc_pidpath 返回可执行文件真实路径（可能带 /private 前缀）：\(path)"
        )

        // 同可执行路径的另一个进程（守护视角：排除自己 + hintPid 快速确认）。
        XCTAssertTrue(WatchdogProcessProbe.isRunning(executablePath: path, excluding: getpid(), hintPid: pid))
        XCTAssertTrue(WatchdogProcessProbe.isRunning(executablePath: path, excluding: getpid()), "无 hintPid 时全表扫描也能找到")
        // 排除那个 pid 本身就不算（守护自己与主进程同路径，必须排除自己）。
        XCTAssertFalse(WatchdogProcessProbe.isRunning(executablePath: path, excluding: pid, hintPid: pid))
        XCTAssertFalse(WatchdogProcessProbe.isRunning(executablePath: path, excluding: pid))

        // 当前测试进程自己的可执行路径可查、且存活。
        XCTAssertNotNil(WatchdogProcessProbe.executablePath(of: getpid()))
        XCTAssertTrue(WatchdogProcessProbe.isAlive(pid: getpid()))

        process.terminate()
        process.waitUntilExit()
        XCTAssertFalse(WatchdogProcessProbe.isAlive(pid: pid), "已退出 → 不存活")
        XCTAssertNil(WatchdogProcessProbe.executablePath(of: pid), "已退出 → 查不到可执行路径")
        XCTAssertFalse(WatchdogProcessProbe.isRunning(executablePath: path, excluding: getpid()), "进程退出后不再算在跑")
        // 非法 pid 一律 false / nil，不崩。
        XCTAssertFalse(WatchdogProcessProbe.isAlive(pid: 0))
        XCTAssertFalse(WatchdogProcessProbe.isAlive(pid: -1))
        XCTAssertNil(WatchdogProcessProbe.executablePath(of: 0))
        XCTAssertFalse(WatchdogProcessProbe.isRunning(executablePath: "", excluding: getpid()))
    }
}
