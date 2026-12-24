import Darwin
import Foundation

/// Looks up running processes by their executable's path or their parent.
public enum RunningProcesses {
    /// A process and when it started, which tells it from a later one given the same ID.
    struct Identity: Hashable, Sendable {
        let pid: pid_t
        let startedAt: Double
        init?(_ pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            self.pid = pid
            startedAt = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        }
        var isRunning: Bool { Identity(pid) == self }
    }

    /// The process's children, their children, and so on. Some lead process groups of their own, as SwiftPM's git does.
    static func descendants(of pid: pid_t) -> [Identity] {
        var found: [Identity] = []
        var seen: Set<pid_t> = [pid]
        var parents = [pid]
        while let parent = parents.popLast() {
            var children = [pid_t](repeating: 0, count: 1024)
            let count = children.withUnsafeMutableBytes {
                proc_listchildpids(parent, $0.baseAddress, Int32($0.count))
            }
            for child in children.prefix(Int(max(count, 0))) where child > 0 && seen.insert(child).inserted {
                if let identity = Identity(child) { found.append(identity) }
                parents.append(child)
            }
        }
        return found
    }

    /// Whether a git credential helper has run for `seconds`. They normally answer at once, so it's probably waiting
    /// for someone to allow keychain access, and later git requests wait for it.
    public static func gitSignInIsWaiting(longerThan seconds: Double = 5) -> Bool {
        let now = Date().timeIntervalSince1970
        return all { $0.split(separator: "/").last?.hasPrefix("git-credential-") == true }
            .contains { Identity($0).map { now - $0.startedAt >= seconds } == true }
    }

    /// The processes whose executable is inside `directory`, such as an app bundle.
    static func inside(_ directory: String, executable: String? = nil) -> [pid_t] {
        // The kernel reports executable paths with symlinks resolved, such as /private/var for /var.
        guard let resolved = realpath(directory, nil) else { return [] }
        let prefix = String(cString: resolved) + "/"
        free(resolved)
        return all { $0.hasPrefix(prefix) && (executable == nil || $0 == executable) }
    }

    private static func all(where matches: (String) -> Bool) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(max(count, 0))).filter { pid in
            guard pid > 0 else { return false }
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0 else { return false }
            let candidate = String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return matches(candidate)
        }
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
