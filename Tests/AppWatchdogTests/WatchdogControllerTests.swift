import XCTest
@testable import AppWatchdog

/// 主进程侧接线：启动写标记 / 手动启动清零 / 守护拉起保留计数 / 关闭开关清理 / 正常退出删标记并注销 /
/// 更新交接不注销 / 指纹变化重登记 / 失败与 requiresApproval 状态 / 版本与指纹格式。
/// 全程用假 .app bundle + 假 LaunchAgent 服务，不调用真实 SMAppService。
@MainActor
final class WatchdogControllerTests: WatchdogTestCase {
    private func makeController(
        fake: FakeAppBundle,
        directory: URL,
        defaults: UserDefaults,
        service: FakeAgentService,
        configuration: WatchdogConfiguration? = nil,
        arguments: [String] = ["MyApp"],
        probe: WatchdogProcessProbing = .live
    ) -> WatchdogController {
        let configuration = configuration ?? makeConfiguration()
        let registration = WatchdogAgentRegistration(
            configuration: configuration,
            defaults: defaults,
            bundleURL: fake.appURL,
            serviceFactory: { _ in service }
        )
        return WatchdogController(
            configuration: configuration,
            directory: directory,
            defaults: defaults,
            bundle: fake.bundle,
            arguments: arguments,
            installsAtexitHandler: false,
            probe: probe,
            registration: registration
        )
    }

    // MARK: - 启动

    func testInitialStateBeforeLaunch() throws {
        let fake = try makeFakeAppBundle()
        let controller = makeController(fake: fake, directory: makeDirectory(), defaults: makeDefaults(), service: FakeAgentService())
        XCTAssertTrue(controller.enabled, "缺键默认开")
        XCTAssertTrue(controller.isSupported)
        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
    }

