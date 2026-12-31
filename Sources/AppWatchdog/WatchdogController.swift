import Foundation
import Combine
import os

/// 主进程侧的进程守护接线（宿主 app 生命周期调用；默认开启，设置里可关）。
///
/// 生命周期（详见 README / docs/INTEGRATION.md）：
/// - **启动**（`applicationDidFinishLaunching`）：开关开 → 写 running 标记（`running.json`，pid / startedAt / version）、
///   手动启动时清零崩溃计数与暂停状态、按登记指纹登记 / 刷新 LaunchAgent（`SMAppService.agent`）。
///   开关关 → 注销 agent、删自己的标记、清状态。
/// - **正常退出**（`applicationWillTerminate` + `atexit` 兜底）：删自己的 running 标记（守护看到没有标记 =
///   正常退出，不拉起）；清状态；注销 agent。更新替换时新版可能已经在跑（标记里是另一个主进程的 pid 且那个进程在跑）
///   → 不注销（交给新版），标记按 pid 只删自己的。
/// - **设置开关**（`setEnabled`）：即时写偏好 + 登记 / 注销 + 写 / 删标记。
/// - **异常退出**（崩溃 / `kill -9`）：上面两条都不执行 → 标记残留 → 守护（`WatchdogAgent`）宽限期后冷启动主进程。
///
/// 判定与文件 IO 在 `WatchdogPolicy` / `WatchdogStore`；本类不含任何文案（状态枚举交给宿主映射本地化文案）。
@MainActor
public final class WatchdogController: ObservableObject {
    /// 守护状态（宿主映射成自己的文案；包内不硬编码）。
    public enum Status: Equatable, Sendable {
        /// 当前构建不支持（非 .app / bundle 内无 LaunchAgent plist / store 变体不打包）。
        case unsupported
        /// 设置里关了。
        case disabled
        /// 已登记并运行中。
        case enabled
        /// 用户在系统设置 → 通用 → 登录项与扩展 里关了后台运行。
        case requiresApproval
        /// 已打开但还没登记（极少见：登记前 / 失败后）。
        case notRegistered
        case failed(String)
    }

    public let configuration: WatchdogConfiguration
    public let directory: URL

    private let defaults: UserDefaults
    private let bundle: Bundle
    private let arguments: [String]
    private let installsAtexitHandler: Bool
    private let probe: WatchdogProcessProbing
    private let registration: WatchdogAgentRegistration

    /// 设置开关当前值（默认开：缺键按开）。
    @Published public private(set) var enabled: Bool
    @Published public private(set) var status: Status
    /// 上次会话因连续异常退出被暂停恢复；**本次是手动启动** → 已清零并重新启用（宿主设置页可给一句说明）。
    @Published public private(set) var pausedRecoveredAtLaunch = false

    public var isSupported: Bool { registration.isSupported }

    public init(
        configuration: WatchdogConfiguration,
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        bundleURL: URL? = nil,
        arguments: [String] = CommandLine.arguments,
        installsAtexitHandler: Bool = true,
        probe: WatchdogProcessProbing = .live,
        registration: WatchdogAgentRegistration? = nil
    ) {
        let resolvedDirectory = directory ?? WatchdogStore.defaultDirectory(configuration: configuration)
        let resolvedBundleURL = bundleURL ?? bundle.bundleURL
        let resolvedRegistration = registration ?? WatchdogAgentRegistration(
            configuration: configuration,
            defaults: defaults,
            bundleURL: resolvedBundleURL
        )
        self.configuration = configuration
        self.directory = resolvedDirectory
        self.defaults = defaults
        self.bundle = bundle
        self.arguments = arguments
        self.installsAtexitHandler = installsAtexitHandler
        self.probe = probe
        self.registration = resolvedRegistration
        let initialEnabled = WatchdogPreferences.isEnabled(configuration: configuration, defaults: defaults)
        self.enabled = initialEnabled
        if resolvedRegistration.isSupported {
            self.status = initialEnabled ? .notRegistered : .disabled
        } else {
            self.status = .unsupported
        }
    }

    // MARK: - 生命周期

    /// 启动完成（宿主 `applicationDidFinishLaunching`）。
    public func applicationDidFinishLaunching() {
        enabled = WatchdogPreferences.isEnabled(configuration: configuration, defaults: defaults)
        guard registration.isSupported else {
            status = .unsupported
            return
        }
        guard enabled else {
            // 关着：确保没有残留（上次开着时的 agent / 标记 / 计数）。
            registration.unregisterQuietly()
            WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
            WatchdogStore.clearState(in: directory)
            status = .disabled
            return
        }
        // 是不是守护拉起的：带 relaunchArgument = 保留崩溃计数（否则崩溃循环保护失效）；
        // 手动启动（Finder / open / 命令行）= 清零计数与暂停状态。
        if !arguments.contains(configuration.relaunchArgument) {
            let previous = WatchdogStore.readState(in: directory)
            pausedRecoveredAtLaunch = previous.paused
            WatchdogStore.clearState(in: directory)
        }
        installAtexitHandlerIfNeeded()
        do {
            try WatchdogStore.writeMarker(
                pid: getpid(),
                startedAt: Date().timeIntervalSince1970,
                version: Self.bundleVersion(bundle: bundle),
                in: directory
            )
        } catch {
            Self.logger(configuration: configuration)
                .error("watchdog: 写 running 标记失败：\(error.localizedDescription, privacy: .public)")
        }
        refreshRegistrationStatus()
    }

