import Foundation
import LazyXcodeCore
import Testing

@Test func programStatusMatchesSpecExampleAndKeys() throws {
    let terraform = ProgramStatus.Report(
        state: .blocked,
        kind: .permission,
        app: "terraform",
        msg: "Apply 3 to add, 1 to change, 0 to destroy?"
    ).encode()
    #expect(
        terraform
            == "\u{1B}]7501;state=blocked:kind=permission:app=terraform:msg=QXBwbHkgMyB0byBhZGQsIDEgdG8gY2hhbmdlLCAwIHRvIGRlc3Ryb3k/\u{1B}\\"
    )

    let working = ProgramStatus.Report(state: .working, progress: 140, msg: "Building App").encode()
    #expect(working == "\u{1B}]7501;state=working:progress=100:app=lazyxcode:msg=QnVpbGRpbmcgQXBw\u{1B}\\")

    let clampedLow = ProgramStatus.Report(state: .blocked, kind: .question, progress: -5).encode()
    #expect(clampedLow == "\u{1B}]7501;state=blocked:kind=question:progress=0:app=lazyxcode\u{1B}\\")

    // kind is only valid with blocked; progress is only valid with working or blocked.
    let done = try #require(
        ProgramStatus.Report(state: .done, kind: .question, progress: 50, msg: "Built App").encode())
    #expect(!done.contains("kind="))
    #expect(!done.contains("progress="))
    #expect(done.contains("state=done:app=lazyxcode:"))

    #expect(ProgramStatus.Report.clear.encode() == "\u{1B}]7501;state=clear\u{1B}\\")
    #expect(
        ProgramStatus.Report(state: .clear, id: "build/ios", app: "lazyxcode", msg: "ignored").encode()
            == "\u{1B}]7501;state=clear:id=build/ios\u{1B}\\"
    )
}

@Test func programStatusSanitizesControlCharsBidiAndRejectsMalformedIDs() throws {
    let dirty =
        "\u{1B}[31mBuild\u{1B}[0m\u{1B}]2;title\u{0007}\u{1B}]0;title\u{1B}\\\nfailed\twith\u{0007}\u{007F}\u{0085}\u{202E}spoof\u{2066}\u{2028}line2\u{2029}line3   \r\n"
    let sanitized = ProgramStatus.sanitizeText(dirty, maxUTF8Bytes: 2048)
    #expect(sanitized == "Build failed withspoof line2 line3")
    #expect(ProgramStatus.sanitizeText("   \t\r\n\u{2028}\u{202E}  ", maxUTF8Bytes: 2048) == nil)

    // Multi-byte UTF-8 truncation must never split a character and stays within the byte budget.
    let emojis = String(repeating: "🚀", count: 60)  // 240 UTF-8 bytes
    let truncatedTitle = ProgramStatus.sanitizeText(emojis, maxUTF8Bytes: ProgramStatus.maxTitleUTF8Bytes)
    #expect(truncatedTitle?.utf8.count == 192)
    #expect(truncatedTitle?.count == 48)

    let longMsg = String(repeating: "a", count: 3000)
    let encoded = try #require(ProgramStatus.Report(state: .error, title: emojis, msg: longMsg).encode())
    #expect(encoded.utf8.count <= ProgramStatus.maxSequenceBytes)

    // Malformed IDs MUST reject the entire report rather than falling back to the root record.
    #expect(ProgramStatus.isValidID("build/ios-1"))
    #expect(!ProgramStatus.isValidID("a//b"))
    #expect(!ProgramStatus.isValidID("has space"))
    #expect(!ProgramStatus.isValidID(Array(repeating: "a", count: 9).joined(separator: "/")))
    #expect(
        !ProgramStatus.isValidID(Array(repeating: String(repeating: "a", count: 20), count: 7).joined(separator: "/")))
    #expect(!ProgramStatus.isValidSegment(String(repeating: "x", count: 33)))
    #expect(ProgramStatus.Report(state: .idle, id: "bad id").encode() == nil)
    #expect(ProgramStatus.Report(state: .clear, id: "bad id").encode() == nil)

    // Invalid app is treated as absent per spec.
    #expect(ProgramStatus.Report(state: .idle, app: "bad app").encode() == "\u{1B}]7501;state=idle\u{1B}\\")
}

@Test func programResumeMatchesOfficialSpecTestVectors() {
    let token = "dummy-token-replace-me"

    let nvim = ProgramResume.report(
        pid: 74877,
        timestamp: 1_795_543_200,
        argv: ["nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim"],
        token: token
    )
    #expect(
        nvim
            == "\u{1B}]7577;pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\u{1B}\\"
    )

    let clear = ProgramResume.clear(pid: 74877, timestamp: 1_795_543_200, token: token)
    #expect(
        clear
            == "\u{1B}]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\u{1B}\\"
    )

    let lazygit = ProgramResume.report(
        pid: 74877,
        timestamp: 1_795_543_200,
        argv: ["lazygit"],
        cwd: "/home/user/src/project",
        token: token
    )
    #expect(
        lazygit
            == "\u{1B}]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\u{1B}\\"
    )

    let resumeWrap = ProgramResume.report(
        pid: 90412,
        timestamp: 1_795_543_200,
        argv: ["resume-wrap", "ssh", "devbox"],
        token: token
    )
    #expect(
        resumeWrap
            == "\u{1B}]7577;pid=90412:time=1795543200:argv=cmVzdW1lLXdyYXA=,c3No,ZGV2Ym94:mac=e76149d0ba54a83570ffab0583867dacdfa23928ba9d18604f0badea88b62b65\u{1B}\\"
    )
}

