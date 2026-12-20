import CoreServices
import Foundation
import Synchronization

/// What lazyxcode starts when a file in the project changes. Saved per project, off unless chosen.
public enum WatchMode: String, CaseIterable, Sendable {
    case off, build, run, test
    public var operation: Operation? {
        switch self {
        case .off: nil
        case .build: .build
        case .run: .run
        case .test: .test
        }
    }
}

/// File system events under a directory from one FSEvents stream, as the paths that changed in each batch.
public enum FileEvents {
    public static func stream(_ root: URL) -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let sink = Sink(continuation)
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passRetained(sink).toOpaque(), retain: nil,
                release: { info in if let info { Unmanaged<Sink>.fromOpaque(info).release() } },
                copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
                guard let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
                let content = UInt32(
                    kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                        | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified
                        | kFSEventStreamEventFlagMustScanSubDirs)
                // Attribute and ownership changes alone, such as a quarantine flag, don't change a file's content.
                let changed = (0..<count).filter { flags[$0] & content != 0 }.map { paths[$0] }
                if !changed.isEmpty { sink.continuation.yield(changed) }
            }
            let options = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer)
            guard
                let stream = FSEventStreamCreate(
                    nil, callback, &context, [root.path] as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, options)
            else {
                Unmanaged<Sink>.fromOpaque(context.info!).release()
                continuation.finish()
                return
            }
            let handle = StreamHandle(stream)
            FSEventStreamSetDispatchQueue(stream, handle.queue)
            guard FSEventStreamStart(stream) else {
                handle.stop()
                continuation.finish()
                return
            }
            continuation.onTermination = { _ in handle.stop() }
        }
    }

    private final class Sink: Sendable {
        let continuation: AsyncStream<[String]>.Continuation
        init(_ continuation: AsyncStream<[String]>.Continuation) { self.continuation = continuation }
    }

    /// Only touched on its queue after it starts.
    private final class StreamHandle: @unchecked Sendable {
        let stream: FSEventStreamRef
        let queue = DispatchQueue(label: "lazyxcode.file-events")
        init(_ stream: FSEventStreamRef) { self.stream = stream }
        func stop() {
            queue.async { [stream] in
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
    }
}

/// Watches a project directory and reports each burst of changes once, after the files have been quiet for the
/// debounce interval. Changes in build output, version control, Xcode's per-user state, package resolution, and files
/// that git ignores don't count.
public struct ProjectWatcher: Sendable {
    /// Directories and files whose changes never count, wherever they are in the project.
    ///
    /// Package actions and Xcode's own package resolution during a build write Package.resolved and checkouts in
    /// SourcePackages. Counting them would restart the build that wrote them.
    public static let ignoredNames: Set<String> = [
        ".git", ".build", "DerivedData", "xcuserdata", ".DS_Store", "SourcePackages", "Package.resolved",
    ]
    /// Whether changes to a file or directory with this name never count, such as the copy of Package.resolved
    /// that Update packages keeps while it runs.
    static func ignores(_ name: Substring) -> Bool {
        ignoredNames.contains(String(name)) || name.hasPrefix(".Package.resolved-")
    }
    /// The project directory with symbolic links resolved, as FSEvents reports paths.
    public let root: String
    let runner: any CommandRunning
    let excluded: [String]
    let debounce: Duration
    let events: @Sendable (URL) -> AsyncStream<[String]>

    /// - Parameters:
    ///   - excluding: More directories whose changes don't count, such as lazyxcode's own state and DerivedData
    ///     when they are inside the project.
    ///   - events: The changed paths, in batches. Tests replace FSEvents.
    public init(
        root: URL, runner: any CommandRunning, excluding: [URL] = [Store.stateRoot, Store.cacheRoot],
        debounce: Duration = .milliseconds(500),
        events: @escaping @Sendable (URL) -> AsyncStream<[String]> = FileEvents.stream
    ) {
        self.root = Self.resolved(root.path)
        self.runner = runner
        self.excluded = excluding.map { Self.resolved($0.path) }
        self.debounce = debounce
        self.events = events
    }

    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(real) }
        return String(cString: real)
    }

    /// The paths, relative to the project, of each burst of changes that counts. Ends when the task iterating it
    /// is cancelled.
    public func changes() -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let watcher = self
            // The paths of the current burst, and which change last restarted the debounce.
            let burst = Mutex((paths: [String](), change: 0))
            let task = Task {
                var timer: Task<Void, Never>?
                for await batch in watcher.events(URL(fileURLWithPath: watcher.root)) {
                    let relevant = await watcher.relevant(batch)
                    guard !relevant.isEmpty, !Task.isCancelled else { continue }
                    let change = burst.withLock { burst in
                        for path in relevant where !burst.paths.contains(path) { burst.paths.append(path) }
                        burst.change += 1
                        return burst.change
                    }
                    timer?.cancel()
                    timer = Task {
                        try? await Task.sleep(for: watcher.debounce)
                        guard !Task.isCancelled else { return }
                        // A later change restarts the wait, even if this timer has already woken.
                        let paths = burst.withLock { burst -> [String] in
                            guard burst.change == change else { return [] }
                            defer { burst.paths = [] }
                            return burst.paths
                        }
                        if !paths.isEmpty { continuation.yield(paths) }
                    }
                }
                timer?.cancel()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The paths from `batch`, relative to the project, whose changes count.
    func relevant(_ batch: [String]) async -> [String] {
        var candidates: [String] = []
        for path in batch {
            guard path.hasPrefix(root + "/"),
                !excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
            else { continue }
            let relative = String(path.dropFirst(root.count + 1))
            guard !relative.isEmpty, !relative.split(separator: "/").contains(where: Self.ignores) else { continue }
            if !candidates.contains(relative) { candidates.append(relative) }
        }
        guard !candidates.isEmpty else { return [] }
        let ignored = await gitIgnored(candidates)
        return candidates.filter { !ignored.contains($0) }
    }

    /// The paths that git ignores, asked in batches with `git check-ignore`. Outside a git repository, none.
    func gitIgnored(_ paths: [String]) async -> Set<String> {
        var ignored: Set<String> = []
        for start in stride(from: 0, to: paths.count, by: 500) {
            let batch = Array(paths[start..<min(paths.count, start + 500)])
            // The command runner has no standard input, so the shell feeds the paths to --stdin, NUL-separated so
            // that no name needs quoting.
            let script = #"cd "$1" && shift && printf '%s\0' "$@" | /usr/bin/git check-ignore --stdin -z"#
            // git exits 1 when it ignores none of the paths, and 128 outside a repository.
            guard
                let output = try? await runner.run(
                    "/bin/sh", ["-c", script, "lazyxcode-check-ignore", root] + batch)
            else { continue }
            for name in output.split(separator: 0) { ignored.insert(String(decoding: name, as: UTF8.self)) }
        }
        return ignored
    }
}
