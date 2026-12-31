import XCTest
@testable import AppWatchdog

/// 更新替换 / 安装辅助（`WatchdogMaintenance`）：best-effort `launchctl bootout`、只删 owner 匹配或已死的
/// `running.json`（`state.json` 不碰）、目标 app 识别（bundle 内 plist / label / 候选目录）。
/// 全程用假命令 runner + 临时 Application Support 目录，不调用真实 `launchctl`。
final class WatchdogMaintenanceTests: WatchdogTestCase {
    final class FakeRunner {
        private(set) var commands: [WatchdogCommand] = []
        var exitCode: Int32 = 0

        var runner: WatchdogCommandRunner {
            WatchdogCommandRunner { [weak self] command in
                self?.commands.append(command)
                return self?.exitCode ?? -1
            }
        }
    }

    private lazy var supportDirectory: URL = makeDirectory().appendingPathComponent("Application Support", isDirectory: true)

    private func markerPath(subdirectory: String, support: URL) -> URL {
        support
            .appendingPathComponent(subdirectory, isDirectory: true)
            .appendingPathComponent("watchdog", isDirectory: true)
            .appendingPathComponent("running.json")
    }

    // MARK: - ① + ② 更新替换前

    func testPrepareForReplacementBootoutsLabelAndRemovesDeadMarkerButKeepsState() throws {
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 4321, startedAt: 1, version: "1.2.3 (7)", in: directory)
        let state = WatchdogState(abnormalExits: [1, 2], paused: true, pausedAt: 2, relaunchCount: 1)
        try WatchdogStore.writeState(state, in: directory)
        let fake = FakeRunner()

