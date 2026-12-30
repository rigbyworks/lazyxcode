# lazyxcode

A keyboard-driven terminal UI for building, running, and testing Xcode projects. Run it in a terminal next to your editor and skip the Xcode window for everyday build, run, and test loops.

Built in Swift with [Swift-TUI](https://github.com/SwiftTUI/swift-tui).

![lazyxcode running an iOS app on a simulator, with build steps and app console output](docs/screenshot.png)

## Getting started

### Requirements

- macOS 15 or newer
- Full Xcode 16.3 or newer for the projects you build, with first-launch setup done and the simulator runtimes you need installed
- Xcode 27 or another Swift 6.4 toolchain to compile lazyxcode itself. Homebrew compiles it from source too.

### Install with Homebrew

```sh
brew install rigbyworks/tap/lazyxcode
```

The formula supports Apple Silicon Macs.

### Build from source

```sh
git clone https://github.com/rigbyworks/lazyxcode.git
cd lazyxcode
make install
```

This installs to `~/.local/bin`. Add it to your `PATH`, or pick another directory with `make install BINDIR=/your/bin`.

### Run it

```sh
cd /path/to/your/app
lazyxcode
```

lazyxcode finds the `.xcworkspace` or `.xcodeproj` in the current directory. If there are several, it asks which one to open and remembers your choice.

## Features

- **Build and run** on simulators, physical devices, and the Mac. App console output streams into the Output pane.
- **Reset the app without rebuilding**: relaunch, reinstall, or uninstall the last built app, show its data folder, or erase a simulator. Press `a`.
- **Unified log** of the running app: its `Logger` and `os_log` messages on a simulator or the Mac, filtered by level, subsystem, and category. Press `u`.
- **Concise build output** with one row per build phase, timings, and deduplicated diagnostics. Press `v` for the raw log.
- **Jump to the code** from any diagnostic or test failure. Press `n` to highlight one and Enter to open it in your editor at that line.
- **Archive and export** the selected scheme for a device or the Mac, then export an `.ipa` or app for App Store Connect, ad hoc, development, or Developer ID without opening Organizer. Press `A`.
- **Crash reports** for apps that crash on a simulator or the Mac: the exception, the crashed thread's symbolicated stack with your own frames highlighted and openable, and the report's path.
- **Tests** for the whole scheme, unit or UI only, or a single test. Rerun only the failures.
- **Watch mode** builds, runs, or tests again each time you save a file in the project. Press `w`.
- **Static analysis** with Xcode's analyzer. Its issues are listed apart from compiler warnings and marked new, unchanged, or resolved since the scheme's previous analysis. Press `z`.
- **Results and coverage** browsing, drilling from target to file to function, with comparisons against earlier runs.
- **Build settings** search: the resolved settings of the scheme, configuration, and destination, filtered by name or value, with a comparison of two configurations or two destinations. Press `s`, or run `lazyxcode settings`.
- **Simulator and device management** to list, filter, create, and open simulators without leaving the terminal.
- **Build configurations** such as Release for build, run, and test, chosen per scheme without editing it.
- **Concurrent builds** for different scheme and destination pairs. Like Xcode, a project's builds share one DerivedData, so switching simulators or configurations is an incremental build. A second copy is made only while two builds run at once.
- **Xcode Cloud** (optional, read-only): browse runs, logs, test results, and artifacts.
- **Fast startup** shows saved schemes and destinations for up to 60 days while Xcode refreshes both in the background. Git worktrees of a repository share them, so a new worktree starts with the choices found in the others. On a first visit, lazyxcode reads shared schemes or uses a project's single app target to start loading destinations early.

## Usage

The workspace has three panes: **Build** (scheme, destination, and configuration), **Activity** (history of builds and tests), and **Output**. Press `1`, `2`, or `3` to focus one, or `?` for help at any time.

1. In Build, pick a **Scheme**, **Target**, and **Configuration** with the arrow keys and Enter. Type to filter any picker. Configuration starts at the scheme's default, which its picker lists first. A choice is saved for the project and scheme, and build, run, and test use it. Analyze keeps the scheme's Analyze configuration, and Archive its Archive configuration. Each activity shows its configuration.
2. Press `b` to build or `r` to build and run.
3. Press `t` to choose which tests to run. Coverage is on by default. To repeat tests, set **Mode** before choosing the tests. Choose **Retry failures up to N times**, **Run N times**, or **Run until failure**. You can also turn on **Relaunch app between repetitions** for that run.
4. Activity shows the mode and how many iterations ran (the most attempts for any test). Select a finished test activity and press Enter to see failures, coverage, and attachments, or rerun failed tests. In **Browse test results**, tests that both passed and failed are marked **Flaky**. Choose a repeated test to see each iteration, with the first failure selected. Press Enter for its details, then Enter again for **Export attachments**.
5. Press `n` to highlight the next diagnostic or test failure in Output, and Enter to open it in your editor. See [Open diagnostics in your editor](#open-diagnostics-in-your-editor).
6. Press `a` to relaunch or reinstall the app without building it. See [Reset the app without rebuilding](#reset-the-app-without-rebuilding).
7. Press `:` to search every available action.

### Debug with LLDB

Type `:debug` to filter the Actions menu. Choose **Debug** to attach to the running app selected in Activity, or **Run with debugger** to build the selected scheme and launch it paused. A paused run uses the selected build configuration and the scheme’s [launch arguments and environment variables](#launch-arguments-and-environment-variables). Both work on simulators and the Mac. Debugging physical devices isn't supported yet.

LLDB takes over the same terminal. Set breakpoints, then type `continue`. To leave the app running, type `process detach` and then `quit`. When LLDB exits, lazyxcode redraws the workspace. If LLDB couldn't attach, the Output pane shows the error.

### Launch arguments and environment variables

Press `e` in Local mode to edit the selected scheme’s Run settings. In the editor, press `a` to add an argument or `e` to add a variable such as `MODE=preview`. An argument row can include a flag and its value, such as `-name "Test User"`. Use quotes to keep spaces together.

Use the arrows to select a row, Space to turn it on or off, Enter to edit, and `x` to remove it. While typing, Ctrl-U clears the line, Enter saves, and Esc cancels. Press Esc to close the list, then `r` to run.

The Build pane shows **Overrides** when you’ve changed launch settings. lazyxcode saves edits in plain text in its local state for this project and scheme and leaves the `.xcscheme` file untouched. If you switch to a revision that omits a row, its edits apply again when the row returns. Press `R` in the list to discard all edits, including those for missing rows, and use the scheme defaults again.

### Build, run, or test on every save

Press `w` and choose what lazyxcode does when a file in the project changes: **Build**, **Build and run**, or **Test**, which runs the same tests as the latest test run of the selected scheme, with the same repetition mode, or all tests once if there's none. Choose **Off** to stop. Watch mode is off until you turn it on, and lazyxcode remembers the choice for each project.

- The Build pane's title shows the action while watch mode is on, such as `[1] Build · Watch: Test`. Each watched activity uses the configuration shown in the Build pane's **Configuration** row at the time it starts.
- lazyxcode waits until files have been quiet for 500 ms, then starts the action once for all the changes.
- If the activity that watch mode started is still running when another change lands, lazyxcode cancels it, waits for it to stop, and starts again. A run's app quits first.
- Changes under the directory that holds the project or workspace count, including new, deleted, and renamed files. Changes in `DerivedData`, `.git`, `.build`, Xcode's `xcuserdata`, `.DS_Store` files, and files that git ignores don't. Neither do `Package.resolved` and package checkouts in `SourcePackages`, which package actions and Xcode's package resolution write, so a build that resolves packages doesn't start itself again.
- A change during a package action waits for the action to finish, then starts the watched action. Watch mode never cancels a package action.
- It uses the scheme and destination selected when the change lands. A watched run reads that scheme’s current [launch arguments and environment variables](#launch-arguments-and-environment-variables) each time. While Cloud mode is showing, changes start nothing.
- Pinned sanitizers apply to every activity that watch mode starts. Sanitizers chosen without pinning apply only to the next activity, whether you or watch mode starts it. A save that cancels that activity starts the next one without them, so pin sanitizers to keep them across saves. See [Run with sanitizers](#run-with-sanitizers).

From a shell, `lazyxcode build --watch` and `lazyxcode test --watch` do the same. See [Build, run, and test from a shell](#build-run-and-test-from-a-shell).

### Run with sanitizers

Press `:` and type `sanitizer`, or press `t` to open the test picker. Press Enter to toggle **Address Sanitizer** (ASan), **Thread Sanitizer** (TSan), or **Undefined Behavior Sanitizer** (UBSan). ASan and TSan can't run together, so selecting one turns the other off. You can combine UBSan with either.

Sanitizers require a separate build. The header shows which ones apply to your next build, run, or test. Analyze doesn't use them and leaves the selection for the next build, run, or test. Choose **Pin sanitizers for session** to keep using them until you unpin them or quit. Activity keeps the labels for each build even after the toggles reset.

Rerunning failed tests or an individual test from a result bundle uses the original run's sanitizer settings. Your current selection stays available for the next fresh run.

Output highlights reports from the app console and tests and lists them under **Diagnostics**. When the report includes a source location, press `n` to highlight it and Enter to open it in your editor.

### Open diagnostics in your editor

Every compiler diagnostic, test failure, and other `file:line` location in the Output pane can open in your editor. Press `n` or `N` to highlight the next or previous one, then Enter to open it. Esc clears the highlight.

lazyxcode runs `$VISUAL`, or `$EDITOR` when `$VISUAL` isn't set, through `/bin/sh` the way Git does, so a value with arguments such as `code -w` works. It passes the line in the form each editor expects, and the column when the editor takes one:

| Editor | Arguments |
| --- | --- |
| `vi`, `vim`, `nvim` | `+line file` |
| `nano` | `+line,column file` |
| `emacs`, `emacsclient` | `+line:column file` |
| `hx`, `zed`, `subl` | `file:line:column` |
| `code`, `cursor`, `codium`, `windsurf` | `-g file:line:column` (lazyxcode adds `-g` when it's missing) |
| `mate` | `-l line:column file` |
| `open` | `file`, without the line |
| Any other editor | `+line file` |

A terminal editor such as `nvim` takes over the terminal until you quit it, and then lazyxcode comes back. A GUI editor such as `zed`, `code`, `subl`, or `mate` opens in its own window while lazyxcode stays usable. When neither variable is set, lazyxcode opens the file in Xcode at that line with `xed -l line file`.

Swift Testing names a failing file without its directory. lazyxcode looks for that file in the project directory, and leaves the location unlinked when no file or more than one file has that name.

In terminals that support OSC 8 hyperlinks, each location is also a link to the file, so you can Cmd-click it. lazyxcode writes links when `TERM` names a terminal with hyperlink support, such as `xterm-256color`, `xterm-ghostty`, `xterm-kitty`, `wezterm`, or `tmux-256color`, and plain text everywhere else.

### Reset the app without rebuilding

To test onboarding or a first launch again, press `a` in Local mode. These actions work on the selected scheme, destination, and configuration, and reuse the app lazyxcode last built for them:

| Action | What it does | Destinations |
| --- | --- | --- |
| Relaunch | Quits the installed app and launches it again | Simulator, device, Mac |
| Reinstall | Uninstalls the app, which deletes its data, then installs and launches the last build | Simulator, device |
| Uninstall | Removes the app and its data | Simulator, device |
| Show and copy app data folder | Shows the folder with the app's Documents, Library, and tmp, and copies its path | Simulator |
| Erase simulator | After you confirm, shuts the simulator down and erases all its content and settings | Simulator |

- Relaunch and Reinstall use the current [launch arguments and environment variables](#launch-arguments-and-environment-variables) for the selected scheme.
- Relaunch and Reinstall run in Activity like a run, with the app's console in Output, and say that a build is required when there is no build of the scheme for that destination, or its DerivedData has been cleared.
- Uninstall stops this scheme's run on that destination first. Uninstalling and finding the data folder need a booted simulator, so lazyxcode opens the simulator first.
- You can't erase a simulator while a build, run, test, or screen capture is using it. Until erasing ends, builds, runs, tests, screenshots, recordings, simulator actions, and command-line or MCP requests can't start on it. Erasing is also in the Devices window: press `d`, then Enter on a simulator.

### When the app crashes

When an app that lazyxcode runs on a simulator or the Mac crashes, the run shows as `CRASH` in Activity, and the Output pane adds a **CRASH** section after the app's console output:

```
CRASH
  EXC_BREAKPOINT (SIGTRAP)
  Termination: Namespace SIGNAL, Code 5, Trace/BPT trap: 5
  Thread 0 crashed (com.apple.main-thread):
    1  libswiftCore.dylib  _assertionFailure(_:_:file:line:flags:) + 196
  ▸ 2  App.debug.dylib     closure #1 in ContentView.body.getter at ContentView.swift:9
  Crash report: ~/Library/Logs/DiagnosticReports/App-2026-12-19-025934.ips
```

- Frames in your app's own binaries are marked `▸` and highlighted. When lazyxcode knows a frame's source line, `n` highlights it and Enter opens it in your editor, like a diagnostic.
- Press `Y` to copy the crash report's path, to open it in Console or attach it to a bug. `i` shows it too.
- After an app exits on its own, lazyxcode looks in `~/Library/Logs/DiagnosticReports` for a crash report of that run: the same bundle ID, a process started after the run launched it and before the app ended, and the app built for that simulator or Mac. A simulator doesn't report how its app exited, so lazyxcode waits up to 5 seconds for a report before it counts the exit as normal. When a signal stopped a Mac app that `lazyxcode run` started, it waits up to 10 seconds, and without a report it shows the signal, such as `signal 11 (SIGSEGV)`, and says that no report was found. Signals that quit an app, such as SIGTERM, SIGINT, SIGHUP, and Force Quit's SIGKILL, count as a crash only when a report appears, and lazyxcode waits 5 seconds for one.
- lazyxcode symbolicates your app's frames with `atos` against the build in DerivedData, or its dSYM, and only when the binary's UUID matches the one that crashed. Frames it can't resolve keep the names in the report.
- An uncaught Objective-C exception shows its name and reason and the backtrace where it was thrown.
- Stopping a run with `x` or Ctrl-C isn't a crash. Physical devices keep their crash reports until they sync with a Mac, so lazyxcode doesn't look for them.

### Archive and export

Press `A` to archive the selected scheme, or to export an archive that lazyxcode made. Exporting never uploads. Upload the file with Transporter or Organizer when you're ready.

1. Choose a device or My Mac as the **Target**. Archive and export aren't available while a Simulator is the Target, because a Simulator build can't be signed for distribution.
2. Press `A` and choose **Archive**. The archive runs as an activity with the same concise output as a build, and code signing errors, such as a missing team, profile, or certificate, appear under DIAGNOSTICS.
3. Press `A` again. Archives are listed newest first with their scheme, version, build number, and date. Choose one to export.
4. Choose a method, **App Store Connect**, **Ad hoc**, **Development**, or **Developer ID**, or an export options plist from the project.
5. When the export finishes, the Output pane shows the exported file's path. Press `Y` to copy it, or Enter on the export in Activity to copy it or show it in Finder.

- An archive of a device's scheme builds for every device of its platform, such as `generic/platform=iOS`, with the scheme's Archive configuration, usually Release, which the archive menu names. The configuration chosen in Build, the scheme's launch arguments and environment variables, test options, the debugger, and sanitizers never apply to an archive or export. lazyxcode saves it in Xcode's default Archives folder, `~/Library/Developer/Xcode/Archives`, where Organizer lists it too. lazyxcode lists the archives it made for the project that still exist. Sanitizers chosen for the next build stay chosen.
- A method exports with automatic signing, using only the certificates and profiles already on this Mac. Unlike Organizer, lazyxcode doesn't pass `-allowProvisioningUpdates`, so Xcode never creates a certificate or changes your team's profiles. If an export can't be signed, the Output pane says how to fix it: install the distribution certificate and the profiles for the method you chose, such as with **Download Manual Profiles** in Xcode > Settings > Accounts, or export with an options plist that names them and sets `signingStyle` to `manual`.
- Export options plists are the plists in the project's directory, up to four folders down, that set `method`, such as `ExportOptions.plist`. Hidden folders, `Pods`, `Carthage`, `build`, and `DerivedData` are skipped.
- When a project's plist sets `destination` to `upload`, lazyxcode exports with `export` instead and says so in the raw log.
- The exported `.ipa`, `.app`, or `.pkg` is kept with the activity's results, next to Xcode's export logs, until the activity leaves the history. Copy it somewhere else to keep it.
- `lazyxcode last --json` reports an archive's `archivePath`, and an export's `archivePath` and the `exportedPath` of the file it wrote.

### Analyze with the static analyzer

Press `z`, or choose **Analyze** from the `:` menu, to run the selected scheme's analyze action for the selected destination. It shows in Activity as `Analyze`, and the Output pane lists the compiler's diagnostics under **DIAGNOSTICS** and the analyzer's issues under **ANALYZER ISSUES**, each with its file, line, column, checker, and message:

```
ANALYZER ISSUES (3) · 1 new, 2 unchanged, 1 resolved
  new       main.c:12:14 · core.DivideZero — Division by zero
  unchanged main.c:6:10 · deadcode.DeadStores — Value stored to 'p' during its initialization is never read
  unchanged main.c:17:14 · core.UndefinedBinaryOperatorResult — The left operand of '+' is a garbage value
  resolved  main.c:10:5 · deadcode.DeadStores — Value stored to 'unused' is never read
```

- When the scheme has an earlier analysis that succeeded, each issue is marked `new` or `unchanged` against it, new ones first, and the issues it no longer finds are listed as `resolved`. An issue is unchanged when the earlier analysis found the same message in the same file, even on another line, so editing above an issue doesn't make it new. The first analysis of a scheme lists its issues without marks.
- Press `n` to highlight an issue and Enter to open it in your editor, as with a diagnostic. Resolved issues aren't linked, because their lines may have changed.
- lazyxcode reads the issues from the `.xcresult` bundle it keeps for each analysis, and each checker's name from the log. Each analysis analyzes every file again, without recompiling, because Xcode leaves the files it skips out of the result bundle.

### Unified log

Apps that log with `Logger` or `os_log` print nothing to the console, so those messages don't appear in the app's output. Select a run in Activity and press `u` to see them in the Output pane instead. Press `u` or `v` to go back to the output.

- Each line shows the time, level, `[subsystem:category]`, and message. Errors appear in the terminal theme's warning color and faults in its error color. Debug messages are dimmed.
- Press `f` for filters: a minimum level (debug, info, default, error, or fault), one subsystem, and one category. Subsystems and categories are offered from the messages received so far. lazyxcode saves the filters for each project.
- The log streams from when you open the view until the app exits, through `log stream`, run with `xcrun simctl spawn` on a simulator. While the view is closed, nothing streams. When the view is open as a run starts, or **Stream every run of this project** is on in the filters, lazyxcode starts the stream before it launches the app, waiting up to 3 seconds for it, so startup messages aren't missed. With that setting on, lazyxcode streams each run's unified log while its app runs, whether the view is open or not.
- The view shows the newest 2,000 messages that match the filters. It keeps the newest 5,000 messages of each run, so a wider filter can bring back older ones, and it keeps the messages of the last few runs after their apps exit.
- On a Mac, a run that lazyxcode opens ends at once, but the unified log streams until the app quits. It shows only the app that the run built, not another copy of it, such as a release build in /Applications.
- Physical devices don't have a unified log view. Their app console output still appears in the output. Use Console.app to read a device's unified log.

### Build, run, and test from a shell

`lazyxcode build`, `lazyxcode run`, `lazyxcode test`, and `lazyxcode analyze` work without the TUI, so scripts and coding agents can check their changes the way you do. They use the scheme, destination, and configuration saved for the project in the current directory, the same DerivedData, so a build after one in lazyxcode is incremental, and the same concise output. Each one is added to the project's Activity history, which lazyxcode shows the next time it opens the project.

```sh
lazyxcode build                                   # saved scheme and destination
lazyxcode run --arg -Debug --env MODE=preview     # for this run only
lazyxcode run                                     # streams app output until the app exits or you press Ctrl-C
lazyxcode test --only AppTests/LoginTests         # one test target, class, or test; repeat for more
lazyxcode build --scheme App --destination "iPhone 16"
lazyxcode run --configuration Release             # one run in Release; the saved choice stays
lazyxcode test --repeat 10 --relaunch             # run each test 10 times, restarting between runs
lazyxcode test --until-failure --only AppTests    # stop each test at its first failure (up to 100 runs)
lazyxcode test --retry 2                          # retry failures twice after the initial attempt
lazyxcode test --json                             # one JSON document for tools
lazyxcode test --watch                            # test now and again after each change, until Ctrl-C
lazyxcode analyze                                 # analyzer issues, marked new, unchanged, or resolved
```

- For `run`, each `--arg <value>` appends one argument to the saved launch settings. Each `--env KEY=VALUE` sets or replaces a variable. Repeat either option for more. These flags apply to one run only.
- `--watch`, for `build` and `test`, builds or tests at once and again each time files in the current directory change, with the same 500 ms wait, ignored files, and cancelling of an activity still running as [watch mode](#build-run-or-test-on-every-save). `test --watch` runs the tests that `--only` names, or all of them, each time with the same `--repeat`, `--retry`, or `--until-failure` mode. It prints a line naming the changed file before each one and runs until you press Ctrl-C, which exits with status 130. It can't be combined with `--json`. `--scheme`, `--destination`, and `--configuration` apply to every build or test it starts.
- `--scheme <name>` and `--destination <udid|name>` override the saved choices for one command without changing them. A name such as `iPhone 16` picks the newest OS; add it, as in `"iPhone 16 (18.4)"`, to choose another.
- `--configuration <name>` does the same for the build configuration. It must be one of the project's configurations; otherwise the command lists them and exits with status 2. A saved configuration that the project no longer has, as after switching branches, is reported the same way, and lazyxcode won't build with it until you choose again. Without a saved configuration, `build` and `run` use the scheme's Run configuration and `test` its Test configuration, as Xcode does. `analyze` always uses the scheme's Analyze configuration, unless you pass `--configuration`.
- The output lists one row per build phase with its time, then each diagnostic once as `path:line:col: severity: message`, then failed tests and the paths to the log and, when there is one, the result bundle or the app that `run` launched.
- Choose one of `--repeat N`, `--until-failure`, or `--retry N`. Add `--relaunch` to restart the app between iterations. Repeated tests share one result bundle. A test that passes on retry is still listed as flaky.
- `--json` prints the status, configuration, duration, build phases, diagnostics, test counts, failed tests with their failure messages, and the paths to the log, `.xcresult`, and built app. During `run`, app output goes to stderr so stdout stays valid JSON.
- `analyze` lists the analyzer's issues after the compiler's diagnostics, each as `path:line:col: warning: message [checker]`, marked `new`, `unchanged`, or `resolved` when the scheme has an earlier analysis. See [Analyze with the static analyzer](#analyze-with-the-static-analyzer). In JSON, `diagnostics` has only the compiler's, and `analysis` has `baseline` (the earlier analysis's `id` and `startedAt`, when there is one), `counts` (`total`, `new`, `unchanged`, `resolved`), `issues`, and `resolved`. Each issue has `file`, `line`, `column`, `checker`, `category`, `message`, and `change`. Issues don't change the exit status.
- When `test` can't build the app or its tests, it reports a build failure (`build_failed` in JSON) with the compiler errors and no test counts.
- When `run` ends, lazyxcode quits the app. Stopping a running app with Ctrl-C or SIGTERM counts as success.
- When the app crashes, `run` prints the exception, the crashed thread's stack with your frames marked `▸` and their `path:line`, and the crash report's path, and exits with status 1. In JSON, `status` is `crashed` and `crash` has the details. See [When the app crashes](#when-the-app-crashes).
- The exit status is 0 on success, 1 when the build, tests, or run fail, 2 for a usage error, and 130 when interrupted before the app starts.
- If no destination is saved and none is given, the command lists the available destinations and exits with status 2. Choose one with `--destination`, or once in lazyxcode.

#### When lazyxcode is open

If lazyxcode is open in the same directory, `build`, `run`, `test`, and `analyze` run inside it instead of on their own. You can watch an agent's build, read its output, and stop it from your own window, and the two of you never build the same scheme and destination at once.

- The activity appears live in Activity, marked `[cli]`, or `[mcp]` for the `build`, `run`, and `test` tools of `lazyxcode mcp`. The command still prints the same output, or `--json` document, and exits with the same status.
- Press `x` on the activity to cancel it. The command then exits with status 130, or 0 for a `run` whose app had started. Ctrl-C in the command cancels the activity in the window, too.
- Quitting lazyxcode cancels the activities that commands started in it.
- While Cloud mode is showing, the activity runs out of sight. Press `m` to return to it.
- `--standalone` runs the command on its own even when lazyxcode is open. With no window open, or one that has crashed or is suspended, the command runs on its own without an error.

Commands reach the window through a Unix socket that only your user can read or write, under `$XDG_STATE_HOME/lazyxcode/sockets`. A socket path is limited to 103 bytes, so when that directory is too deep, the socket goes in `lazyxcode-<uid>` in your temporary directory instead (`getconf DARWIN_USER_TEMP_DIR`).

### Read results and app output from a shell

These commands read the project's Activity history, so they see what lazyxcode and the commands above ran. Use them to get a build's errors or a test run's failures again without rerunning it.

```sh
lazyxcode last                     # the latest build, run, or test: diagnostics, failed tests, paths
lazyxcode last --kind test --json  # the latest test run as JSON
lazyxcode last --kind analyze      # the latest analysis, compared with the one before it
lazyxcode activities               # recent activities with their IDs, newest first
lazyxcode last --id 1875FC7F       # one activity, by ID or the start of one
lazyxcode logs --lines 50          # the end of the latest run's app console output
lazyxcode logs --follow            # stream the running app's output until it exits
lazyxcode logs --follow --unified  # stream the running app's Logger and os_log messages instead
```

- `last` shows the activity's kind, scheme, destination, configuration, status, and duration, then its diagnostics, failed tests with their failure messages, analyzer issues, and the paths to its log and result bundle. `--kind build|run|test|analyze|archive|export` picks the latest of one kind.
- `last --json` prints the same document as `lazyxcode build --json`, including the paths to the log, `.xcresult`, and built app. For a build that lazyxcode ran, it asks Xcode for the app's path. While an activity is still in progress, `status` is `running`, `phase` is its current phase, such as `building`, and `exitCode` is `null`.
- For a run whose app crashed, `status` is `crashed` and `crash` holds `exceptionType`, `exceptionSubtype`, `terminationReason`, `messages`, `crashedThread`, `threadName`, `frames` (each with `index`, `image`, `symbol`, and, when known, `file` and `line`; `inApp` marks your app's own), `reportPath`, and `exitStatus` when lazyxcode saw the signal. `reportPath` is missing when no report appeared.
- `activities --json` lists `--limit` activities (20 by default) with their IDs, status, scheme, configuration, destination, times, and paths.
- `logs` prints the last `--lines` lines (100 by default) of the latest run's app console. `logs --follow` attaches to the app that's running now, whether lazyxcode or `lazyxcode run` started it. If the run is still building, it waits for the app to start. It exits when the app exits. If no run is in progress, it waits up to 15 seconds for one to start, so `lazyxcode run & lazyxcode logs --follow` works, and it never follows an earlier run that has already finished. During those 15 seconds, a run that starts takes over from the one it follows. A Mac app that lazyxcode opens runs on its own as usual, and its output is recorded until it quits. Stopping the run in lazyxcode stops the recording and leaves the app open. Until the app quits or runs again, its later output goes to a `lazyxcode-app-*.log` file in your temporary directory. Running a macOS app again quits a copy that an earlier run left open from the same DerivedData, so the new build opens.
- `logs --follow --unified` streams the running app's unified log, in the same format as the unified log view, from when the command starts until the app exits. It picks and waits for a run the same way `logs --follow` does, so `lazyxcode run & lazyxcode logs --follow --unified` works, and it starts streaming once the app launches. The one earlier run it follows is a Mac app's whose app lazyxcode opened and is still open. A run that starts in the first 15 seconds takes over from it. It uses the project's saved filters. `--level <level>`, `--subsystem <name>`, and `--category <name>` override them for one command, and `all` clears a subsystem or category filter. It works on simulators and the Mac. For an app on a physical device, it says so and exits with status 1.
- When nothing matches, such as `last --kind test` before any test run or `logs --follow` with no running app, the command prints why and exits with status 1. With `--json`, it prints `{"status": "not_found", ...}`. A usage error exits with status 2.

### List schemes and destinations

`lazyxcode schemes` lists the project's shared schemes, and `lazyxcode destinations` lists the simulators, devices, and Macs Xcode can build a scheme for now, with the UDIDs and names that `--destination` accepts. The saved choice is marked with `*`. Add `--scheme <name>` to `destinations` for a scheme other than the saved one, and `--json` to either for one JSON document.

### Build settings

Press `s` to open the Build settings view. It lists the settings Xcode resolves for the selected scheme and destination, grouped by target, in the configuration chosen in Build, or else the one the scheme builds with. lazyxcode asks Xcode in the background, so you can close the view and keep working while it loads, and it keeps the answer for the session.

- Type to filter by setting name or value, ignoring case. `Ctrl-U` clears the filter.
- Enter copies the highlighted setting as `NAME = value`.
- `Tab` shows another configuration, or compares the shown settings with another configuration or destination. A comparison lists only the settings that differ in each target, with both values.
- `Ctrl-R` asks Xcode again, as after you edit the project.

From a shell, `lazyxcode settings` prints the same settings for the saved scheme, destination, and configuration as `NAME = value` lines under each target's name:

```sh
lazyxcode settings --filter deployment_target
lazyxcode settings --target App --filter sign --json
```

`--target` keeps one target, and `--filter` the settings whose name or value contains the text. `--scheme`, `--destination`, and `--configuration` choose other than the saved scheme, destination, and configuration, and an unknown configuration is reported with the project's list, as for `build`. With `--json`, it prints one JSON document with each target's settings as an object.

### Use lazyxcode from an MCP agent

`lazyxcode mcp` starts a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio for the project in the current directory, so an agent can build, run, and test through typed tools instead of a shell. Its tools are `build`, `run`, `test`, `last`, `activities`, `schemes`, and `destinations`. Each returns the JSON document that the matching `lazyxcode <command> --json` prints, and shares the saved choices, DerivedData, and Activity history with lazyxcode.

Add it to Claude Code from your app's directory:

```sh
claude mcp add lazyxcode -- lazyxcode mcp
```

For other agents, add it to the MCP configuration. Use `--directory` when the agent doesn't start servers in your app's directory:

```json
{
  "mcpServers": {
    "lazyxcode": {
      "command": "lazyxcode",
      "args": ["mcp", "--directory", "/path/to/your/app"]
    }
  }
}
```

- `build`, `run`, and `test` take optional `scheme` and `destination` arguments, like `--scheme` and `--destination`. `test` takes `only`, a list of test targets, classes, or tests. `last` takes `kind` or `id`, and `activities` takes `limit`.
- While they work, `build`, `run`, and `test` send progress notifications with the current step and the app's output. Cancelling a call stops the build, run, or test, the way Ctrl-C does.
- `run` and `last` report a crashed run's `crash`, as `lazyxcode run --json` and `last --json` do, so an agent can go straight to the crashing line.
- `run` waits until the app exits. Pass `stopAfter` with a number of seconds to quit the app that long after it starts, counted from its first console output so a slow launch doesn't use up the time. Its result adds the end of the app's console output, as `console` and as a second text block.
- The server runs one `build`, `run`, or `test` at a time. A second call waits until the first finishes.
- A failed build or test, or a usage error, sets `isError` on the result. The JSON says what went wrong.

### Code completion in your editor

Editors that use [sourcekit-lsp](https://github.com/swiftlang/sourcekit-lsp), such as Neovim, Helix, Zed, and VS Code, can get completion, go to definition, and diagnostics for the scheme and destination selected in lazyxcode, including imports from Swift packages and the project's other targets. To set it up, run this from your app's directory, or choose **Set up editor completion** from the `:` menu:

```sh
lazyxcode lsp setup
```

This writes `buildServer.json` in that directory, and sourcekit-lsp then starts `lazyxcode bsp` as its build server. lazyxcode writes the file only when you ask. Restart the language server, or reopen the editor, for it to take effect.

- `buildServer.json` holds this Mac's path to lazyxcode, so add it to `.gitignore`.
- The arguments come from lazyxcode's builds. Until the selected scheme has been built for the selected destination's platform, the editor shows "lazyxcode: build needed for completion". Build in lazyxcode, or run `lazyxcode build`.
- The editor follows each build and each change of scheme or destination, with no new setup. Simulators of one platform share a build's arguments.
- A file added to the project gets arguments after the next build.
- `lazyxcode lsp setup` won't replace a `buildServer.json` that starts another build server, such as xcode-build-server, unless you pass `--force`.

### Swift packages

In Local mode, press `p` or choose **Packages** from `:` to see each repository and its pinned version or revision in the selected project's or workspace's `Package.resolved`. Press Enter to choose an action.

- **Resolve packages** asks Xcode to fetch missing dependencies and resolve the package graph.
- **Resolve strictly** requires an existing `Package.resolved` and fails if Xcode can't use those pins.
- **Update packages** asks for confirmation, resolves the newest versions allowed by the project, and lists added, removed, and changed pins. A failed or cancelled update restores the original file.
- **Reset package cache** asks for confirmation, removes the `SourcePackages` checkout in this project's primary lazyxcode DerivedData slot, and resolves again. Xcode's global caches and other projects are left alone.

Each action appears in Activity. Press `x` to cancel or `p` to read the pins again.

### Simulators and devices

Press `d` to open the Devices window. It lists every simulator and physical device Xcode knows about.

- `/` filters by name, OS, kind, or state.
- Enter opens actions for the highlighted device, like opening a simulator, erasing it, or making it the build target.
- `p` pins the highlighted device to the top of the list, marked with `★`, or unpins it. Pins apply to every project and are remembered by device UDID. A pinned device that is unplugged or deleted drops out of the list, and comes back to the top if it reappears.
- `n` creates a simulator from an installed runtime. If no runtimes are listed, install one in Xcode > Settings > Components.

#### Simulator actions

Enter on a booted simulator in the Devices window also offers these actions. They're in the `:` menu too, under `Simulator:`, where they act on the selected build target. Without a simulator target, the `:` menu still lists them and says to choose one.

- **Open URL** opens a URL, such as a deep link or a universal link, on the simulator. It offers the 10 URLs used most recently in this project.
- **Send push** sends a payload file to the selected scheme's app. It offers the project's `.apns` and `.json` files, leaving out build output, dependencies, asset catalogs, hidden folders, and links to files outside the project. The payload needs an `aps` key and must be 4 KB or less. You can also enter a path, relative to the project folder.
- **Permissions** grants, revokes, or resets a privacy service for the app: location, photos, contacts, calendar, reminders, camera, microphone, media library, motion, Siri, or all of them. A change can quit the app if it's running. simctl can't change the notification permission, so the menu explains how to reset it instead.
- **Location** sets the simulated location to a coordinate entered as `latitude,longitude`, and offers the 10 coordinates used most recently in this project.
- **Appearance** switches the simulator to light or dark mode.

Each action first checks that the simulator is booted. Send push and Permissions also check that the app is installed on it. The app is the one the selected scheme last ran on that simulator in the selected configuration, or the one its build settings name for them. Recent URLs and coordinates are saved in lazyxcode's preferences for each project.

### Screenshots and recordings

Boot a simulator or connect a device. Press `:` and choose **Screenshot** or **Record** for the current build target. To capture a different screen without changing the target, press `d`, highlight the device, then press Enter for the same actions. On a simulator, wait for **Recording** before starting your reproduction. Choose **Record** again or press Esc on the recording to stop and save. Output shows the PNG or MP4 path. Press `y` to copy it.

Toggle **Clean status bar** in either menu to show 9:41, full battery and full signal during captures for this session. After each capture, lazyxcode clears the status bar overrides, including any you set manually. Physical devices require an Xcode and device that support `devicectl device capture` and, for clean captures, `devicectl device simulate statusBar`.

From the project directory, `lazyxcode screenshot` or `lazyxcode screenshot --clean` saves a PNG of the target you selected in lazyxcode and prints its absolute path. Set `LAZYXCODE_CAPTURE_DIR` before starting lazyxcode to change the folder for both the terminal UI and the command.

### Xcode Cloud

Cloud mode needs an App Store Connect team API key. Create one in App Store Connect under **Users and Access › Integrations › App Store Connect API**, and download its `AuthKey_<key id>.p8` file. A key with the Developer role can read Xcode Cloud builds.

Press `m` to switch to Cloud. The first time, lazyxcode asks for the key file, the key ID, and the issuer ID. You can drag the file into the terminal. lazyxcode checks the key with App Store Connect, then saves the private key in your login keychain and the two IDs in `~/.local/state/lazyxcode/cloud-account.json`. After that it no longer reads the `.p8` file and offers to move it to the Trash. App Store Connect lets you download a key only once, so keep a copy in a password manager if you need it elsewhere.

To use another key or remove the saved one, press `:` in Cloud mode and choose **Change App Store Connect key** or **Remove App Store Connect key**. Removing the key doesn't revoke it in App Store Connect. When you install a new lazyxcode build, macOS may ask once whether lazyxcode can use the keychain item.

Then choose a product and workflow. The list and the selected build's summary refresh every 15 seconds while a build is active, and every minute otherwise. If App Store Connect can't provide part of a build, such as its artifacts, the summary says so and shows the rest. Cloud mode only reads data. It can't start, cancel, or rerun builds. lazyxcode never writes the key or its tokens to a file.

The selected build’s summary appears while details load. Pending actions show as `WAIT` until they start. If loading fails or you cancel it, press `r` to retry.

For CI or scripts, set the key with environment variables instead. When any of these is set, lazyxcode uses them and ignores the saved key:

```sh
export LAZYXCODE_ASC_ISSUER_ID="<issuer id>"
export LAZYXCODE_ASC_KEY_ID="<key id>"
export LAZYXCODE_ASC_PRIVATE_KEY_PATH="$HOME/.private_keys/AuthKey_<key id>.p8"
```

lazyxcode warns if other users can read that key file.

### Choosing an Xcode

lazyxcode uses whichever Xcode `DEVELOPER_DIR` or `xcode-select` points to.

## Keybindings

Press `?` in the app for the full list.

| Key | Action |
| --- | --- |
| `1` `2` `3` | Focus Build, Activity, Output |
| `Tab` / `Shift-Tab` | Cycle panes |
| `↑` `↓` / `j` `k` | Move or scroll |
| `g` / `G` | Jump to top / bottom and follow output |
| `PgUp` / `PgDn` | Move ten rows |
| `Enter` | Choose, open results, or open the highlighted location in your editor |
| `Esc` | Back, cancel, or clear the highlight |
| `n` / `N` | Highlight the next / previous diagnostic or test failure in Output |
| `b` | Build |
| `r` | Build and run (refresh runs in Cloud mode) |
| `t` | Run tests |
| `A` | Archive, or export an archive |
| `e` | Edit launch arguments and environment variables in Local mode |
| `w` | Watch files: build, run, or test after each save |
| `z` | Analyze with the static analyzer |
| `x` | Cancel the selected activity |
| `c` | Clear this project's or other projects' DerivedData |
| `R` | Reload schemes and destinations |
| `d` | Simulators and devices |
| `p` | Packages (pin or unpin a device in Devices) |
| `s` | Search and compare build settings |
| `v` | Toggle concise / raw output |
| `u` | Unified log of the selected run |
| `f` | Unified log filters |
| `y` | Copy output |
| `Y` | Copy the crash report path of a crashed run, or the path of an archive or exported file |
| `[` / `]` | Older / newer raw log page |
| `o` | Open the project in Xcode |
| `i` | Show log, result, and project paths |
| `m` | Switch Local / Cloud |
| `L` | Load older Cloud runs |
| `a` | Relaunch, reinstall, or uninstall the app, show its data folder, or erase the simulator (download a Cloud artifact in Cloud mode) |
| `:` | Search actions |
| `?` | Help |
| `q` / `Ctrl-C` | Quit |

The terminal must be at least 44×10. Below 80 columns, the panes become tabs.

Colours come from the terminal's theme. In terminals that report light/dark changes, such as Ghostty, lazyxcode follows a switch without a restart.

In terminals that support the [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501) and [Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume) (OSC 7577), such as Rex, lazyxcode reports build, test, and prompt state and registers how to resume the current project directory.

## Troubleshooting

- **The package won't compile.** Check `swift --version`. Building lazyxcode requires Swift 6.4.
- **Discovery or builds fail.** Check `xcode-select -p` and `xcodebuild -version`. Select a full Xcode install rather than the Command Line Tools, make sure the scheme is shared, and install a compatible simulator runtime. Then press `R`.
- **Schemes or destinations keep loading.** After 15 seconds, the status line says how long Xcode has taken and what it may be waiting for. If git is waiting to sign in, macOS may be showing a keychain prompt on that Mac's own screen, which you can't see over SSH. Other package fetches wait behind it. To avoid the prompt for GitHub, have git use only `gh`: add an empty `helper =` line before `helper = !gh auth git-credential` under `[credential "https://github.com"]` in your git config.
- **Xcode could not resolve the project's Swift packages.** Press `p`, then Enter, choose **Reset package cache**, and press `R` after it finishes to reload schemes and destinations. If discovery still fails, use File > Packages > Reset Package Caches in Xcode to clear its separate cache. For private packages, check that this Mac can sign in to the repository.
- **A scheme or device is missing.** If the first lookup fails or returns no destinations, lazyxcode keeps your saved choices and retries after two seconds. Opening **Target** during that wait retries immediately. Press `R` to refresh both schemes and destinations. For a project without Swift packages, Xcode can leave out connected devices. lazyxcode then asks it again and waits, so they can take about three seconds longer to appear. lazyxcode never selects a physical device as the target by itself, so choose it in **Target**.
- **Results or coverage are missing.** Press `i` for the full log path, or `v` to read the raw output.

### Where lazyxcode stores data

| What | Location |
| --- | --- |
| Preferences, history, logs, test results, exported apps | `$XDG_STATE_HOME/lazyxcode` (default `~/.local/state/lazyxcode`) |
| Screenshots and recordings | `$LAZYXCODE_CAPTURE_DIR` (default `$XDG_STATE_HOME/lazyxcode/captures`) |
| DerivedData and Cloud artifacts | `$XDG_CACHE_HOME/lazyxcode` (default `~/.cache/lazyxcode`) |
| Archives | `~/Library/Developer/Xcode/Archives`, where Xcode keeps its own |

lazyxcode keeps the newest 100 activities. `c` clears only this project's managed DerivedData. Xcode's global DerivedData is never touched.

lazyxcode cleans up its DerivedData in the background when it starts and every 6 hours:

- It removes the DerivedData of projects that no longer exist, such as deleted git worktrees. Projects on an unmounted volume are kept.
- It removes DerivedData unused for 14 days, or 2 days for the extra copies made for concurrent builds.
- It keeps the total under 50 GB by removing the least recently used DerivedData first. Set `LAZYXCODE_CACHE_LIMIT` to a number of gigabytes to change the limit, for example `export LAZYXCODE_CACHE_LIMIT=100`.

It never removes DerivedData that a build in any lazyxcode window is using, or that a Mac app you are running opened from. It also keeps the main DerivedData of every project open in a lazyxcode window, such as each git worktree open in its own terminal tab. Open projects still count toward the limit, so if you keep many worktrees open, raise `LAZYXCODE_CACHE_LIMIT`.

The Build pane shows this project's DerivedData out of the total for every project, for example `Cache 7 GB of 18.4 GB`. When the disk has less than 20 GB free, it shows the free space instead, and lazyxcode asks once per session before starting a build. You can clear other projects' DerivedData first, or continue.

To check or clean up the cache without opening a project:

```sh
lazyxcode cache status       # DerivedData per project, last use, and free disk space
lazyxcode cache prune        # apply the cleanup rules above now
lazyxcode cache clear        # clear DerivedData for the project in this directory
lazyxcode cache clear --all  # clear DerivedData for every project
```

## Contributing

Issues and pull requests are welcome. For larger changes, open an issue first so we can agree on the approach.

```sh
swift build
swift run lazyxcode --snapshot   # render a sample workspace without Xcode
make check                       # formatting, tests, build, and CLI checks
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the project layout, the slower smoke tests, and PR guidelines. Maintainers can find the release process in [RELEASING.md](RELEASING.md).

## License

[MIT](LICENSE) © Rigby Works.

The Braille spinner frames are adapted from [throbber-widgets-tui](https://github.com/arkbig/throbber-widgets-tui) under the [zlib license](LICENSES/throbber-widgets-tui.txt).
