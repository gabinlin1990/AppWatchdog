import Foundation
#if canImport(ServiceManagement)
import ServiceManagement
#endif

/// `SMAppService` 的状态（去掉系统枚举后便于测试 / 映射）。
public enum WatchdogServiceStatus: Equatable, Sendable {
    case enabled
    case notRegistered
    case notFound
    /// 用户在「系统设置 → 通用 → 登录项与扩展」里关掉了后台运行。
    case requiresApproval
    case unknown
}

/// 一次「确保已登记」的结果。
public enum WatchdogRegistrationOutcome: Equatable, Sendable {
    /// 本次刚登记（或先注销再登记）。
    case registered
    /// 已登记且指纹一致，未重复登记。
    case alreadyRegistered
    case requiresApproval
    /// 当前不是「带 LaunchAgents plist 的 .app」→ 不支持登记（所有系统调用跳过）。
    case unsupported
    case failed(String)
}

/// LaunchAgent 登记用的系统服务抽象（生产 = `SMAppService.agent(plistName:)`；测试 = 假实现）。
public protocol WatchdogAgentService: AnyObject {
    var status: WatchdogServiceStatus { get }
    func register() throws
    func unregister() throws
}

#if canImport(ServiceManagement)
/// 真实的 `SMAppService.agent` 封装。
public final class SMAppServiceAgentService: WatchdogAgentService {
    private let service: SMAppService

    public init(plistName: String) {
        self.service = SMAppService.agent(plistName: plistName)
    }

    public var status: WatchdogServiceStatus {
        switch service.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        case .requiresApproval: return .requiresApproval
        @unknown default: return .unknown
        }
    }

    public func register() throws {
        try service.register()
    }

    public func unregister() throws {
        try service.unregister()
    }
}
#endif

/// `SMAppService.agent` 封装：bundle 内 LaunchAgent 的登记 / 注销 / 指纹变化重登记。
///
/// Apple 文档：app 更新了 plist 或可执行文件后必须重新登记（建议先注销再登记），否则 agent 可能不再启动 →
/// 这里按 `configuration.registeredFingerprintDefaultsKey` 记的登记指纹判断（版本 + 可执行文件大小 / 修改时间），
/// 指纹变了就 `unregister → register`（也覆盖本地重新构建同版本二进制的情况）。
///
/// `isSupported`：只有「打包成 .app 且 bundle 内有 `Contents/Library/LaunchAgents/<plistName>`」才可能登记
/// （`SMAppService.agent` 硬性要求；测试 runner / 裸可执行文件 → false，所有系统调用跳过）。
/// store / 沙盒变体不打包这份 plist（且宿主不调用本包）→ 同样落到 unsupported。
public struct WatchdogAgentRegistration {
    public let configuration: WatchdogConfiguration
    public let defaults: UserDefaults
    public let bundleURL: URL
    public let fileManager: FileManager
    private let serviceFactory: (String) -> WatchdogAgentService

    public init(
        configuration: WatchdogConfiguration,
        defaults: UserDefaults = .standard,
        bundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default,
        serviceFactory: ((String) -> WatchdogAgentService)? = nil
    ) {
        self.configuration = configuration
        self.defaults = defaults
        self.bundleURL = bundleURL
        self.fileManager = fileManager
        self.serviceFactory = serviceFactory ?? Self.systemServiceFactory
    }

    /// 默认服务工厂：`SMAppService.agent(plistName:)`。
    public static func systemServiceFactory(plistName: String) -> WatchdogAgentService {
        #if canImport(ServiceManagement)
        return SMAppServiceAgentService(plistName: plistName)
        #else
        return UnsupportedAgentService()
        #endif
    }

    /// 只有打包成 .app 且 bundle 内有 LaunchAgent plist 才可能登记。
    public var isSupported: Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        return fileManager.fileExists(
            atPath: bundleURL.appendingPathComponent(configuration.plistRelativePathInBundle).path
        )
    }

    /// 记录在偏好里的登记指纹（上次成功登记时写下的；没有记录 = nil）。
    public var recordedFingerprint: String? {
        defaults.string(forKey: configuration.registeredFingerprintDefaultsKey)
    }

    /// 确保 agent 已按当前指纹登记；已登记且指纹一致 → 不重复登记（`.alreadyRegistered`）。
    public func ensureRegistered(fingerprint: String) -> WatchdogRegistrationOutcome {
        guard isSupported else { return .unsupported }
        let service = serviceFactory(configuration.plistName)
        switch service.status {
        case .enabled:
            if recordedFingerprint == fingerprint { return .alreadyRegistered }
            // 更新替换 / 重新构建后 bundle 内 plist 或可执行文件变了：先注销再重新登记，否则 launchd 可能还指着旧二进制。
            try? service.unregister()
            return register(service, fingerprint: fingerprint)
        case .notRegistered, .notFound:
            return register(service, fingerprint: fingerprint)
        case .requiresApproval, .unknown:
            return .requiresApproval
        }
    }

    /// 注销 agent（正在运行会被系统停掉）；不抛错。同时清掉记录的登记指纹。
    public func unregisterQuietly() {
        guard isSupported else { return }
        let service = serviceFactory(configuration.plistName)
        if service.status != .notRegistered {
            try? service.unregister()
        }
        defaults.removeObject(forKey: configuration.registeredFingerprintDefaultsKey)
    }

    private func register(_ service: WatchdogAgentService, fingerprint: String) -> WatchdogRegistrationOutcome {
        do {
            try service.register()
            defaults.set(fingerprint, forKey: configuration.registeredFingerprintDefaultsKey)
            return .registered
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// 无 ServiceManagement 时的占位（永远不会被真正调用，因为 `isSupported` 依赖 bundle plist，正常 host 都有该框架）。
final class UnsupportedAgentService: WatchdogAgentService {
    var status: WatchdogServiceStatus { .unknown }
    func register() throws {}
    func unregister() throws {}
}
