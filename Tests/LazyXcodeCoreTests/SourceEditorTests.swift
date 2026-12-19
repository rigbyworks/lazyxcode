import Foundation
import Testing

@testable import LazyXcodeCore

private func command(_ editor: String, column: Int? = 5, visual: String? = nil) -> EditorCommand {
    var environment = ["EDITOR": editor]
    environment["VISUAL"] = visual
    return EditorCommand(file: "/src/App File.swift", line: 12, column: column, environment: environment)
}

@Test(arguments: [
    ("vim", ["+12", "/src/App File.swift"], true),
    ("nvim --clean", ["+12", "/src/App File.swift"], true),
    ("/usr/bin/vi", ["+12", "/src/App File.swift"], true),
    ("nano", ["+12,5", "/src/App File.swift"], true),
    ("emacsclient -t", ["+12:5", "/src/App File.swift"], true),
    ("hx", ["/src/App File.swift:12:5"], true),
    ("zed", ["/src/App File.swift:12:5"], false),
    ("subl -w", ["/src/App File.swift:12:5"], false),
    ("code -w", ["-g", "/src/App File.swift:12:5"], false),
    ("code --wait --goto", ["/src/App File.swift:12:5"], false),
    ("cursor -w -g", ["/src/App File.swift:12:5"], false),
    (
        "'/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code' -w",
        ["-g", "/src/App File.swift:12:5"], false
    ),
    ("env TERM=xterm-256color kak", ["+12", "/src/App File.swift"], true),
    ("micro", ["+12", "/src/App File.swift"], true),
    ("mate -w", ["-l", "12:5", "/src/App File.swift"], false),
    ("open -t", ["/src/App File.swift"], false),
])
func editorCommandUsesEachEditorsLineSyntax(editor: String, arguments: [String], terminal: Bool) {
    let command = command(editor)
    #expect(command.arguments == arguments)
    #expect(command.terminal == terminal)
    #expect(command.argv == ["/bin/sh", "-c", editor + " \"$@\"", command.name] + arguments)
}

@Test func editorCommandLeavesOutTheColumnWhenThereIsNone() {
    #expect(command("nano", column: nil).arguments == ["+12", "/src/App File.swift"])
    #expect(command("emacs", column: nil).arguments == ["+12", "/src/App File.swift"])
    #expect(command("zed", column: nil).arguments == ["/src/App File.swift:12"])
    #expect(command("code", column: nil).arguments == ["-g", "/src/App File.swift:12"])
}

@Test func editorCommandPrefersVisualThenEditorThenXcode() {
    #expect(command("vim", visual: "zed").name == "zed")
    #expect(command("vim", visual: "  ").name == "vim")
    for environment in [[:], ["EDITOR": ""], ["VISUAL": " ", "EDITOR": "\t"]] {
        let xcode = EditorCommand(file: "/src/App.swift", line: 0, column: 3, environment: environment)
        #expect(xcode.name == "xed")
        #expect(!xcode.terminal)
        #expect(xcode.arguments == ["-l", "1", "/src/App.swift"])
        #expect(xcode.argv == ["/bin/sh", "-c", "/usr/bin/xed \"$@\"", "xed", "-l", "1", "/src/App.swift"])
    }
}

@Test func editorWordsFollowShellQuoting() {
    #expect(EditorCommand.words(#"a 'b c' "d \"e\"" f\ g"#) == ["a", "b c", #"d "e""#, "f g"])
    #expect(EditorCommand.programName("FOO=1 /usr/bin/env nvim -u NONE") == "nvim")
}

@Test func editorLauncherRunsAGUIEditorDetachedWithTheLocation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let editor = directory.appendingPathComponent("zed")
    let output = directory.appendingPathComponent("arguments")
    try "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(output.path)\"\nexit 3\n".write(
        to: editor, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editor.path)
    let command = EditorCommand(
        file: "/src/App File.swift", line: 7, column: 2, environment: ["EDITOR": "'\(editor.path)' --wait"])
    #expect(!command.terminal)
    let status = await EditorLauncher.wait(try EditorLauncher.spawn(command))
    #expect(status == 3)
    #expect(try String(contentsOf: output, encoding: .utf8) == "--wait\n/src/App File.swift:7:2\n")
}

@Test func editorLauncherReapsAnEditorThatExitedBeforeTheWait() async throws {
    let command = EditorCommand(file: "/src/App.swift", line: 1, environment: ["EDITOR": "zed() { exit 4; }; zed"])
    let pid = try EditorLauncher.spawn(command)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await EditorLauncher.wait(pid) == 4)
}

@Test func sourceLocationFindsExistingFilesInOutputLines() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lazy xcode \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("App Tests.swift").path
    try "".write(toFile: file, atomically: true, encoding: .utf8)

    #expect(
        CodeLocation.find(in: "\(file):12:5: error: cannot convert value")
            == CodeLocation(file: file, line: 12, column: 5))
    #expect(
        CodeLocation.find(in: "\(file):30: error: -[AppTests testA] : XCTAssertTrue failed")
            == CodeLocation(file: file, line: 30))
    // Test details put the location after the failure message, which can contain slashes of its own.
    #expect(
        CodeLocation.find(in: "  testA()  [Failure]  \"a/b\" != \"c/d\"  \(file):41")
            == CodeLocation(file: file, line: 41))
    #expect(
        CodeLocation.find(in: "Fatal error: Unexpectedly found nil at (\(file):8:1)")
            == CodeLocation(file: file, line: 8, column: 1))
    #expect(CodeLocation.find(in: "/does/not/exist.swift:3:1: error: gone") == nil)
    #expect(CodeLocation.find(in: "see https://example.com\(file):3") == nil)
    #expect(CodeLocation.find(in: "\(file): error: no line") == nil)
    #expect(CodeLocation.find(in: "\(directory.path):4: a directory") == nil)
    #expect(CodeLocation(file: file, line: 0, column: 0) == CodeLocation(file: file, line: 1, column: 1))
    #expect(CodeLocation(file: file, line: 3, column: 9).label == "App Tests.swift:3:9")
    #expect(CodeLocation(file: file, line: 3).url == URL(fileURLWithPath: file).absoluteString)
    #expect(CodeLocation(file: file, line: 3).url.hasPrefix("file:///"))
}

@Test func sourceLocationFindsSwiftTestingFilesByName() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for path in [
        "App/Shared.swift", "AppTests/Shared.swift", "AppTests/AppTests.swift", "build/AppTests/Other.swift",
        ".hidden/Hidden.swift",
    ] {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: url, atomically: true, encoding: .utf8)
    }
    #expect(CodeLocation.findFile("AppTests.swift", under: root)?.hasSuffix("/AppTests/AppTests.swift") == true)
    #expect(CodeLocation.findFile("AppTests/Shared.swift", under: root)?.hasSuffix("/AppTests/Shared.swift") == true)
    #expect(CodeLocation.findFile("Shared.swift", under: root) == nil, "two files match, so neither opens")
    #expect(CodeLocation.findFile("Other.swift", under: root) == nil)
    #expect(CodeLocation.findFile("AppTests.swift", under: root, limit: 3) == nil, "a cut-off search proves nothing")
    #expect(CodeLocation.findFile("Hidden.swift", under: root) == nil)
    #expect(CodeLocation.findFile("AppTests.swift", under: URL(fileURLWithPath: "/")) == nil)
    #expect(
        Diagnostic(file: "AppTests.swift", severity: "error", message: "x").location
            == CodeLocation(file: "AppTests.swift", line: 1))
    #expect(Diagnostic(severity: "error", message: "x").location == nil)
}
