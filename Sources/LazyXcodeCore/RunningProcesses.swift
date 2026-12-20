import Darwin

/// Looks up running processes by their executable's path.
enum RunningProcesses {
    /// The processes whose executable is inside `directory`, such as an app bundle.
    static func inside(_ directory: String, executable: String? = nil) -> [pid_t] {
        // The kernel reports executable paths with symlinks resolved, such as /private/var for /var.
        guard let resolved = realpath(directory, nil) else { return [] }
        let prefix = String(cString: resolved) + "/"
        free(resolved)
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(max(count, 0))).filter { pid in
            guard pid > 0 else { return false }
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0 else { return false }
            let candidate = String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return candidate.hasPrefix(prefix) && (executable == nil || candidate == executable)
        }
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
