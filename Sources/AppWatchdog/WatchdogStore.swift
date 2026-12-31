import Foundation

/// running 标记 / 状态文件的读写（容错：坏文件当不存在 / 默认状态）。
///
/// 默认目录（非沙盒）：`~/Library/Application Support/<applicationSupportSubdirectory>/<watchdogDirectoryName>/`
///   - `running.json`：running 标记（主进程在跑 / 上次异常退出）
///   - `state.json`：崩溃计数与暂停状态（守护写；主进程手动启动时清除）
///
/// 两个文件都是 0600、目录 0700、原子写；JSON 字段名是跨版本 / 跨进程约定（不要改名）。
public enum WatchdogStore {
    public static let directoryName = WatchdogConfiguration.defaultWatchdogDirectoryName
    public static let runningMarkerFileName = "running.json"
    public static let stateFileName = "state.json"

    /// 默认目录：`~/Library/Application Support/<applicationSupportSubdirectory>/watchdog/`。
    public static func defaultDirectory(
        configuration: WatchdogConfiguration,
        applicationSupportDirectory: URL? = nil
    ) -> URL {
        let support = applicationSupportDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(configuration.applicationSupportSubdirectory, isDirectory: true)
            .appendingPathComponent(configuration.watchdogDirectoryName, isDirectory: true)
    }

    public static func runningMarkerURL(in directory: URL) -> URL {
        directory.appendingPathComponent(runningMarkerFileName)
    }

    public static func stateURL(in directory: URL) -> URL {
        directory.appendingPathComponent(stateFileName)
    }

    // MARK: - running 标记

    public static func readMarker(in directory: URL, fileManager: FileManager = .default) -> WatchdogRunningMarker? {
        let url = runningMarkerURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let marker = try? JSONDecoder().decode(WatchdogRunningMarker.self, from: data),
              marker.pid > 0 else { return nil }
        return marker
    }

    @discardableResult
    public static func writeMarker(
        pid: Int32,
        startedAt: Double,
        version: String,
        in directory: URL,
        fileManager: FileManager = .default
    ) throws -> WatchdogRunningMarker {
        let marker = WatchdogRunningMarker(pid: pid, startedAt: startedAt, version: version)
        try ensureDirectory(directory, fileManager: fileManager)
        let data = try JSONEncoder().encode(marker)
        try writePrivate(data, to: runningMarkerURL(in: directory))
        return marker
    }

    /// 只有标记里的 pid 是自己才删（更新替换时新版可能已经改写标记，旧版退出不能删新版的）。返回是否删掉。
    @discardableResult
    public static func removeMarkerIfOwned(
        by pid: Int32,
        in directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let marker = readMarker(in: directory, fileManager: fileManager), marker.pid == pid else { return false }
        return (try? fileManager.removeItem(at: runningMarkerURL(in: directory))) != nil
    }

    /// 只有标记的 owner pid 已经不在运行才删（安装脚本用：旧进程被 SIGTERM 结束、走不到正常退出清理，
    /// 残留标记会让守护误判异常退出并在安装半途中拉起 app）。`state.json` 一律不碰。
    @discardableResult
    public static func removeMarkerIfStale(
        in directory: URL,
        isProcessAlive: (Int32) -> Bool = WatchdogProcessProbe.isAlive(pid:),
        fileManager: FileManager = .default
    ) -> Bool {
        guard let marker = readMarker(in: directory, fileManager: fileManager) else { return false }
        guard !isProcessAlive(marker.pid) else { return false }
        return (try? fileManager.removeItem(at: runningMarkerURL(in: directory))) != nil
    }

    public static func removeMarker(in directory: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: runningMarkerURL(in: directory))
    }

    // MARK: - 状态（崩溃计数 / 暂停）

    public static func readState(in directory: URL, fileManager: FileManager = .default) -> WatchdogState {
        let url = stateURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(WatchdogState.self, from: data) else {
            return WatchdogState()
        }
        return state
    }

    public static func writeState(_ state: WatchdogState, in directory: URL, fileManager: FileManager = .default) throws {
        try ensureDirectory(directory, fileManager: fileManager)
        let data = try JSONEncoder().encode(state)
        try writePrivate(data, to: stateURL(in: directory))
    }

    /// 手动启动主进程 / 关闭守护 / 正常退出时清零（删掉文件，下次读回默认状态）。
    public static func clearState(in directory: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: stateURL(in: directory))
    }

    // MARK: - 私有

    static func ensureDirectory(_ directory: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
