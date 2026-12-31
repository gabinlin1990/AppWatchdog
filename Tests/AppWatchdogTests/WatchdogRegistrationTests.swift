import XCTest
@testable import AppWatchdog

/// `SMAppService.agent` 登记封装（用假服务 + 假 .app bundle，不真的调用系统接口）：
/// 支持判定、首次登记、指纹一致跳过、指纹变化重登记、requiresApproval、失败、注销与清理指纹。
final class WatchdogRegistrationTests: WatchdogTestCase {
    private func makeRegistration(
        fake: FakeAppBundle,
        defaults: UserDefaults,
        service: FakeAgentService,
        configuration: WatchdogConfiguration? = nil,
        bundleURL: URL? = nil
    ) -> WatchdogAgentRegistration {
        let configuration = configuration ?? makeConfiguration()
        return WatchdogAgentRegistration(
            configuration: configuration,
            defaults: defaults,
            bundleURL: bundleURL ?? fake.appURL,
            serviceFactory: { _ in service }
        )
    }

    func testRegistrationUnsupportedOutsideAppBundle() {
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        // 测试 runner 不是 .app（或其 bundle 里没有 LaunchAgents plist）→ 不支持、不调用服务。
        let registration = WatchdogAgentRegistration(
            configuration: makeConfiguration(),
            defaults: defaults,
            serviceFactory: { _ in service }
        )
        XCTAssertFalse(registration.isSupported)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "1.2.3 (7)|1|2"), .unsupported)
        registration.unregisterQuietly()
        XCTAssertTrue(service.calls.isEmpty, "不支持时不得调用 SMAppService")
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))
    }

    func testRegistrationUnsupportedWhenPlistMissingInBundle() throws {
        let fake = try makeFakeAppBundle(watchdogPlistName: nil)
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertEqual(fake.appURL.pathExtension, "app")
        XCTAssertFalse(registration.isSupported, "bundle 内没有 LaunchAgents plist → 不支持")
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .unsupported)
        registration.unregisterQuietly()
        XCTAssertTrue(service.calls.isEmpty)
    }

    func testRegistrationRegistersWhenNotRegisteredAndStoresFingerprint() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertTrue(registration.isSupported)
        XCTAssertNil(registration.recordedFingerprint)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "1.2.3 (7)|1|2"), .registered)
        XCTAssertEqual(service.calls, ["register"])
        XCTAssertEqual(registration.recordedFingerprint, "1.2.3 (7)|1|2")
        XCTAssertEqual(
            defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey),
            "1.2.3 (7)|1|2"
        )
    }

    func testRegistrationSkipsWhenEnabledWithSameFingerprint() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .enabled)
        let fingerprint = "1.2.3 (7)|1|2"
        defaults.set(fingerprint, forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: fingerprint), .alreadyRegistered)
        XCTAssertTrue(service.calls.isEmpty, "已登记且指纹一致 → 不重复登记")
    }

    func testRegistrationReRegistersWhenFingerprintChanges() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .enabled)
        defaults.set("1.2.3 (7)|1|2", forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        // 更新替换 / 本地重建后指纹变了 → 先注销再登记（否则 launchd 可能还指着旧二进制）。
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "1.3.0 (8)|9|10"), .registered)
        XCTAssertEqual(service.calls, ["unregister", "register"])
        XCTAssertEqual(registration.recordedFingerprint, "1.3.0 (8)|9|10")
    }

    func testRegistrationReRegistersWhenEnabledWithoutRecordedFingerprint() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .enabled)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertNil(registration.recordedFingerprint)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .registered)
        XCTAssertEqual(service.calls, ["unregister", "register"])
        XCTAssertEqual(registration.recordedFingerprint, "fp")
    }

    func testRegistrationNotFoundRegisters() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notFound)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .registered)
        XCTAssertEqual(service.calls, ["register"])
    }

    func testRegistrationRequiresApprovalDoesNotRegister() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .requiresApproval)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .requiresApproval)
        XCTAssertTrue(service.calls.isEmpty)
        XCTAssertNil(registration.recordedFingerprint)
    }

    func testRegistrationUnknownStatusTreatedAsRequiresApproval() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .unknown)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .requiresApproval)
        XCTAssertTrue(service.calls.isEmpty)
    }

    func testRegistrationFailureReturnsFailedWithoutRecordingFingerprint() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        service.registerError = NSError(domain: "appwatchdog.tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "signature rejected"])
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        guard case .failed(let message) = registration.ensureRegistered(fingerprint: "fp") else {
            return XCTFail("登记失败应返回 .failed")
        }
        XCTAssertTrue(message.contains("signature rejected"))
        XCTAssertEqual(service.calls, ["register"])
        XCTAssertNil(registration.recordedFingerprint, "登记失败不记指纹（下次启动重试）")
    }

    func testUnregisterQuietlyUnregistersAndClearsFingerprint() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .enabled)
        defaults.set("fp", forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey)
        let registration = makeRegistration(fake: fake, defaults: defaults, service: service)
        registration.unregisterQuietly()
        XCTAssertEqual(service.calls, ["unregister"])
        XCTAssertNil(registration.recordedFingerprint)

        // 已是 notRegistered → 不再调 unregister（只清指纹）；注销抛错也静默。
        let quietService = FakeAgentService(status: .notRegistered)
        defaults.set("fp2", forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey)
        let quietRegistration = makeRegistration(fake: fake, defaults: defaults, service: quietService)
        quietRegistration.unregisterQuietly()
        XCTAssertTrue(quietService.calls.isEmpty)
        XCTAssertNil(quietRegistration.recordedFingerprint)

        let failingService = FakeAgentService(status: .enabled)
        failingService.unregisterError = NSError(domain: "appwatchdog.tests", code: 2)
        let failingRegistration = makeRegistration(fake: fake, defaults: defaults, service: failingService)
        failingRegistration.unregisterQuietly()
        XCTAssertEqual(failingService.calls, ["unregister"])
        XCTAssertNil(failingRegistration.recordedFingerprint, "注销抛错仍清指纹、不向外抛")
    }

    func testRegistrationUsesConfiguredPlistNameAndFingerprintKey() throws {
        let fake = try makeFakeAppBundle()
        let defaults = makeDefaults()
        let service = FakeAgentService(status: .notRegistered)
        var requestedPlistNames: [String] = []
        let configuration = makeConfiguration(
            bundleIdentifier: "io.github.example.MyApp",
            executableName: "MyApp",
            label: "com.example.custom-watchdog",
            plistName: "com.example.custom.plist",
            registeredFingerprintDefaultsKey: "custom.registeredFingerprint"
        )
        let registration = WatchdogAgentRegistration(
            configuration: configuration,
            defaults: defaults,
            bundleURL: fake.appURL,
            serviceFactory: { plistName in
                requestedPlistNames.append(plistName)
                return service
            }
        )
        // 自定义 plist 名不在假 bundle 里 → 不支持（确认是走配置里的相对路径判定）。
        XCTAssertFalse(registration.isSupported)

        // 放上自定义 plist 后支持；登记时工厂收到配置里的 plistName，指纹写在配置里的键。
        let launchAgents = fake.appURL.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8)
            .write(to: launchAgents.appendingPathComponent("com.example.custom.plist"))
        XCTAssertTrue(registration.isSupported)
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "fp"), .registered)
        XCTAssertEqual(requestedPlistNames, ["com.example.custom.plist"])
        XCTAssertEqual(defaults.string(forKey: "custom.registeredFingerprint"), "fp")
        XCTAssertNil(defaults.string(forKey: WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey))
    }
}