    /// 正常退出（宿主 `applicationWillTerminate`）。异常退出（崩溃 / kill -9）走不到这里 → 标记残留 → 被拉起。
    public func applicationWillTerminate() {
        guard enabled, registration.isSupported else { return }
        // 只删自己的标记：更新替换时新版可能已经把自己的 pid 写进同一个标记文件。
        WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
        // 正常退出清掉崩溃计数 / 暂停状态（上次异常退出已经是过去式；下次启动从头算）。
        WatchdogStore.clearState(in: directory)
        // 更新替换：新版已经在跑并接管了 agent → 旧版退出别注销掉它。
        // 判据 = 标记文件里是**另一个**主进程的 pid（新版启动时会把它的 pid 写进同一个标记文件）且那个进程确实在跑
        //（同可执行路径校验）。不能直接扫「同路径的别的进程」——守护（agent）本身就是同路径的进程，会被误当成新版。
        let remaining = WatchdogStore.readMarker(in: directory)
        if WatchdogPolicy.isHandoffToAnotherInstance(ownPid: getpid(), marker: remaining) {
            let selfPath = probe.executablePath(getpid()) ?? ""
            if !selfPath.isEmpty, probe.isRunning(selfPath, getpid(), remaining?.pid) {
                return
            }
        }
        registration.unregisterQuietly()
    }

    // MARK: - 设置开关

    /// 设置页开关切换（写偏好 + 即时登记 / 注销）。
    public func setEnabled(_ newValue: Bool) {
        guard newValue != enabled else { return }
        enabled = newValue
        WatchdogPreferences.setEnabled(newValue, configuration: configuration, defaults: defaults)
        guard registration.isSupported else {
            status = .unsupported
            return
        }
        if newValue {
            pausedRecoveredAtLaunch = false
            installAtexitHandlerIfNeeded()
            do {
                try WatchdogStore.writeMarker(
                    pid: getpid(),
                    startedAt: Date().timeIntervalSince1970,
                    version: Self.bundleVersion(bundle: bundle),
                    in: directory
                )
            } catch {
                Self.logger(configuration: configuration)
                    .error("watchdog: 写 running 标记失败：\(error.localizedDescription, privacy: .public)")
            }
        } else {
            registration.unregisterQuietly()
            WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
            WatchdogStore.clearState(in: directory)
            pausedRecoveredAtLaunch = false
        }
        refreshRegistrationStatus()
    }

    /// 按当前开关与登记状态刷新 `status`（登记 / 指纹变化时重新登记）。
    public func refreshRegistrationStatus() {
        guard registration.isSupported else {
            status = .unsupported
            return
        }
        guard enabled else {
            status = .disabled
            return
        }
        switch registration.ensureRegistered(fingerprint: Self.registrationFingerprint(bundle: bundle)) {
        case .registered, .alreadyRegistered:
            status = .enabled
        case .requiresApproval:
            status = .requiresApproval
        case .unsupported:
            status = .unsupported
        case .failed(let message):
            status = .failed(message)
        }
    }

    // MARK: - 版本 / 指纹

    public static func bundleVersion(bundle: Bundle = .main) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (\(build))"
    }

    /// 登记指纹：bundle 版本 + 主可执行文件大小 + 修改时间（秒）。
    /// 更新替换（版本变）或本地重新构建（版本没变但二进制变了）都会让指纹变 → LaunchAgent 重新登记。
    public static func registrationFingerprint(bundle: Bundle = .main) -> String {
        let executable = bundle.executableURL
        let attributes = executable.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modified = Int((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\(bundleVersion(bundle: bundle))|\(size)|\(modified)"
    }

    // MARK: - 日志

    static func logger(configuration: WatchdogConfiguration) -> Logger {
        Logger(subsystem: configuration.bundleIdentifier, category: configuration.logCategory)
    }

    // MARK: - atexit 兜底

    /// `atexit` 只接受无捕获的 C 函数指针：清理需要的信息放文件级全局（只在主线程启动时写一次）。
    private func installAtexitHandlerIfNeeded() {
        guard installsAtexitHandler, watchdogAtexitDirectoryPath == nil else { return }
        watchdogAtexitDirectoryPath = directory.path
        watchdogAtexitOwnPid = getpid()
        atexit(watchdogAtexitCleanup)
    }
}

/// `atexit` 回调：删自己的 running 标记（覆盖不走 `applicationWillTerminate` 的裸 `exit(0)` 退出路径，
/// 例如更新器在 AppTranslocation 只读副本里退出——不删标记的话守护会误判为异常退出）。
private nonisolated(unsafe) var watchdogAtexitDirectoryPath: String?
private nonisolated(unsafe) var watchdogAtexitOwnPid: Int32 = 0

private func watchdogAtexitCleanup() {
    guard let path = watchdogAtexitDirectoryPath else { return }
    WatchdogStore.removeMarkerIfOwned(by: watchdogAtexitOwnPid, in: URL(fileURLWithPath: path, isDirectory: true))
}