        let report = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            runningPID: nil,
            uid: 501,
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )

        XCTAssertEqual(report.bundleIdentifier, "io.github.example.MyApp")
        XCTAssertEqual(report.label, "io.github.example.MyApp.watchdog")
        XCTAssertFalse(report.appHasWatchdogPlist, "没给 appURL → 不知道 plist 情况")
        XCTAssertEqual(report.bootoutCommand?.executablePath, "/bin/launchctl")
        XCTAssertEqual(report.bootoutCommand?.arguments, ["bootout", "gui/501/io.github.example.MyApp.watchdog"])
        XCTAssertEqual(report.bootoutCommand?.commandLine, "/bin/launchctl bootout gui/501/io.github.example.MyApp.watchdog")
        XCTAssertEqual(report.bootoutExitCode, 0)
        XCTAssertEqual(fake.commands, [report.bootoutCommand])
        XCTAssertEqual(report.removedMarkerPaths, [markerPath(subdirectory: "MyApp", support: support).path])
        XCTAssertEqual(report.keptMarkerPaths, [])
        // running.json 删了，state.json 原样保留（不碰）。
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(WatchdogStore.readState(in: directory), state)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path))
    }

    func testRunsBootoutBeforeReadingMarker() throws {
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 4321, startedAt: 1, version: "v", in: directory)
        var events: [String] = []
        let report = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            commandRunner: WatchdogCommandRunner { command in
                events.append("bootout:" + command.arguments.joined(separator: " "))
                return 0
            },
            isProcessAlive: { pid in
                events.append("probe:\(pid)")
                return false
            },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(
            events,
            ["bootout:bootout gui/\(getuid())/io.github.example.MyApp.watchdog", "probe:4321"],
            "顺序：先 bootout 停掉守护，再探测 / 清理标记"
        )
        XCTAssertEqual(report.removedMarkerPaths.count, 1)
    }

    func testPrepareForReplacementKeepsMarkerOfLiveOwnerUnlessRunningPIDMatches() throws {
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 555, startedAt: 1, version: "v", in: directory)
        let markerURL = WatchdogStore.runningMarkerURL(in: directory)
        let fake = FakeRunner()

        // owner 活着 + 没给 runningPID → 不删（不能动正在跑的实例的标记）。
        let kept = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            runningPID: nil,
            commandRunner: fake.runner,
            isProcessAlive: { $0 == 555 },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(kept.removedMarkerPaths, [])
        XCTAssertEqual(kept.keptMarkerPaths, [markerURL.path])
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 555)

        // runningPID 匹配 → 即使进程看起来还活着也删（那是即将被替换掉的旧主进程）。
        let removed = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            runningPID: 555,
            commandRunner: fake.runner,
            isProcessAlive: { $0 == 555 },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(removed.removedMarkerPaths, [markerURL.path])
        XCTAssertEqual(removed.keptMarkerPaths, [])
        XCTAssertNil(WatchdogStore.readMarker(in: directory))

        // runningPID 不匹配（另一个 pid）+ owner 活着 → 保留。
        try WatchdogStore.writeMarker(pid: 555, startedAt: 1, version: "v", in: directory)
        let mismatched = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            runningPID: 777,
            commandRunner: fake.runner,
            isProcessAlive: { $0 == 555 },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(mismatched.removedMarkerPaths, [])
        XCTAssertEqual(mismatched.keptMarkerPaths, [markerURL.path])
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 555)
    }

    func testPrepareForReplacementBootoutFailureIsBestEffort() throws {
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 4321, startedAt: 1, version: "v", in: directory)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1]), in: directory)
        let fake = FakeRunner()
        fake.exitCode = 3   // 例如 launchctl: Boot-out failed: 3: No such process（没登记 / 已停）

        let report = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )

        XCTAssertEqual(report.bootoutExitCode, 3, "bootout 失败只记退出码，不抛错")
        XCTAssertEqual(report.removedMarkerPaths.count, 1, "bootout 失败也照样清陈旧标记")
        XCTAssertEqual(WatchdogStore.readState(in: directory).abnormalExits, [1], "state.json 不碰")
    }

    func testPrepareForReplacementLeavesCorruptMarkerUntouched() throws {
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let markerURL = WatchdogStore.runningMarkerURL(in: directory)
        try Data("{ broken".utf8).write(to: markerURL)
        let fake = FakeRunner()

        let report = WatchdogMaintenance.prepareForReplacement(
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "MyApp",
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(report.removedMarkerPaths, [])
        XCTAssertEqual(report.keptMarkerPaths, [markerURL.path], "读不出 pid 的标记不动（守护也当它不存在）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testPrepareForReplacementWithoutIdentityDoesNothing() {
        let fake = FakeRunner()
        let report = WatchdogMaintenance.prepareForReplacement(
            appAt: nil,
            bundleIdentifier: nil,
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: supportDirectory
        )
        XCTAssertNil(report.label)
        XCTAssertNil(report.bootoutCommand, "没有任何身份信息 → 不执行 bootout")
        XCTAssertNil(report.bootoutExitCode)
        XCTAssertTrue(fake.commands.isEmpty)
        XCTAssertEqual(report.removedMarkerPaths, [])
        XCTAssertEqual(report.keptMarkerPaths, [])
    }

    // MARK: - 目标 app 识别（appURL）

    func testPrepareForReplacementResolvesBundleIdentifierAndLabelFromAppBundle() throws {
        let fakeBundle = try makeFakeAppBundle(
            appName: "MyApp",
            bundleIdentifier: "io.github.example.MyApp",
            executableName: "MyApp"
        )
        let support = supportDirectory
        let directory = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 4321, startedAt: 1, version: "v", in: directory)
        let fake = FakeRunner()

        let report = WatchdogMaintenance.prepareForReplacement(
            appAt: fakeBundle.appURL,
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )

        XCTAssertEqual(report.bundleIdentifier, "io.github.example.MyApp", "bundle id 从 app 的 Info.plist 读")
        XCTAssertEqual(report.label, "io.github.example.MyApp.watchdog", "label 取自 bundle 内 LaunchAgent plist")
        XCTAssertTrue(report.appHasWatchdogPlist)
        XCTAssertEqual(report.bootoutCommand?.arguments, ["bootout", "gui/\(getuid())/io.github.example.MyApp.watchdog"])
        XCTAssertEqual(report.bootoutExitCode, 0)
        XCTAssertEqual(report.removedMarkerPaths, [WatchdogStore.runningMarkerURL(in: directory).path])
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
    }

    func testPrepareForReplacementPrefersLabelFromBundlePlistOverDefault() throws {
        let fakeBundle = try makeFakeAppBundle(watchdogPlistName: "io.github.example.MyApp.watchdog.plist")
        // 改写 plist 的 Label 为自定义值 → 维护 API 应以 plist 的 Label 为准（与 SMAppService 登记的一致）。
        let plistURL = fakeBundle.appURL.appendingPathComponent("Contents/Library/LaunchAgents/io.github.example.MyApp.watchdog.plist")
        let custom: [String: Any] = ["Label": "com.example.custom-watchdog", "BundleProgram": "Contents/MacOS/MyApp"]
        let data = try PropertyListSerialization.data(fromPropertyList: custom, format: .xml, options: 0)
        try data.write(to: plistURL)
        let fake = FakeRunner()

        let report = WatchdogMaintenance.prepareForReplacement(
            appAt: fakeBundle.appURL,
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: supportDirectory
        )
        XCTAssertEqual(report.label, "com.example.custom-watchdog")
        XCTAssertEqual(report.bootoutCommand?.arguments.last, "gui/\(getuid())/com.example.custom-watchdog")
        // 显式传 label 覆盖一切。
        let override = WatchdogMaintenance.prepareForReplacement(
            appAt: fakeBundle.appURL,
            label: "explicit.label",
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: supportDirectory
        )
        XCTAssertEqual(override.label, "explicit.label")
        XCTAssertEqual(override.bootoutCommand?.arguments.last, "gui/\(getuid())/explicit.label")
    }

    func testClearRunningMarkerFindsExecutableNameDirectoryWhenSubdirectoryOmitted() throws {
        // 宿主把数据放在 ~/Library/Application Support/<可执行名>/（不是 bundle id）→ 不传 subdirectory 时按候选自动找。
        let fakeBundle = try makeFakeAppBundle(bundleIdentifier: "io.github.example.MyApp", executableName: "MyApp")
        let support = supportDirectory
        let byExecutableName = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 4321, startedAt: 1, version: "v", in: byExecutableName)
        let fake = FakeRunner()

        let report = WatchdogMaintenance.prepareForReplacement(
            appAt: fakeBundle.appURL,
            commandRunner: fake.runner,
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(report.removedMarkerPaths, [WatchdogStore.runningMarkerURL(in: byExecutableName).path])
        XCTAssertNil(WatchdogStore.readMarker(in: byExecutableName))
    }

    func testClearRunningMarkerHonorsExplicitSubdirectoryOnly() throws {
        let fakeBundle = try makeFakeAppBundle(bundleIdentifier: "io.github.example.MyApp", executableName: "MyApp")
        let support = supportDirectory
        // 同名候选目录里各有一个陈旧标记；显式指定 subdirectory → 只动那一个。
        let byExecutableName = support.appendingPathComponent("MyApp/watchdog", isDirectory: true)
        let byBundleID = support.appendingPathComponent("io.github.example.MyApp/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 111, startedAt: 1, version: "v", in: byExecutableName)
        try WatchdogStore.writeMarker(pid: 222, startedAt: 1, version: "v", in: byBundleID)

        let result = WatchdogMaintenance.clearRunningMarker(
            appAt: fakeBundle.appURL,
            applicationSupportSubdirectory: "io.github.example.MyApp",
            isProcessAlive: { _ in false },
            applicationSupportDirectory: support
        )
        XCTAssertEqual(result.removed, [WatchdogStore.runningMarkerURL(in: byBundleID).path])
        XCTAssertEqual(result.kept, [])
        XCTAssertEqual(WatchdogStore.readMarker(in: byExecutableName)?.pid, 111, "显式指定时不动别的目录")
        XCTAssertNil(WatchdogStore.readMarker(in: byBundleID))
    }

    // MARK: - ③ 识别辅助

    func testWatchdogDetectionHelpers() throws {
        let withWatchdog = try makeFakeAppBundle(bundleIdentifier: "io.github.example.MyApp", executableName: "MyApp")
        XCTAssertTrue(WatchdogMaintenance.hasWatchdog(appAt: withWatchdog.appURL, bundleIdentifier: "io.github.example.MyApp"))
        XCTAssertTrue(WatchdogMaintenance.hasWatchdog(appAt: withWatchdog.appURL), "不传 bundle id 也按 *.watchdog.plist 找")
        XCTAssertNotNil(WatchdogMaintenance.watchdogPlistURL(appAt: withWatchdog.appURL, bundleIdentifier: "io.github.example.MyApp"))
        XCTAssertEqual(WatchdogMaintenance.watchdogLabel(appAt: withWatchdog.appURL), "io.github.example.MyApp.watchdog")

        // store 变体 / 没有守护 plist 的 bundle。
        let withoutWatchdog = try makeFakeAppBundle(watchdogPlistName: nil)
        XCTAssertFalse(WatchdogMaintenance.hasWatchdog(appAt: withoutWatchdog.appURL))
        XCTAssertNil(WatchdogMaintenance.watchdogPlistURL(appAt: withoutWatchdog.appURL))
        // 没有 plist 时 label 退回 <bundleIdentifier>.watchdog；bundle id 从 Info.plist 读。
        XCTAssertEqual(WatchdogMaintenance.watchdogLabel(appAt: withoutWatchdog.appURL), "io.github.example.MyApp.watchdog")
        // 非 app 目录 / 什么都没有 → nil / false。
        let emptyDirectory = makeDirectory()
        try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
        XCTAssertFalse(WatchdogMaintenance.hasWatchdog(appAt: emptyDirectory))
        XCTAssertNil(WatchdogMaintenance.watchdogLabel(appAt: emptyDirectory))
        XCTAssertEqual(WatchdogMaintenance.watchdogLabel(appAt: nil, bundleIdentifier: "com.example.Only"), "com.example.Only.watchdog")
    }

    func testBootoutCommandBuilder() {
        let command = WatchdogMaintenance.bootoutCommand(label: "com.example.Only.watchdog", uid: 501)
        XCTAssertEqual(command.executablePath, "/bin/launchctl")
        XCTAssertEqual(command.arguments, ["bootout", "gui/501/com.example.Only.watchdog"])
        XCTAssertEqual(WatchdogMaintenance.launchctlPath, "/bin/launchctl")
    }

    func testCandidateDirectoriesOrderAndDeduplication() throws {
        let fakeBundle = try makeFakeAppBundle(
            appName: "MyApp",
            bundleIdentifier: "io.github.example.MyApp",
            executableName: "MyApp"
        )
        let support = supportDirectory
        let candidates = WatchdogMaintenance.candidateWatchdogDirectories(
            appAt: fakeBundle.appURL,
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportDirectory: support
        ).map { $0.deletingLastPathComponent().lastPathComponent }
        XCTAssertEqual(candidates, ["io.github.example.MyApp", "MyApp"], "bundle id → 可执行名 / 应用名，去重")
        // 显式 subdirectory → 只有它。
        let explicit = WatchdogMaintenance.candidateWatchdogDirectories(
            appAt: fakeBundle.appURL,
            bundleIdentifier: "io.github.example.MyApp",
            applicationSupportSubdirectory: "Custom",
            applicationSupportDirectory: support
        )
        XCTAssertEqual(explicit.map(\.lastPathComponent), ["watchdog"])
        XCTAssertEqual(explicit.first?.deletingLastPathComponent().lastPathComponent, "Custom")
    }

    func testCommandRunnerLiveUsesProcessWithoutShell() throws {
        // 真实 runner 跑一个无副作用命令：/usr/bin/true → 0；不存在的可执行文件 → -1（不抛错）。
        let success = WatchdogCommandRunner.live.run(WatchdogCommand(executablePath: "/usr/bin/true", arguments: []))
        XCTAssertEqual(success, 0)
        let failure = WatchdogCommandRunner.live.run(WatchdogCommand(executablePath: "/nonexistent/appwatchdog-no-such-tool", arguments: ["x"]))
        XCTAssertEqual(failure, -1)
    }
}