    func testLaunchWritesRunningMarkerAndRegisters() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)

        controller.applicationDidFinishLaunching()

        let marker = try XCTUnwrap(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(marker.pid, getpid())
        XCTAssertEqual(marker.version, "1.2.3 (7)")
        XCTAssertGreaterThan(marker.startedAt, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WatchdogStore.runningMarkerURL(in: directory).path))
        XCTAssertEqual(controller.status, .enabled, "首次登记成功 → 运行中")
        XCTAssertEqual(service.calls, ["register"])
        XCTAssertEqual(
            controller.registrationFingerprintForTests(fake: fake),
            WatchdogController.registrationFingerprint(bundle: fake.bundle)
        )
        XCTAssertEqual(
            defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey),
            WatchdogController.registrationFingerprint(bundle: fake.bundle)
        )
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
    }

    func testManualLaunchClearsPausedStateAndReportsRecovery() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        try WatchdogStore.writeState(
            WatchdogState(abnormalExits: [1, 2, 3], paused: true, pausedAt: 3, relaunchCount: 2),
            in: directory
        )
        let controller = makeController(
            fake: fake,
            directory: directory,
            defaults: defaults,
            service: FakeAgentService(),
            arguments: ["/Applications/MyApp.app/Contents/MacOS/MyApp"]
        )
        controller.applicationDidFinishLaunching()
        XCTAssertTrue(controller.pausedRecoveredAtLaunch, "手动启动发现上次暂停 → 宿主设置页可提示")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path), "手动启动清零状态")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
    }

    func testWatchdogRelaunchKeepsCrashCounter() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let previous = WatchdogState(abnormalExits: [100, 200], lastRelaunchAt: 200, relaunchCount: 1)
        try WatchdogStore.writeState(previous, in: directory)
        let controller = makeController(
            fake: fake,
            directory: directory,
            defaults: defaults,
            service: FakeAgentService(),
            arguments: ["/Applications/MyApp.app/Contents/MacOS/MyApp", WatchdogConfiguration.defaultRelaunchArgument]
        )
        controller.applicationDidFinishLaunching()
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
        let kept = WatchdogStore.readState(in: directory)
        XCTAssertEqual(kept.abnormalExits, [100, 200], "守护拉起的实例不能清零崩溃计数（否则崩溃循环保护失效）")
        XCTAssertEqual(kept.relaunchCount, 1)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid(), "新实例写自己的 running 标记")
    }

    func testDisabledPreferenceSkipsMarkerAndCleansUp() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        WatchdogPreferences.setEnabled(false, defaults: defaults)
        // 上次开着时留下的标记 / 状态 / agent 登记。
        try WatchdogStore.writeMarker(pid: 99, startedAt: 1, version: "v", in: directory)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        defaults.set("old-fingerprint", forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey)
        let service = FakeAgentService(status: .enabled)
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        XCTAssertFalse(controller.enabled)
        XCTAssertEqual(controller.status, .disabled)

        controller.applicationDidFinishLaunching()

        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 99, "关着不写自己的标记；别人的标记（pid 99）也不归自己删")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(), "关着清掉残留崩溃状态")
        XCTAssertEqual(service.calls, ["unregister"], "关着注销残留的 agent")
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))
    }

    // MARK: - 设置开关

    func testSetEnabledTogglesPreferenceMarkerAndState() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        controller.applicationDidFinishLaunching()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(controller.status, .enabled)
        let callsAfterLaunch = service.calls.count

        controller.setEnabled(false)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(WatchdogPreferences.isEnabled(configuration: controller.configuration, defaults: defaults), "写偏好 = 关闭")
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "关掉守护删自己的标记")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
        XCTAssertEqual(Array(service.calls.dropFirst(callsAfterLaunch)), ["unregister"])
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))

        controller.setEnabled(true)
        XCTAssertTrue(controller.enabled)
        XCTAssertTrue(WatchdogPreferences.isEnabled(configuration: controller.configuration, defaults: defaults))
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid(), "重新打开守护立刻写标记")
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(Array(service.calls.dropFirst(callsAfterLaunch + 1)), ["register"])
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
    }

    func testSetEnabledSameValueIsNoOp() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        controller.applicationDidFinishLaunching()
        let callsAfterLaunch = service.calls
        controller.setEnabled(true)
        XCTAssertEqual(service.calls, callsAfterLaunch, "值没变 → 不重复登记 / 不写标记")
    }

    func testSetEnabledWritesMarkerUnderConfiguredDefaultsKey() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let configuration = makeConfiguration(enabledDefaultsKey: "myapp.crashWatchdog.enabled")
        let controller = makeController(
            fake: fake,
            directory: directory,
            defaults: defaults,
            service: FakeAgentService(),
            configuration: configuration
        )
        XCTAssertTrue(controller.enabled, "自定义键缺省 = 默认开")
        controller.applicationDidFinishLaunching()
        controller.setEnabled(false)
        XCTAssertEqual(defaults.object(forKey: "myapp.crashWatchdog.enabled") as? Bool, false)
        XCTAssertNil(defaults.object(forKey: WatchdogConfiguration.defaultEnabledDefaultsKey), "不动默认键")
        controller.setEnabled(true)
        XCTAssertEqual(defaults.object(forKey: "myapp.crashWatchdog.enabled") as? Bool, true)
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
    }

    // MARK: - 正常退出

    func testTerminateRemovesOwnMarkerClearsStateAndUnregisters() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        controller.applicationDidFinishLaunching()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1, 2]), in: directory)

        controller.applicationWillTerminate()

        XCTAssertNil(WatchdogStore.readMarker(in: directory), "正常退出删标记 → 守护不会拉起")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path),
                       "正常退出清掉崩溃计数 / 暂停状态")
        XCTAssertEqual(service.calls, ["register", "unregister"], "没有更新交接 → 注销 agent")
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))
    }

    func testTerminateKeepsAgentDuringUpdateHandoffWhenNewInstanceRunning() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let ownPid = getpid()
        let newerPid = getpid() + 1
        let appPath = fake.executableURL.path
        let probe = WatchdogProcessProbing(
            executablePath: { pid in pid == ownPid ? appPath : nil },
            isRunning: { path, excluded, hint in hint == newerPid && path == appPath && excluded == ownPid },
            isAlive: { _ in false }
        )
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service, probe: probe)
        controller.applicationDidFinishLaunching()
        // 模拟更新替换：新版已经启动并把自己的 pid 写进同一个标记文件。
        try WatchdogStore.writeMarker(pid: newerPid, startedAt: Date().timeIntervalSince1970, version: "1.3.0 (8)", in: directory)

        controller.applicationWillTerminate()

        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, newerPid, "旧版退出不能删掉新版（另一个 pid）的标记")
        XCTAssertEqual(service.calls, ["register"], "新版接管中 → 旧版退出不注销 agent")
        XCTAssertNotNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey),
                        "指纹留给新版刷新")
    }

    func testTerminateUnregistersWhenHandoffMarkerOwnerIsNotRunning() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let newerPid = getpid() + 1
        let appPath = fake.executableURL.path
        let probe = WatchdogProcessProbing(
            executablePath: { pid in pid == getpid() ? appPath : nil },
            isRunning: { _, _, _ in false },
            isAlive: { _ in false }
        )
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service, probe: probe)
        controller.applicationDidFinishLaunching()
        // 标记是一个已经不存在的 pid（例如新版后来也退了 / 陈旧的标记）→ 不算交接 → 照常注销。
        try WatchdogStore.writeMarker(pid: newerPid, startedAt: 1, version: "1.3.0 (8)", in: directory)

        controller.applicationWillTerminate()

        XCTAssertEqual(service.calls, ["register", "unregister"])
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))
    }

    // MARK: - 不支持 / 登记状态

    func testUnsupportedBundleDoesNothing() throws {
        let fake = try makeFakeAppBundle(watchdogPlistName: nil)
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService()
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        XCTAssertFalse(controller.isSupported)
        XCTAssertEqual(controller.status, .unsupported, "bundle 里没有 LaunchAgent plist → 不支持")

        controller.applicationDidFinishLaunching()
        XCTAssertEqual(controller.status, .unsupported)
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "不支持时不写标记")
        XCTAssertTrue(service.calls.isEmpty, "不支持时不调用 SMAppService")

        controller.setEnabled(false)
        XCTAssertEqual(controller.status, .unsupported)
        XCTAssertTrue(service.calls.isEmpty)
        XCTAssertFalse(WatchdogPreferences.isEnabled(configuration: controller.configuration, defaults: defaults), "偏好照常写")

        controller.applicationWillTerminate()
        XCTAssertTrue(service.calls.isEmpty)
    }

    func testRegistrationFailureSurfacesAsFailedStatus() throws {
        let fake = try makeFakeAppBundle()
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        service.registerError = NSError(domain: "appwatchdog.tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "signature rejected"])
        let controller = makeController(fake: fake, directory: directory, defaults: defaults, service: service)

        controller.applicationDidFinishLaunching()

        guard case .failed(let message) = controller.status else {
            return XCTFail("登记失败应映射成 .failed，实际：\(controller.status)")
        }
        XCTAssertTrue(message.contains("signature rejected"))
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory), "登记失败不影响写标记 / App 正常使用")
    }

    func testRequiresApprovalStatus() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .requiresApproval)
        let controller = makeController(fake: fake, directory: makeDirectory(), defaults: defaults, service: service)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(controller.status, .requiresApproval, "用户在系统设置关了后台运行 → 不重复登记，提示")
        XCTAssertTrue(service.calls.isEmpty)
    }

    func testFingerprintChangeReregistersOnNextLaunch() throws {
        let fake = try makeFakeAppBundle(shortVersion: "1.2.3", buildVersion: "7")
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        let first = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        first.applicationDidFinishLaunching()
        let firstFingerprint = WatchdogController.registrationFingerprint(bundle: fake.bundle)
        XCTAssertEqual(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey), firstFingerprint)
        XCTAssertEqual(service.calls, ["register"])

        // 模拟更新替换 / 本地重建：同版本但二进制变了 → 指纹变 → 下次启动先注销再登记。
        try Data("#!/bin/sh\nexit 0\n# rebuilt with a longer body\n".utf8).write(to: fake.executableURL)
        let secondFingerprint = WatchdogController.registrationFingerprint(bundle: fake.bundle)
        XCTAssertNotEqual(firstFingerprint, secondFingerprint)
        let second = makeController(fake: fake, directory: directory, defaults: defaults, service: service)
        second.applicationDidFinishLaunching()
        XCTAssertEqual(service.calls, ["register", "unregister", "register"])
        XCTAssertEqual(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey), secondFingerprint)
        XCTAssertEqual(second.status, .enabled)
    }

    // MARK: - 版本 / 指纹

    func testBundleVersionAndFingerprintFormat() throws {
        let fake = try makeFakeAppBundle(shortVersion: "1.2.3", buildVersion: "7")
        XCTAssertEqual(WatchdogController.bundleVersion(bundle: fake.bundle), "1.2.3 (7)")
        let fingerprint = WatchdogController.registrationFingerprint(bundle: fake.bundle)
        XCTAssertTrue(fingerprint.hasPrefix("1.2.3 (7)|"), "指纹以 bundle 版本开头")
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 3, "指纹 = 版本 | 可执行文件大小 | 修改时间")
        XCTAssertEqual(fingerprint, WatchdogController.registrationFingerprint(bundle: fake.bundle), "同一二进制指纹稳定")
        XCTAssertGreaterThan(Int(parts[1]) ?? 0, 0)
        // 缺 Info.plist 键（默认 Bundle.main 也在用）不会崩，回退 "0 (0)"。
        XCTAssertFalse(WatchdogController.bundleVersion(bundle: .main).isEmpty)
        XCTAssertEqual(WatchdogController.registrationFingerprint(bundle: .main).split(separator: "|").count, 3)
    }
}

private extension WatchdogController {
    func registrationFingerprintForTests(fake: FakeAppBundle) -> String {
        WatchdogController.registrationFingerprint(bundle: fake.bundle)
    }
}
