import XCTest
@testable import AppWatchdog

/// running 标记 / 状态文件的读写、权限、容错、只删自己的标记、陈旧标记清理、设置偏好默认值。
final class WatchdogStoreTests: WatchdogTestCase {
    // MARK: - 标记文件

    func testMarkerWriteReadRoundTripAndPermissions() throws {
        let directory = makeDirectory()
        let written = try WatchdogStore.writeMarker(pid: 1234, startedAt: 1_700_000_000.5, version: "1.2.3 (7)", in: directory)
        XCTAssertEqual(written.pid, 1234)
        XCTAssertEqual(written.schemaVersion, 1)
        let read = WatchdogStore.readMarker(in: directory)
        XCTAssertEqual(read, written)
        let attributes = try FileManager.default.attributesOfItem(atPath: WatchdogStore.runningMarkerURL(in: directory).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // JSON 字段名是跨进程约定（install 脚本按 "pid" 匹配清理）。
        let json = try String(contentsOf: WatchdogStore.runningMarkerURL(in: directory), encoding: .utf8)
        XCTAssertTrue(json.contains("\"pid\""))
        XCTAssertTrue(json.contains("\"startedAt\""))
        XCTAssertTrue(json.contains("\"version\""))
        XCTAssertTrue(json.contains("\"schemaVersion\""))
        XCTAssertEqual(WatchdogStore.runningMarkerFileName, "running.json")
        XCTAssertEqual(WatchdogStore.stateFileName, "state.json")
    }

    func testRemoveMarkerIfOwnedOnlyRemovesOwnPid() throws {
        let directory = makeDirectory()
        try WatchdogStore.writeMarker(pid: 111, startedAt: 1, version: "v", in: directory)
        // 别的 pid（例如更新替换时新版已经改写了标记）→ 不删
        XCTAssertFalse(WatchdogStore.removeMarkerIfOwned(by: 222, in: directory))
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 111)
        // 自己的 pid → 删
        XCTAssertTrue(WatchdogStore.removeMarkerIfOwned(by: 111, in: directory))
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        // 再删一次 / 没有标记 → false，不报错
        XCTAssertFalse(WatchdogStore.removeMarkerIfOwned(by: 111, in: directory))
    }

