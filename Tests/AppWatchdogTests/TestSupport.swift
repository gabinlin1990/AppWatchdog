import XCTest
@testable import AppWatchdog

/// 测试公共设施：临时目录 / 隔离的 UserDefaults suite / 测试配置 / 假 LaunchAgent 服务 / 假 .app bundle。
class WatchdogTestCase: XCTestCase {
    private var temporaryDirectories: [URL] = []
    private var defaultsSuites: [String] = []

    /// 登记一个临时目录（tearDown 时删）。
    func trackTemporaryDirectory(_ url: URL) {
        temporaryDirectories.append(url)
    }

    override func tearDown() {
        for url in temporaryDirectories { try? FileManager.default.removeItem(at: url) }
        temporaryDirectories.removeAll()
        for suite in defaultsSuites { UserDefaults().removePersistentDomain(forName: suite) }
        defaultsSuites.removeAll()
        super.tearDown()
    }

    /// 仓库根目录（Tests/AppWatchdogTests/TestSupport.swift 往上三级）。
    var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("appwatchdog-tests-\(UUID().uuidString)", isDirectory: true)
        temporaryDirectories.append(url)
        return url
    }

    func makeDefaults() -> UserDefaults {
        let suite = "AppWatchdog.tests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// 通用测试配置；默认取「恒定 3 秒宽限期、3 次 / 60 秒」（与既有实现同语义，便于对照）。
    func makeConfiguration(
        bundleIdentifier: String = "io.github.example.MyApp",
        executableName: String = "MyApp",
        applicationSupportSubdirectory: String? = "MyApp",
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
        tickInterval: TimeInterval = 1.0,
        relaunchGrace: TimeInterval = 3.0,
        backoffSequence: [TimeInterval] = [],
        crashWindow: TimeInterval = 60.0,
        maxAbnormalExits: Int = 3
    ) -> WatchdogConfiguration {
        WatchdogConfiguration(
            bundleIdentifier: bundleIdentifier,
            executableName: executableName,
            applicationSupportSubdirectory: applicationSupportSubdirectory,
            label: label,
            plistName: plistName,
            bundleProgramRelativePath: bundleProgramRelativePath,
            agentEnvironmentKey: agentEnvironmentKey,
            agentEnvironmentValue: agentEnvironmentValue,
            relaunchArgument: relaunchArgument,
            enabledDefaultsKey: enabledDefaultsKey,
            registeredFingerprintDefaultsKey: registeredFingerprintDefaultsKey,
            logCategory: logCategory,
            watchdogDirectoryName: watchdogDirectoryName,
            tickInterval: tickInterval,
            relaunchGrace: relaunchGrace,
            backoffSequence: backoffSequence,
            crashWindow: crashWindow,
            maxAbnormalExits: maxAbnormalExits
        )
    }

    func marker(pid: Int32 = 4242, startedAt: Double = 1_000, version: String = "1.2.3 (7)") -> WatchdogRunningMarker {
        WatchdogRunningMarker(pid: pid, startedAt: startedAt, version: version)
    }
}

/// 假的 LaunchAgent 服务：记录 register / unregister 调用，可设定状态与抛错。
final class FakeAgentService: WatchdogAgentService {
    var status: WatchdogServiceStatus
    var registerError: Error?
    var unregisterError: Error?
    private(set) var calls: [String] = []

    init(status: WatchdogServiceStatus = .notRegistered) {
        self.status = status
    }

    func register() throws {
        calls.append("register")
        if let registerError { throw registerError }
        status = .enabled
    }

    func unregister() throws {
        calls.append("unregister")
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }
}

/// 假 .app bundle：有 Info.plist、Contents/MacOS/<exe>、可选 Contents/Library/LaunchAgents/<plist>。
struct FakeAppBundle {
    let appURL: URL
    let executableURL: URL
    let bundle: Bundle

    init(
        appName: String = "MyApp",
        bundleIdentifier: String = "io.github.example.MyApp",
        shortVersion: String = "1.2.3",
        buildVersion: String = "7",
        executableName: String = "MyApp",
        watchdogPlistName: String? = "io.github.example.MyApp.watchdog.plist",
        executableContents: String = "#!/bin/sh\nexit 0\n"
    ) throws {
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("appwatchdog-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("\(appName).app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)

        let executableURL = macos.appendingPathComponent(executableName)
        try Data(executableContents.utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        let info: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": appName,
            "CFBundleExecutable": executableName,
            "CFBundleShortVersionString": shortVersion,
            "CFBundleVersion": buildVersion,
            "CFBundlePackageType": "APPL",
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contents.appendingPathComponent("Info.plist"))

        if let watchdogPlistName {
            let launchAgents = contents.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": (watchdogPlistName as NSString).deletingPathExtension,
                "BundleProgram": "Contents/MacOS/\(executableName)",
                "EnvironmentVariables": ["MYAPP_WATCHDOG_AGENT": "1"],
                "RunAtLoad": true,
                "KeepAlive": true,
                "ThrottleInterval": 10,
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Background",
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: launchAgents.appendingPathComponent(watchdogPlistName))
        }

        guard let bundle = Bundle(url: appURL) else {
            throw NSError(domain: "appwatchdog.tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open fake bundle"])
        }
        self.appURL = appURL
        self.executableURL = executableURL
        self.bundle = bundle
    }

    /// 包住 .app 的临时容器目录（测试结束时删它）。
    var containerURL: URL { appURL.deletingLastPathComponent() }
}

extension WatchdogTestCase {
    /// 创建假 .app bundle（并登记清理）。
    func makeFakeAppBundle(
        appName: String = "MyApp",
        bundleIdentifier: String = "io.github.example.MyApp",
        shortVersion: String = "1.2.3",
        buildVersion: String = "7",
        executableName: String = "MyApp",
        watchdogPlistName: String? = "io.github.example.MyApp.watchdog.plist",
        executableContents: String = "#!/bin/sh\nexit 0\n"
    ) throws -> FakeAppBundle {
        let fake = try FakeAppBundle(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            shortVersion: shortVersion,
            buildVersion: buildVersion,
            executableName: executableName,
            watchdogPlistName: watchdogPlistName,
            executableContents: executableContents
        )
        trackTemporaryDirectory(fake.containerURL)
        return fake
    }
}
