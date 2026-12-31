import Foundation
import Darwin

/// 可注入的进程探测（守护循环 / 主进程退出的更新交接判断都走它，测试里换成假实现）。
public struct WatchdogProcessProbing {
    /// 进程可执行文件真实路径（`proc_pidpath`）。
    public var executablePath: (Int32) -> String?
    /// 是否有另一个「同可执行路径」的进程在跑（排除 `excludedPid` = 自己；`hintPid` = 优先确认的那个 pid）。
    public var isRunning: (String, Int32, Int32?) -> Bool
    /// 进程是否还活着（`kill(pid, 0)`）。
    public var isAlive: (Int32) -> Bool

    public init(
        executablePath: @escaping (Int32) -> String?,
        isRunning: @escaping (String, Int32, Int32?) -> Bool,
        isAlive: @escaping (Int32) -> Bool
    ) {
        self.executablePath = executablePath
        self.isRunning = isRunning
        self.isAlive = isAlive
    }

    /// 真实的 libproc / kill 实现。
    public static let live = WatchdogProcessProbing(
        executablePath: { WatchdogProcessProbe.executablePath(of: $0) },
        isRunning: { path, excludedPid, hintPid in
            WatchdogProcessProbe.isRunning(executablePath: path, excluding: excludedPid, hintPid: hintPid)
        },
        isAlive: { WatchdogProcessProbe.isAlive(pid: $0) }
    )
}

/// 进程探测（libproc）：查可执行路径、找同可执行路径的主进程、判断 pid 是否存活。
public enum WatchdogProcessProbe {
    /// `proc_pidpath`：进程可执行文件的真实路径（失败返回 nil）。
    public static func executablePath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 是否有另一个「同可执行路径」的进程在跑（= 主进程自己的另一个实例）。
    /// 守护与主进程是同一个二进制、同一个路径 → 必须排除自己（`excludedPid`）；
    /// 调用方要判「另一个**主进程**」时用 `hintPid`（running 标记里的主进程 pid，先查那一个）——
    /// 见 `WatchdogController.applicationWillTerminate` 的更新交接判断。
    /// `hintPid` 让绝大多数跳只做 1 次 `proc_pidpath` 就能确认，避免每秒扫全进程表。
    public static func isRunning(executablePath: String, excluding excludedPid: Int32, hintPid: Int32? = nil) -> Bool {
        guard !executablePath.isEmpty else { return false }
        if let hintPid, hintPid > 0, hintPid != excludedPid, Self.executablePath(of: hintPid) == executablePath {
            return true
        }
        var capacity = 1024
        while capacity <= 65_536 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let returned = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return false }
            for pid in pids where pid > 0 && pid != excludedPid {
                if Self.executablePath(of: pid) == executablePath { return true }
            }
            // 返回值等于缓冲容量 → 可能被截断，翻倍重扫。
            if returned < capacity { return false }
            capacity *= 2
        }
        return false
    }

    /// 进程是否还活着（`kill(pid, 0)`：0 或 EPERM = 活着；ESRCH = 不在）。
    public static func isAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