    func testCorruptOrIncompleteMarkerIsTreatedAsAbsent() throws {
        let directory = makeDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = WatchdogStore.runningMarkerURL(in: directory)
        try Data("{ not json".utf8).write(to: url)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        // pid == 0（缺字段）不合法 → 当没有标记
        try Data("{\"schemaVersion\":1,\"startedAt\":1}".utf8).write(to: url)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        // 缺 version 仍可读（容错默认空串）
        try Data("{\"pid\":5,\"startedAt\":1}".utf8).write(to: url)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 5)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.version, "")
        // 未知字段 / 未知 schemaVersion 一律容忍
        try Data("{\"schemaVersion\":42,\"pid\":9,\"extra\":true}".utf8).write(to: url)
        let tolerant = WatchdogStore.readMarker(in: directory)
        XCTAssertEqual(tolerant?.pid, 9)
        XCTAssertEqual(tolerant?.schemaVersion, 42)
    }

    func testRemoveMarkerIfStaleRemovesOnlyDeadOwnerAndKeepsState() throws {
        let directory = makeDirectory()
        // 没有标记 → false
        XCTAssertFalse(WatchdogStore.removeMarkerIfStale(in: directory, isProcessAlive: { _ in false }))

        // owner 还活着 → 不删（安装脚本不能动正在跑的实例的标记）
        try WatchdogStore.writeMarker(pid: 555, startedAt: 1, version: "v", in: directory)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        XCTAssertFalse(WatchdogStore.removeMarkerIfStale(in: directory, isProcessAlive: { $0 == 555 }))
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 555)

        // owner 已死 → 删标记（= 上次是正常退出，守护保持 idle、不计数）；state.json 一律不碰
        XCTAssertTrue(WatchdogStore.removeMarkerIfStale(in: directory, isProcessAlive: { _ in false }))
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(abnormalExits: [1], paused: true))
        // 已删 → 再调 false
        XCTAssertFalse(WatchdogStore.removeMarkerIfStale(in: directory, isProcessAlive: { _ in false }))
    }

    func testRemoveMarkerIfStaleDefaultsToLiveProcessProbe() throws {
        let directory = makeDirectory()
        // 用一个几乎肯定不存在的 pid（当前 pid 很大 + 兜底上限内）——改用已死亡子进程更可靠：
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let deadPid = process.processIdentifier
        try WatchdogStore.writeMarker(pid: deadPid, startedAt: 1, version: "v", in: directory)
        XCTAssertTrue(WatchdogStore.removeMarkerIfStale(in: directory), "默认探针：已退出的 pid → 陈旧 → 删")
        // 自己的 pid 活着 → 不删
        try WatchdogStore.writeMarker(pid: getpid(), startedAt: 1, version: "v", in: directory)
        XCTAssertFalse(WatchdogStore.removeMarkerIfStale(in: directory), "默认探针：自己还活着 → 不删")
    }

    // MARK: - 状态文件

    func testStateWriteReadRoundTripAndPermissions() throws {
        let directory = makeDirectory()
        let state = WatchdogState(abnormalExits: [1.5, 2.5], paused: true, pausedAt: 2.5, lastRelaunchAt: 2.0, relaunchCount: 2)
        try WatchdogStore.writeState(state, in: directory)
        XCTAssertEqual(WatchdogStore.readState(in: directory), state)
        let attributes = try FileManager.default.attributesOfItem(atPath: WatchdogStore.stateURL(in: directory).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testStateFileMissingOrCorruptFallsBackToDefault() throws {
        let directory = makeDirectory()
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(), "文件不存在 → 默认状态")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("<<<corrupt>>>".utf8).write(to: WatchdogStore.stateURL(in: directory))
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(), "坏 JSON → 默认状态（不崩）")

        // 缺字段 / 未知字段 / 未知 schemaVersion 一律容忍
        try Data("{\"schemaVersion\":99,\"unknownKey\":true,\"paused\":true}".utf8).write(to: WatchdogStore.stateURL(in: directory))
        let tolerant = WatchdogStore.readState(in: directory)
        XCTAssertEqual(tolerant.schemaVersion, 99)
        XCTAssertTrue(tolerant.paused)
        XCTAssertEqual(tolerant.abnormalExits, [])
        XCTAssertEqual(tolerant.relaunchCount, 0)
        XCTAssertNil(tolerant.lastRelaunchAt)
    }

    func testClearStateRemovesFileAndIsIdempotent() throws {
        let directory = makeDirectory()
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        WatchdogStore.clearState(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path))
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
        // 清两次不报错
        WatchdogStore.clearState(in: directory)
        // 清状态不动 running 标记
        try WatchdogStore.writeMarker(pid: 7, startedAt: 1, version: "v", in: directory)
        WatchdogStore.clearState(in: directory)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 7)
    }

    func testWriteCreatesDirectoryPrivately() throws {
        let directory = makeDirectory().appendingPathComponent("nested/watchdog", isDirectory: true)
        try WatchdogStore.writeMarker(pid: 1, startedAt: 1, version: "v", in: directory)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
    }

    // MARK: - 设置偏好

    func testPreferenceDefaultsToEnabledAndPersists() {
        let defaults = makeDefaults()
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults), "缺键默认开（全局规范：默认开启）")
        WatchdogPreferences.setEnabled(false, defaults: defaults)
        XCTAssertFalse(WatchdogPreferences.isEnabled(defaults: defaults))
        WatchdogPreferences.setEnabled(true, defaults: defaults)
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
        // 存了非布尔值的脏数据 → 按默认开处理
        defaults.set("nope", forKey: WatchdogConfiguration.defaultEnabledDefaultsKey)
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
        XCTAssertEqual(WatchdogConfiguration.defaultEnabledDefaultsKey, "crashWatchdogEnabled")
    }

    func testPreferenceHonorsCustomKeyInConfiguration() {
        let defaults = makeDefaults()
        let first = makeConfiguration(bundleIdentifier: "io.github.example.First", enabledDefaultsKey: "first.watchdog.enabled")
        let second = makeConfiguration(bundleIdentifier: "io.github.example.Second", enabledDefaultsKey: "second.watchdog.enabled")
        XCTAssertTrue(WatchdogPreferences.isEnabled(configuration: first, defaults: defaults))
        WatchdogPreferences.setEnabled(false, configuration: first, defaults: defaults)
        XCTAssertFalse(WatchdogPreferences.isEnabled(configuration: first, defaults: defaults))
        XCTAssertTrue(WatchdogPreferences.isEnabled(configuration: second, defaults: defaults), "不同键互不影响")
        // 默认键的便捷接口不受自定义键影响
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
    }
}
