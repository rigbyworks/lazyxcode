import CryptoKit
import Foundation

/// Encodes Program Status Protocol (OSC 7501) reports.
///
/// Specification: https://www.superlogical.com/rex/docs/build/program-status
public enum ProgramStatus {
    public static let defaultApp = "lazyxcode"
    public static let maxSequenceBytes = 4096
    public static let maxTitleUTF8Bytes = 192
    public static let maxMessageUTF8Bytes = 2048

    public enum State: String, Equatable, Sendable {
        case idle
        case working
        case done
        case blocked
        case error
        case clear
    }

    public enum BlockedKind: String, Equatable, Sendable {
        case permission
        case question
        case auth
    }

    public struct Report: Equatable, Sendable {
        public var state: State
        public var id: String?
        public var kind: BlockedKind?
        public var progress: Int?
        public var app: String?
        public var title: String?
        public var msg: String?

        public init(
            state: State,
            id: String? = nil,
            kind: BlockedKind? = nil,
            progress: Int? = nil,
            app: String? = ProgramStatus.defaultApp,
            title: String? = nil,
            msg: String? = nil
        ) {
            self.state = state
            self.id = id
            self.kind = kind
            self.progress = progress
            self.app = app
            self.title = title
            self.msg = msg
        }

        public static let clear = Report(state: .clear, app: nil)

        /// Encodes this report into an OSC 7501 sequence, or returns `nil` if `id` is malformed.
        public func encode() -> String? {
            var pairs = ["state=\(state.rawValue)"]
            if let id {
                // Per OSC 7501, a malformed id MUST NOT fall back to the root record.
                guard ProgramStatus.isValidID(id) else { return nil }
                pairs.append("id=\(id)")
            }
            if state == .clear {
                return "\u{1B}]7501;\(pairs.joined(separator: ":"))\u{1B}\\"
            }
            if state == .blocked, let kind {
                pairs.append("kind=\(kind.rawValue)")
            }
            if state == .working || state == .blocked, let progress {
                pairs.append("progress=\(min(100, max(0, progress)))")
            }
            if let app, ProgramStatus.isValidSegment(app) {
                pairs.append("app=\(app)")
            }
            if let sanitizedTitle = ProgramStatus.sanitizeText(title, maxUTF8Bytes: ProgramStatus.maxTitleUTF8Bytes) {
                pairs.append("title=\(Data(sanitizedTitle.utf8).base64EncodedString())")
            }
            if let sanitizedMessage = ProgramStatus.sanitizeText(msg, maxUTF8Bytes: ProgramStatus.maxMessageUTF8Bytes) {
                pairs.append("msg=\(Data(sanitizedMessage.utf8).base64EncodedString())")
            }
            return "\u{1B}]7501;\(pairs.joined(separator: ":"))\u{1B}\\"
        }
    }

    public static func isValidSegment(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 32 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x41 && v <= 0x5A)  // A-Z
                || (v >= 0x61 && v <= 0x7A)  // a-z
                || (v >= 0x30 && v <= 0x39)  // 0-9
                || v == 0x5F  // _
                || v == 0x2E  // .
                || v == 0x2B  // +
                || v == 0x2D  // -
        }
    }

    public static func isValidID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        let segments = value.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count <= 8 else { return false }
        return segments.allSatisfy { isValidSegment(String($0)) }
    }

    /// Strips terminal escape sequences, control characters, and Unicode bidi formatting controls,
    /// collapses line/paragraph separators and whitespace to one line, and truncates at a character
    /// boundary within `maxUTF8Bytes`.
    public static func sanitizeText(_ text: String?, maxUTF8Bytes: Int) -> String? {
        guard let text, !text.isEmpty, maxUTF8Bytes > 0 else { return nil }
        let stripped: String
        if text.utf8.contains(0x1B) {
            stripped =
                text
                .replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
                .replacingOccurrences(
                    of: "\u{1B}\\][^\u{7}\u{1B}]*(?:\u{7}|\u{1B}\\\\)", with: "", options: .regularExpression)
        } else {
            stripped = text
        }
        var cleaned = ""
        cleaned.reserveCapacity(stripped.count)
        var previousWasSpace = true
        for scalar in stripped.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 || v == 0x20 || v == 0x2028 || v == 0x2029 {
                if !previousWasSpace {
                    cleaned.append(" ")
                    previousWasSpace = true
                }
            } else if isControlScalar(scalar) || isBidiFormatScalar(scalar) {
                continue
            } else {
                cleaned.unicodeScalars.append(scalar)
                previousWasSpace = false
            }
        }
        while cleaned.last == " " { cleaned.removeLast() }
        guard !cleaned.isEmpty else { return nil }
        guard cleaned.utf8.count > maxUTF8Bytes else { return cleaned }
        var result = ""
        var used = 0
        for character in cleaned {
            let size = character.utf8.count
            if used + size > maxUTF8Bytes { break }
            result.append(character)
            used += size
        }
        while result.last == " " { result.removeLast() }
        return result.isEmpty ? nil : result
    }

    static func isControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F)
    }

    private static func isBidiFormatScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v == 0x061C
            || (v >= 0x200E && v <= 0x200F)
            || (v >= 0x202A && v <= 0x202E)
            || (v >= 0x2066 && v <= 0x2069)
    }
}

