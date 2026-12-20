public struct TestRepetition: Codable, Hashable, Sendable {
    public enum Mode: Codable, Hashable, Sendable {
        case retry(Int)
        case fixed(Int)
        case untilFailure

        public var label: String {
            switch self {
            case .retry(let count): "Retry failures up to \(count) \(count == 1 ? "time" : "times")"
            case .fixed(let count): "Run \(count) \(count == 1 ? "time" : "times")"
            case .untilFailure: "Run until failure"
            }
        }
    }

    public var mode: Mode
    public var relaunch: Bool
    public init(_ mode: Mode, relaunch: Bool = false) {
        self.mode = mode
        self.relaunch = relaunch
    }

    var arguments: [String] {
        var arguments: [String]
        switch mode {
        case .retry(let retries):
            // Xcode counts the initial attempt toward the iteration limit.
            arguments = ["-retry-tests-on-failure", "-test-iterations", String(retries + 1)]
        case .fixed(let count):
            arguments = ["-test-iterations", String(count)]
        case .untilFailure:
            arguments = ["-run-tests-until-failure"]
        }
        if relaunch { arguments += ["-test-repetition-relaunch-enabled", "YES"] }
        return arguments
    }
}

extension BuildRecord {
    public var repetitionLabel: String? {
        guard operation == .test, let repetition else { return nil }
        let name: String
        let limit: Int
        switch repetition.mode {
        case .retry(let retries):
            name = "Retry"
            limit = retries + 1
        case .fixed(let count):
            name = "Repeat"
            limit = count
        case .untilFailure:
            name = "Until fail"
            limit = 100
        }
        if let testIterations { return "\(name) ×\(testIterations)" }
        return phase.active ? "\(name) ≤\(limit)" : "\(name) ×?"
    }
}
