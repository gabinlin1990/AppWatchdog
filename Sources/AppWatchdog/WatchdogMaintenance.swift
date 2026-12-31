import Foundation
import Darwin

/// 一条要执行的系统命令（可注入的 runner 让维护逻辑能脱离真实系统单测）。
public struct WatchdogCommand: Equatable, Sendable {
    public var executablePath: String
    public var arguments: [String]

    public init(executablePath: String, arguments: [String]) {
        self.executablePath = executablePath
        self.arguments = arguments
    }

    /// 命令行展示（诊断 / 日志用；不含需要转义的参数）。
    public var commandLine: String {
        ([executablePath] + arguments).joined(separator: " ")
    }
}

/// 命令执行器：默认走 `Process`（不经过 shell）；测试注入假实现记录调用。
public struct WatchdogCommandRunner {
    public var run: (WatchdogCommand) -> Int32

    public init(run: @escaping (WatchdogCommand) -> Int32) {
        self.run = run
    }

    /// 真实执行：`Process` 直接传参数数组，stdin / stdout / stderr 接 null 设备；启动失败返回 -1。
    public static let live = WatchdogCommandRunner { command in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executablePath)
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// 一次维护操作的结果（诊断 / 日志用）。
public struct WatchdogMaintenanceReport: Equatable, Sendable {
    /// 目标 app 的 bundle id（入参或从 app 的 Info.plist 读出来）。
    public var bundleIdentifier: String?
    /// 实际使用的 LaunchAgent label。
    public var label: String?
    /// 目标 app bundle 里是否存在守护 LaunchAgent plist。
    public var appHasWatchdogPlist: Bool
    /// 执行的 bootout 命令（没有任何身份信息 / 推不出 label 时为 nil = 没执行）。
    public var bootoutCommand: WatchdogCommand?
    /// bootout 退出码（nil = 没执行；非 0 = 没登记 / 已停 / 失败，best-effort 不抛错）。
    public var bootoutExitCode: Int32?
    /// 已删掉的 `running.json` 路径（owner pid 匹配 `runningPID` 或 owner 已死）。
    public var removedMarkerPaths: [String]
    /// 找到但没删的 `running.json` 路径（owner 还活着且不是 `runningPID`，或标记不可读）。
    public var keptMarkerPaths: [String]

    public init(
        bundleIdentifier: String? = nil,
        label: String? = nil,
        appHasWatchdogPlist: Bool = false,
        bootoutCommand: WatchdogCommand? = nil,
        bootoutExitCode: Int32? = nil,
        removedMarkerPaths: [String] = [],
        keptMarkerPaths: [String] = []
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.label = label
        self.appHasWatchdogPlist = appHasWatchdogPlist
        self.bootoutCommand = bootoutCommand
        self.bootoutExitCode = bootoutExitCode
        self.removedMarkerPaths = removedMarkerPaths
        self.keptMarkerPaths = keptMarkerPaths
    }
}

/// 更新替换 / 安装辅助（供 AppUpdater、安装器、别的工具调用）：纯 Foundation + Darwin，不依赖 AppUpdater。
///
/// **更新替换前**调用 `prepareForReplacement(...)`：
/// 1. best-effort 执行 `launchctl bootout gui/<uid>/<label>` 停掉旧守护（label 默认 `<bundleIdentifier>.watchdog`，
///    目标 app bundle 里有 LaunchAgent plist 时以 plist 的 `Label` 为准；失败 / 没登记**不抛错**，只记退出码）；
/// 2. 清理旧主进程的 `running.json`（只删 owner pid 匹配 `runningPID` 或 owner 已死的标记；`state.json` 一律不碰）——
///    停掉旧进程后残留的标记会让新守护误判「异常退出」并在替换半途中拉起旧 app。
///
/// 替换完成后由**新 app 自己启动**（`WatchdogController.applicationDidFinishLaunching`）按登记指纹
/// `unregister → register` 重新登记 LaunchAgent；本维护 API 不写标记、不登记。
/// `install.sh`（shell 安装脚本）仍按 shell 约定 `launchctl bootout` + 清 `running.json`（与本 API 同一语义）。
///
/// 目录约定（默认 `WatchdogConfiguration`）：`~/Library/Application Support/<subdirectory>/watchdog/running.json`，
/// `subdirectory` 默认 = bundle id；想沿用以可执行文件名 / 应用名命名的既有目录时传 `applicationSupportSubdirectory`，
/// 或不传时按 `[bundleIdentifier, CFBundleExecutable, CFBundleName, <app 文件名>]` 候选自动找。
public enum WatchdogMaintenance {
    public static let launchctlPath = "/bin/launchctl"

    // MARK: - 更新替换前

