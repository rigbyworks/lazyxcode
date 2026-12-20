import Foundation
import LazyXcodeCore
import SwiftTUI

/// The highlighted output line, kept by text as well as position so it follows the line while live output grows.
struct OutputHighlight: Equatable {
    var line: Int
    var text: String
}

extension WorkspaceModel {
    /// Opens a file at a line, and a column when the editor takes one, in `$VISUAL`, `$EDITOR`, or Xcode.
    ///
    /// A terminal editor gets the terminal until it exits, and then the workspace redraws. A GUI editor opens its
    /// own window while the workspace stays interactive. A bare file name, as Swift Testing prints, is looked up in
    /// the project first.
    func openInEditor(file: String, line: Int, column: Int? = nil) {
        guard !editing else { return }
        var path = file
        if !path.hasPrefix("/") {
            guard let found = (sourceFiles[file] ?? nil) ?? CodeLocation.findFile(file, under: projectDirectory)
            else {
                status = "Could not find exactly one \(file) in \(projectDirectory.path)"
                return
            }
            path = found
        }
        let location = CodeLocation(file: path, line: line, column: column)
        guard CodeLocation.isFile(path) else {
            status = "\(path) no longer exists"
            return
        }
        let command = EditorCommand(file: path, line: line, column: column, environment: editorEnvironment)
        let editorName = command.name == "xed" ? "Xcode" : command.name
        status = "Opening \(location.label) in \(editorName)..."
        editing = command.terminal
        Task {
            defer { if command.terminal { editing = false } }
            do {
                let exitStatus = try await launchEditor(command)
                guard !shuttingDown else { return }
                status =
                    exitStatus == 0
                    ? (command.terminal ? "Closed \(location.label)" : "Opened \(location.label) in \(editorName)")
                    : "\(command.name) exited with status \(exitStatus)"
            } catch {
                if !shuttingDown { status = "Could not open \(location.label): \(error)" }
            }
        }
    }

    /// Starts the editor and waits for it. A terminal editor runs while SwiftTUI has handed it the terminal.
    static func runEditor(_ command: EditorCommand) async throws -> Int32 {
        guard command.terminal else {
            let pid = try EditorLauncher.spawn(command)
            return await EditorLauncher.wait(pid)
        }
        final class Result: @unchecked Sendable { var status: Int32 = 0 }
        let result = Result()
        try await TerminalHandoffAction.perform {
            let pid = try EditorLauncher.spawn(command)
            result.status = await EditorLauncher.wait(pid)
        }
        return result.status
    }

    var projectDirectory: URL { URL(fileURLWithPath: container.path).deletingLastPathComponent() }

    /// The file locations in the displayed output, by source line index. A row of the concise summary names only
    /// the file, so it maps back to its diagnostic or analyzer issue: the first row with a given text to the first such
    /// diagnostic, the second to the second, and so on. Any other line with an absolute path and a line number, as in
    /// raw output, test details, and the app console, links to that file.
    func outputLocations(in lines: [OutputLine]) -> [Int: CodeLocation] {
        // The unified log holds the app's own messages, not build output.
        guard !showingUnifiedLog else { return [:] }
        let diagnostics = outputSummary?.diagnostics ?? []
        if diagnosticLinks?.diagnostics != diagnostics {
            // A nil entry keeps the order for a Swift Testing file that hasn't been found.
            var links: [String: [CodeLocation?]] = [:]
            for diagnostic in diagnostics {
                guard var location = diagnostic.location else { continue }
                if !location.file.hasPrefix("/") {
                    let path = sourceFiles[location.file] ?? nil
                    location.file = path ?? ""
                    links["  " + diagnostic.summary, default: []].append(path == nil ? nil : location)
                    continue
                }
                links["  " + diagnostic.summary, default: []].append(location)
            }
            diagnosticLinks = (diagnostics, links)
            outputLocationCache = nil
        }
        let text = displayedText
        if let cache = outputLocationCache, cache.text == text { return cache.locations }
        var remaining = diagnosticLinks?.links ?? [:]
        // An issue that the analysis no longer finds may point at a line that has changed since.
        for issue in displayedAnalysis?.issues ?? [] {
            guard let location = issue.location else { continue }
            remaining[AnalyzerResults.row(issue), default: []].append(location)
        }
        var locations: [Int: CodeLocation] = [:]
        for row in lines where locations[row.line] == nil {
            if let queue = remaining[row.source], let first = queue.first {
                if let first { locations[row.line] = first }
                remaining[row.source] = Array(queue.dropFirst())
            } else if let frame = outputSummary?.crashLocations[row.source] {
                locations[row.line] = frame
            } else if let found = foundLocation(row.source) {
                locations[row.line] = found
            }
        }
        outputLocationCache = (text, locations)
        return locations
    }