/// Encodes Program Resume Protocol (OSC 7577) reports.
///
/// Specification: https://www.superlogical.com/rex/docs/build/program-resume
public enum ProgramResume {
    public static let tokenEnvironmentKey = "OSC7577_TOKEN"
    public static let maxSequenceBytes = 2048
    public static let maxArguments = 64

    public static func containsControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: ProgramStatus.isControlScalar)
    }

    /// Resolves `argv[0]` to either a bare command name or an absolute path as required by OSC 7577.
    /// Relative paths like `./lazyxcode` or `.build/debug/lazyxcode` are resolved against `currentDirectory`.
    public static func resolvedExecutable(
        _ argument0: String?,
        currentDirectory: String,
        fallback: String = "lazyxcode"
    ) -> String {
        guard let argument0, !argument0.isEmpty, !containsControlCharacter(argument0) else { return fallback }
        if argument0.hasPrefix("/") {
            return URL(fileURLWithPath: argument0).standardizedFileURL.path
        }
        if argument0.contains("/") {
            guard currentDirectory.hasPrefix("/"), !containsControlCharacter(currentDirectory) else { return fallback }
            let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
            return URL(fileURLWithPath: argument0, relativeTo: base).standardizedFileURL.path
        }
        if argument0.hasPrefix("-") || argument0 == "." || argument0 == ".." {
            return fallback
        }
        return argument0
    }

    /// Builds an authenticated OSC 7577 resume report, or returns `nil` if any field violates the specification.
    public static func report(
        pid: Int32,
        timestamp: Int64,
        argv: [String],
        cwd: String? = nil,
        token: String
    ) -> String? {
        guard pid > 0, timestamp > 0, !token.isEmpty else { return nil }
        guard !argv.isEmpty, argv.count <= maxArguments else { return nil }
        guard let first = argv.first, isValidCommandNameOrAbsolutePath(first) else { return nil }
        guard !argv.contains(where: containsControlCharacter) else { return nil }

        let encodedArgv = argv.map { Data($0.utf8).base64EncodedString() }.joined(separator: ",")
        var body = "pid=\(pid):time=\(timestamp):argv=\(encodedArgv)"
        if let cwd {
            guard cwd.hasPrefix("/"), !containsControlCharacter(cwd) else { return nil }
            body += ":cwd=\(Data(cwd.utf8).base64EncodedString())"
        }
        return signedSequence(body: body, token: token)
    }

    /// Builds an authenticated OSC 7577 `clear=1` report to remove the resume record on user-initiated exit.
    public static func clear(pid: Int32, timestamp: Int64, token: String) -> String? {
        guard pid > 0, timestamp > 0, !token.isEmpty else { return nil }
        let body = "pid=\(pid):time=\(timestamp):clear=1"
        return signedSequence(body: body, token: token)
    }

    public static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidCommandNameOrAbsolutePath(_ value: String) -> Bool {
        guard !value.isEmpty, !containsControlCharacter(value) else { return false }
        if value.hasPrefix("/") { return true }
        return !value.contains("/") && !value.hasPrefix("-") && value != "." && value != ".."
    }

    private static func signedSequence(body: String, token: String) -> String? {
        let mac = sha256Hex("\(body):\(token)")
        let sequence = "\u{1B}]7577;\(body):mac=\(mac)\u{1B}\\"
        guard sequence.utf8.count <= maxSequenceBytes else { return nil }
        return sequence
    }
}
