import Foundation
import LazyXcodeCore

enum ScreenshotCommand {
    static let help = """
        Usage: lazyxcode screenshot [--clean]

        Save a PNG of the project's saved simulator or device and print its path.
        Boot the simulator or connect the device first. Set LAZYXCODE_CAPTURE_DIR
        to choose the folder (default: $XDG_STATE_HOME/lazyxcode/captures).

          --clean   Show 9:41, full battery and signal, then clear the overrides
        """

    static func run(
        _ arguments: [String], directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, captureDirectory: URL = ScreenCapture.directory(),
        output: ActivityCommand.Output = ActivityCommand.Output()
    ) async -> Int32 {
        if arguments == ["--help"] || arguments == ["-h"] {
            output.standard(help)
            return 0
        }
        guard arguments.isEmpty || arguments == ["--clean"] else {
            output.error("lazyxcode screenshot: unexpected arguments\n\n\(help)")
            return 2
        }
        do {
            let resolver = ActivityResolver(client: client, preferences: try Preferences.load(root: stateRoot))
            let container = try resolver.container(in: directory)
            guard let scheme = resolver.savedScheme(for: container),
                let id = resolver.savedDestination(for: container, scheme: scheme)
            else { throw ActivityUsageError("Select a scheme and target in lazyxcode first.") }
            let choices = try await client.destinations(container, scheme: scheme)
            guard let device = choices.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
                throw ActivityUsageError("The saved target is unavailable. Choose a target in lazyxcode.")
            }
            let capture = try await client.capture(
                device, clean: !arguments.isEmpty, directory: captureDirectory, stateRoot: stateRoot)
            output.standard(capture.file.path)
            if let warning = capture.warning {
                output.error(warning)
                return 1
            }
            return 0
        } catch {
            let failure = ActivityFailure(error)
            output.error("lazyxcode screenshot: \(failure.localizedDescription)")
            return failure.exitCode
        }
    }
}