    /// An absolute path with a line number in a line of output, if the file exists.
    func foundLocation(_ line: String) -> CodeLocation? {
        if let found = foundLocations[line] { return found }
        let found = CodeLocation.find(in: line)
        if foundLocations.count > 4096 { foundLocations.removeAll(keepingCapacity: true) }
        foundLocations[line] = found
        return found
    }

    /// Looks up, off the main actor, the files that Swift Testing failures name only by file name.
    func findSourceFiles() {
        guard sourceFileSearch == nil else { return }
        let names = Set(
            (outputSummary?.diagnostics ?? []).compactMap(\.file).filter {
                !$0.hasPrefix("/") && sourceFiles[$0] == nil
            })
        guard !names.isEmpty else { return }
        let root = projectDirectory
        let search = Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: names.map { ($0, CodeLocation.findFile($0, under: root)) })
        }
        sourceFileSearch = Task {
            let found = await search.value
            sourceFileSearch = nil
            guard !Task.isCancelled else { return }
            sourceFiles.merge(found) { _, new in new }
            diagnosticLinks = nil
            outputLocationCache = nil
            // Another activity's summary may have arrived while this search ran.
            findSourceFiles()
        }
    }

    /// The source line index of the highlight in `lines`, following the line if live output moved it.
    func highlightIndex(in lines: [OutputLine]) -> Int? {
        guard let outputHighlight else { return nil }
        if let row = lines.first(where: { $0.line == outputHighlight.line }), row.source == outputHighlight.text {
            return outputHighlight.line
        }
        return lines.first { $0.source == outputHighlight.text }?.line
    }

    var highlightedLocation: CodeLocation? {
        let lines = outputLines(width: outputWidth)
        guard let index = highlightIndex(in: lines) else { return nil }
        return outputLocations(in: lines)[index]
    }

    /// Highlights the next (or, with a negative `step`, previous) output line with a file location, wrapping around,
    /// and scrolls it into view.
    func highlightLocation(_ step: Int) {
        pane = 2
        let lines = outputLines(width: outputWidth)
        let locations = outputLocations(in: lines)
        var located: [OutputLine] = []
        for row in lines where row.line != located.last?.line && locations[row.line] != nil {
            located.append(row)
        }
        guard !located.isEmpty else {
            outputHighlight = nil
            status = "No file locations in this output"
            return
        }
        let target: OutputLine
        if let current = highlightIndex(in: lines), let index = located.firstIndex(where: { $0.line == current }) {
            target = located[(index + (step < 0 ? located.count - 1 : 1)) % located.count]
        } else {
            target = step < 0 ? located[located.count - 1] : located[0]
        }
        outputHighlight = OutputHighlight(line: target.line, text: target.source)
        if let location = locations[target.line] {
            status = "\(location.label) · [Enter] Open in editor · [Esc] Clear"
        }
        // Keep the whole highlighted line in view, which may span several wrapped rows.
        guard let first = lines.firstIndex(where: { $0.line == target.line }) else { return }
        let last = lines.lastIndex(where: { $0.line == target.line }) ?? first
        let end = max(0, lines.count - outputHeight)
        let offset = follow ? end : min(end, outputOffset)
        guard first < offset || last >= offset + outputHeight else { return }
        if follow { pausedOutput = displayedText }
        follow = false
        outputOffset = min(end, max(0, first - outputHeight / 2))
    }
}
