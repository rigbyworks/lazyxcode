import Foundation
import LazyXcodeCore

/// Runs builds, runs, and tests that other processes ask for over the control socket, such as a coding agent's
/// `lazyxcode build`, in this window. They show live in the Activity pane, where `x` cancels them, and use the
/// model's `BuildManager`, so they never build the same scheme and destination at once as the person does.
@MainActor
final class ControlService {
    private let model: WorkspaceModel
    private var server: ControlServer?
    private var sessions: [UUID: Task<Void, Never>] = [:]

    init(model: WorkspaceModel) { self.model = model }

    /// Listens on the socket for `directory`. Throws `ControlServer.InUse` if another lazyxcode already does.
    func start(directory: URL, stateRoot: URL = Store.stateRoot) async throws {
        let url = ControlSocket.url(for: directory, stateRoot: stateRoot)
        let path = ControlSocket.canonicalPath(directory)
        let accept: @Sendable (ControlConnection) -> Void = { [weak self] connection in
            Task { @MainActor in
                if let self { self.accept(connection) } else { connection.close() }
            }
        }
        // Checking for a live socket can wait briefly on a lazyxcode that is suspended.
        server = try await Task.detached { try ControlServer(url: url, directory: path, accept: accept) }.value
    }

    /// Stops listening, cancels the activities that clients started, and waits for their results to go out.
    func stop() async {
        server?.stop()
        server = nil
        let running = Array(sessions.values)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    private func accept(_ connection: ControlConnection) {
        guard server != nil else { return connection.close() }
        let id = UUID()
        sessions[id] = Task {
            await serve(connection)
            sessions[id] = nil
        }
    }

    /// Runs the connection's one request. A `cancel` message, the client going away, or `stop` cancels it.
    private func serve(_ connection: ControlConnection) async {
        var work: Task<Void, Never>?
        for await message in connection.messages {
            switch message.type {
            case .start where work == nil:
                work = Task {
                    await perform(message, on: connection)
                    await connection.closeAfterSending()
                }
            case .cancel: work?.cancel()
            default: break
            }
        }
        work?.cancel()
        await work?.value
        // Lets `stop` return only once the client has its result, even when lazyxcode is quitting.
        await connection.closeAfterSending()
    }

    private func perform(_ message: ControlMessage, on connection: ControlConnection) async {
        do {
            guard let request = message.request else { throw ActivityUsageError("The request names no activity.") }
            guard !model.shuttingDown, let manager = model.manager else {
                throw AppError("lazyxcode has no project open")
            }
            // Shown in the Activity pane, so only plain characters.
            let name = String((message.requester ?? "").filter { $0.isLetter || $0.isNumber || "-_.".contains($0) })
            let requester = name.isEmpty ? "client" : String(name.prefix(24))
            let store = manager.store
            let resolver = ActivityResolver(
                client: model.client, preferences: model.preferences, stateRoot: store.buildCache.stateRoot,
                cacheRoot: store.buildCache.root)
            let plan = try await resolver.plan(request, container: store.container)
            let model = model
            let report = try await ActivityRunner(manager: manager).perform(
                plan, requester: requester, console: { connection.send(.console($0)) },
                includeProduct: message.includeProduct ?? false,
                onStart: { id in
                    connection.send(
                        .started(
                            activityID: id, scheme: plan.scheme, configuration: plan.configuration,
                            destination: plan.destination))
                    model.status = "\(requester) started \(plan.operation.rawValue) of \(plan.scheme)"
                },
                onLaunch: { connection.send(.launched($0)) })
            connection.send(.result(report))
        } catch {
            connection.send(.failure(ActivityFailure(error)))
        }
    }
}