@Test func programResumeRejectsInvalidInputsAndResolvesExecutable() throws {
    let token = "dummy-token-replace-me"

    // Relative executable, ".", "..", leading dash, empty argv/arg0, relative cwd, control chars,
    // empty token, non-positive pid/time, >64 args, and >2048-byte reports return nil.
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: [], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: [""], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["./run.sh"], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["."], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: [".."], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["-lazyxcode"], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode"], cwd: "project", token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazy\nxcode"], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode", "arg\u{0085}"], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode"], cwd: "/tmp/\napp", token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode"], token: "") == nil)
    #expect(ProgramResume.report(pid: 0, timestamp: 100, argv: ["lazyxcode"], token: token) == nil)
    #expect(ProgramResume.report(pid: 1, timestamp: 0, argv: ["lazyxcode"], token: token) == nil)
    #expect(ProgramResume.clear(pid: 0, timestamp: 100, token: token) == nil)
    #expect(ProgramResume.clear(pid: 1, timestamp: 0, token: token) == nil)
    #expect(ProgramResume.clear(pid: 1, timestamp: 100, token: "") == nil)

    // Empty non-first arguments and up to 64 arguments are valid; 65 arguments are rejected.
    let emptySecondArg = try #require(
        ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode", ""], token: token))
    #expect(emptySecondArg.contains("argv=bGF6eXhjb2Rl,:mac="))
    #expect(
        ProgramResume.report(
            pid: 1, timestamp: 100, argv: ["lazyxcode"] + Array(repeating: "a", count: 63), token: token) != nil
    )
    #expect(
        ProgramResume.report(
            pid: 1, timestamp: 100, argv: ["lazyxcode"] + Array(repeating: "a", count: 64), token: token) == nil
    )

    // Exact 2048-byte limit boundary.
    let base = try #require(ProgramResume.report(pid: 1, timestamp: 100, argv: ["lazyxcode"], cwd: "/", token: token))
    // Each 3-byte increase in cwd adds 4 base64 bytes; pick lengths that bracket 2048 bytes.
    let rawBudget = ((ProgramResume.maxSequenceBytes - base.utf8.count) / 4) * 3
    let fits = ProgramResume.report(
        pid: 1, timestamp: 100, argv: ["lazyxcode"], cwd: "/" + String(repeating: "a", count: rawBudget), token: token)
    let over = ProgramResume.report(
        pid: 1, timestamp: 100, argv: ["lazyxcode"], cwd: "/" + String(repeating: "a", count: rawBudget + 3),
        token: token)
    #expect(fits != nil && fits!.utf8.count <= ProgramResume.maxSequenceBytes)
    #expect(over == nil)

    #expect(ProgramResume.resolvedExecutable("lazyxcode", currentDirectory: "/Users/me/app") == "lazyxcode")
    #expect(
        ProgramResume.resolvedExecutable("/opt/homebrew/bin/lazyxcode", currentDirectory: "/Users/me/app")
            == "/opt/homebrew/bin/lazyxcode"
    )
    #expect(
        ProgramResume.resolvedExecutable("./lazyxcode", currentDirectory: "/Users/me/app")
            == "/Users/me/app/lazyxcode"
    )
    #expect(
        ProgramResume.resolvedExecutable(".build/debug/lazyxcode", currentDirectory: "/Users/me/repo")
            == "/Users/me/repo/.build/debug/lazyxcode"
    )
    #expect(ProgramResume.resolvedExecutable("./lazyxcode", currentDirectory: "relative") == "lazyxcode")
    #expect(ProgramResume.resolvedExecutable("./lazyxcode", currentDirectory: "/tmp/\nbad") == "lazyxcode")
    #expect(ProgramResume.resolvedExecutable(".", currentDirectory: "/Users/me/app") == "lazyxcode")
    #expect(ProgramResume.resolvedExecutable("..", currentDirectory: "/Users/me/app") == "lazyxcode")
    #expect(ProgramResume.resolvedExecutable("-lazyxcode", currentDirectory: "/Users/me/app") == "lazyxcode")
    #expect(ProgramResume.resolvedExecutable(nil, currentDirectory: "/Users/me/app") == "lazyxcode")
}

@Test func commandRunnerStripsResumeTokenFromChildEnvironment() {
    let environment = CommandRunner.childEnvironment(from: [
        "PATH": "/usr/bin",
        ProgramResume.tokenEnvironmentKey: "secret-session-token",
    ])
    #expect(environment[ProgramResume.tokenEnvironmentKey] == nil)
    #expect(environment["PATH"] == "/usr/bin")
    #expect(environment["NSUnbufferedIO"] == "YES")
}