    /// 更新替换前调用：best-effort 停掉旧守护 + 清理旧主进程的 `running.json` 标记（`state.json` 不碰）。
    ///
    /// - Parameters:
    ///   - appURL: 目标 app bundle（如 `/Applications/MyApp.app`）；可用它读 `Info.plist` 的 bundle id / 可执行名，
    ///     以及 bundle 内 LaunchAgent plist 的 `Label`。
    ///   - bundleIdentifier: 直接给 bundle id（与 `appURL` 至少给一个）。
    ///   - applicationSupportSubdirectory: `~/Library/Application Support/` 下的应用数据目录名；
    ///     不传 = 先试 bundle id，再按可执行名 / 应用名候选自动找。
    ///   - runningPID: 旧主进程 pid（可选）；标记里 pid 等于它时**即使进程还活着**也删。
    ///   - label: 直接指定 LaunchAgent label；不传 = bundle 内 plist 的 `Label`，再退到 `<bundleIdentifier>.watchdog`。
    ///   - uid: 登录用户 uid（默认 `getuid()`）→ `gui/<uid>/<label>`。
    ///   - commandRunner / isProcessAlive / applicationSupportDirectory / fileManager: 测试注入点。
    @discardableResult
    public static func prepareForReplacement(
        appAt appURL: URL? = nil,
        bundleIdentifier: String? = nil,
        applicationSupportSubdirectory: String? = nil,
        runningPID: Int32? = nil,
        label: String? = nil,
        uid: uid_t = getuid(),
        commandRunner: WatchdogCommandRunner = .live,
        isProcessAlive: @escaping (Int32) -> Bool = WatchdogProcessProbe.isAlive(pid:),
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> WatchdogMaintenanceReport {
        let resolvedBundleIdentifier = bundleIdentifier ?? appURL.flatMap {
            infoPlist(appAt: $0, fileManager: fileManager)?["CFBundleIdentifier"] as? String
        }
        let hasPlist = appURL.map {
            hasWatchdog(appAt: $0, bundleIdentifier: resolvedBundleIdentifier, fileManager: fileManager)
        } ?? false
        let resolvedLabel = label ?? watchdogLabel(
            appAt: appURL,
            bundleIdentifier: resolvedBundleIdentifier,
            fileManager: fileManager
        )

        var report = WatchdogMaintenanceReport(
            bundleIdentifier: resolvedBundleIdentifier,
            label: resolvedLabel,
            appHasWatchdogPlist: hasPlist
        )

        // ① best-effort 停掉旧守护（没登记 / 已停 / launchctl 失败都不抛错，只记退出码）。
        if let resolvedLabel {
            let command = bootoutCommand(label: resolvedLabel, uid: uid)
            report.bootoutCommand = command
            report.bootoutExitCode = commandRunner.run(command)
        }

        // ② 清理旧主进程的 running 标记（state.json 一律不碰）。
        let cleanup = clearRunningMarker(
            appAt: appURL,
            bundleIdentifier: resolvedBundleIdentifier,
            applicationSupportSubdirectory: applicationSupportSubdirectory,
            runningPID: runningPID,
            isProcessAlive: isProcessAlive,
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager
        )
        report.removedMarkerPaths = cleanup.removed
        report.keptMarkerPaths = cleanup.kept
        return report
    }

    // MARK: - 单独步骤

    /// `launchctl bootout gui/<uid>/<label>` 命令。
    public static func bootoutCommand(label: String, uid: uid_t = getuid()) -> WatchdogCommand {
        WatchdogCommand(executablePath: launchctlPath, arguments: ["bootout", "gui/\(uid)/\(label)"])
    }

    /// 只清 `running.json` 标记（不 bootout、不碰 `state.json`）：owner pid 匹配 `runningPID` 或 owner 已死才删。
    /// 返回（已删路径，未删路径；未删原因 = owner 还活着且不是 `runningPID`，或标记不可读）。
    public static func clearRunningMarker(
        appAt appURL: URL? = nil,
        bundleIdentifier: String? = nil,
        applicationSupportSubdirectory: String? = nil,
        runningPID: Int32? = nil,
        isProcessAlive: (Int32) -> Bool = WatchdogProcessProbe.isAlive(pid:),
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> (removed: [String], kept: [String]) {
        let resolvedBundleIdentifier = bundleIdentifier ?? appURL.flatMap {
            infoPlist(appAt: $0, fileManager: fileManager)?["CFBundleIdentifier"] as? String
        }
        let directories = candidateWatchdogDirectories(
            appAt: appURL,
            bundleIdentifier: resolvedBundleIdentifier,
            applicationSupportSubdirectory: applicationSupportSubdirectory,
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager
        )
        var removed: [String] = []
        var kept: [String] = []
        for directory in directories {
            let markerURL = WatchdogStore.runningMarkerURL(in: directory)
            guard fileManager.fileExists(atPath: markerURL.path) else { continue }
            guard let marker = WatchdogStore.readMarker(in: directory, fileManager: fileManager) else {
                // 文件在但读不出有效 pid（坏 JSON / 没 pid）：不动（守护也把它当「没有标记」）。
                kept.append(markerURL.path)
                continue
            }
            let matchesRunningPID: Bool = {
                guard let runningPID, runningPID > 0 else { return false }
                return marker.pid == runningPID
            }()
            if matchesRunningPID || !isProcessAlive(marker.pid) {
                if (try? fileManager.removeItem(at: markerURL)) != nil {
                    removed.append(markerURL.path)
                } else {
                    kept.append(markerURL.path)
                }
            } else {
                kept.append(markerURL.path)
            }
        }
        return (removed, kept)
    }

    // MARK: - 目标 app 识别

    /// 目标 app bundle 里是否有守护 LaunchAgent plist
    /// （`Contents/Library/LaunchAgents/<label>.plist`，`label` 默认 `<bundleIdentifier>.watchdog`）。
    public static func hasWatchdog(
        appAt appURL: URL,
        bundleIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        watchdogPlistURL(appAt: appURL, bundleIdentifier: bundleIdentifier, fileManager: fileManager) != nil
    }

    /// 目标 app bundle 内的守护 LaunchAgent plist URL（先找 `<bundleIdentifier>.watchdog.plist`，再找任意 `*.watchdog.plist`）。
    public static func watchdogPlistURL(
        appAt appURL: URL,
        bundleIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        let launchAgents = appURL.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        if let bundleIdentifier {
            let exact = launchAgents.appendingPathComponent(
                WatchdogConfiguration.defaultLabel(bundleIdentifier: bundleIdentifier) + ".plist"
            )
            if fileManager.fileExists(atPath: exact.path) { return exact }
        }
        guard let entries = try? fileManager.contentsOfDirectory(at: launchAgents, includingPropertiesForKeys: nil) else {
            return nil
        }
        return entries
            .filter { $0.lastPathComponent.hasSuffix(".watchdog.plist") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
    }

    /// 目标的 LaunchAgent label：bundle 内 plist 的 `Label` → 否则 `<bundleIdentifier>.watchdog`；
    /// 既没有 plist 也没有 bundle id → nil。
    public static func watchdogLabel(
        appAt appURL: URL?,
        bundleIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        let resolvedBundleIdentifier = bundleIdentifier ?? appURL.flatMap {
            infoPlist(appAt: $0, fileManager: fileManager)?["CFBundleIdentifier"] as? String
        }
        if let appURL,
           let plistURL = watchdogPlistURL(appAt: appURL, bundleIdentifier: resolvedBundleIdentifier, fileManager: fileManager),
           let data = try? Data(contentsOf: plistURL),
           let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
           let label = plist["Label"] as? String,
           !label.isEmpty {
            return label
        }
        guard let resolvedBundleIdentifier, !resolvedBundleIdentifier.isEmpty else { return nil }
        return WatchdogConfiguration.defaultLabel(bundleIdentifier: resolvedBundleIdentifier)
    }

    /// 可能存放该 app 守护数据的目录（按顺序、去重）：`~/Library/Application Support/<subdir>/<watchdogDirectoryName>/`。
    ///
    /// - 传了 `applicationSupportSubdirectory` → 只用它（精确匹配宿主配置）。
    /// - 否则候选 = `[bundleIdentifier, CFBundleExecutable, CFBundleName, <app 文件名>]`（非空 / 去重）。
    public static func candidateWatchdogDirectories(
        appAt appURL: URL? = nil,
        bundleIdentifier: String? = nil,
        applicationSupportSubdirectory: String? = nil,
        watchdogDirectoryName: String = WatchdogConfiguration.defaultWatchdogDirectoryName,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> [URL] {
        let support = applicationSupportDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        if let applicationSupportSubdirectory, !applicationSupportSubdirectory.isEmpty {
            return [support
                .appendingPathComponent(applicationSupportSubdirectory, isDirectory: true)
                .appendingPathComponent(watchdogDirectoryName, isDirectory: true)]
        }

        let info = appURL.flatMap { infoPlist(appAt: $0, fileManager: fileManager) }
        var names: [String] = []
        func add(_ name: String?) {
            guard let name, !name.isEmpty, !names.contains(name) else { return }
            names.append(name)
        }
        add(bundleIdentifier)
        add(info?["CFBundleIdentifier"] as? String)
        add(info?["CFBundleExecutable"] as? String)
        add(info?["CFBundleName"] as? String)
        add(appURL?.deletingPathExtension().lastPathComponent)

        return names.map { name in
            support
                .appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent(watchdogDirectoryName, isDirectory: true)
        }
    }

    // MARK: - 私有

    static func infoPlist(appAt appURL: URL, fileManager: FileManager = .default) -> [String: Any]? {
        let url = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        return plist as? [String: Any]
    }
}
