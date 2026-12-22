#!/usr/bin/env python3
"""Exercise the real Swift-TUI runtime with isolated state in a disposable PTY."""
import base64
import codecs
import fcntl
import hashlib
import json
import os
import pathlib
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
import uuid

class TerminalScreen:
    """Decode the cursor/erase operations emitted by the real terminal renderer."""
    def __init__(self, width, height):
        self.width, self.height = width, height
        self.rows = [[" "] * width for _ in range(height)]
        self.x = self.y = 0
        self.pending = ""
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")

    def feed(self, data):
        self.pending += self.decoder.decode(data)
        text, i = self.pending, 0
        while i < len(text):
            c = text[i]
            if c == "\x1b":
                if i + 1 == len(text):
                    break
                if text[i + 1] == "[":
                    end = i + 2
                    while end < len(text) and not ("@" <= text[end] <= "~"):
                        end += 1
                    if end == len(text):
                        break
                    raw, command = text[i + 2:end], text[end]
                    if not raw.startswith(("?", ">", "=")):
                        values = [int(v) if v.isdigit() else 0 for v in raw.split(";")]
                        n = values[0] or 1
                        if command in "Hf":
                            self.y = min(self.height - 1, n - 1)
                            self.x = min(self.width - 1, (values[1] or 1) - 1 if len(values) > 1 else 0)
                        elif command == "A": self.y = max(0, self.y - n)
                        elif command == "B": self.y = min(self.height - 1, self.y + n)
                        elif command == "C": self.x = min(self.width - 1, self.x + n)
                        elif command == "D": self.x = max(0, self.x - n)
                        elif command == "G": self.x = min(self.width - 1, n - 1)
                        elif command == "J" and values[0] in (2, 3):
                            self.rows = [[" "] * self.width for _ in range(self.height)]
                        elif command == "K":
                            start = 0 if values[0] in (1, 2) else self.x
                            stop = self.width if values[0] in (0, 2) else self.x + 1
                            self.rows[self.y][start:stop] = [" "] * (stop - start)
                    i = end + 1
                    continue
                if text[i + 1] == "]":
                    end = text.find("\x07", i + 2)
                    st = text.find("\x1b\\", i + 2)
                    if end < 0 and st < 0: break
                    i = end + 1 if end >= 0 and (st < 0 or end < st) else st + 2
                    continue
                i += 2
                continue
            if c == "\r": self.x = 0
            elif c == "\n": self.y = min(self.height - 1, self.y + 1)
            elif c == "\b": self.x = max(0, self.x - 1)
            elif c >= " " and c != "\x7f":
                if self.x >= self.width:
                    self.x = 0
                    self.y = min(self.height - 1, self.y + 1)
                self.rows[self.y][self.x] = c
                self.x += 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1
            i += 1
        self.pending = text[i:]

    def text(self):
        return "\n".join("".join(row) for row in self.rows)


repository = pathlib.Path(__file__).resolve().parent.parent
executable = pathlib.Path(sys.argv[1]).resolve()
width, height = (map(int, sys.argv[2:4]) if len(sys.argv) == 4 else (120, 30))

with tempfile.TemporaryDirectory(prefix="lazyxcode-terminal-") as directory:
    subprocess.run(
        [sys.executable, str(repository / "scripts/create-smoke-project.py"), directory],
        check=True,
    )
    schemes = pathlib.Path(directory) / "Smoke.xcodeproj/xcshareddata/xcschemes"
    (schemes / "SmokeAlt.xcscheme").write_text((schemes / "Smoke.xcscheme").read_text())
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))
    original = termios.tcgetattr(slave)
    resume_token = "test-resume-token-0123456789abcdef"
    environment = dict(
        os.environ,
        TERM="xterm-256color",
        # The colour-scheme step expects 24-bit colours; without this the depth depends on the caller's terminal.
        COLORTERM="truecolor",
        LANG="en_US.UTF-8",
        XDG_STATE_HOME=directory + "/state",
        XDG_CACHE_HOME=directory + "/cache",
        OSC7577_TOKEN=resume_token,
    )
    for key in list(environment):
        if key.startswith("LAZYXCODE_ASC_"):
            del environment[key]
    process = subprocess.Popen(
        [str(executable)], cwd=directory, stdin=slave, stdout=slave,
        stderr=slave, env=environment, start_new_session=True,
    )
    transcript = bytearray()
    screen = TerminalScreen(width, height)
    # Command-line processes started beside the window, stopped in `finally` so none outlives a failure.
    commands = []
    simulator_name = "lazyxcode QA " + uuid.uuid4().hex[:8] if os.environ.get("LAZYXCODE_DEVICE_SMOKE") == "1" else None

    def wait_until(predicate, description, offset=0, timeout=30):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if len(transcript) > offset and predicate():
                return
            ready, _, _ = select.select([master], [], [], 0.1)
            if ready:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                transcript.extend(chunk)
                screen.feed(chunk)
            if process.poll() is not None:
                break
        raise AssertionError(f"Missing {description}:\n{screen.text()}")

    def wait_for(text, offset=0, timeout=30):
        wait_until(lambda: text.decode() in screen.text(), repr(text), offset, timeout)

    def build_value(label):
        rows = screen.text().splitlines()
        for index, row in enumerate(rows[:-1]):
            if row.split("│")[1:2] and row.split("│")[1].strip() == label:
                return rows[index + 1].split("│")[1].strip()
        return ""

    def send(keys, expect):
        offset = len(transcript)
        os.write(master, keys)
        wait_for(expect, offset)

    try:
        wait_for(b"[1] Build")
        os.write(master, b"j")
        wait_until(lambda: build_value("Target").startswith("› "), "target focus during startup", timeout=5)
        os.write(master, b"k")
        wait_until(lambda: build_value("Scheme").startswith("› "), "scheme focus during startup", timeout=5)
        wait_until(lambda: "".join(screen.rows[-2]).strip().startswith("Ready"), "discovery completion")
        # A colour-scheme report (DEC mode 2031) re-probes the colours and redraws with the replies. None of its
        # bytes may act as a key: "?" opens help and "2" switches panes. The report arrives split across reads.
        assert b"\x1b[?2031h" in transcript, "Colour-scheme reports were not enabled"
        before_report = screen.text()
        offset = len(transcript)
        os.write(master, b"\x1b[?99")
        time.sleep(0.05)
        os.write(master, b"7;2n")
        wait_until(lambda: b"\x1b]11;?\x07" in transcript[offset:] and b"\x1b[c" in transcript[offset:],
                   "colour queries after a scheme report", offset, timeout=5)
        offset = len(transcript)
        os.write(master, b"\x1b]10;rgb:0000/0000/0000\x1b\\\x1b]11;rgb:f7f7/f7f7/f7f7\x07\x1b[?62;22c")
        wait_until(lambda: b"48;2;247;247;247" in transcript[offset:] and screen.text() == before_report,
                   "the same screen redrawn with the light background", offset, timeout=5)
        # Keep one live renderer: fresh snapshots cannot catch stale view reuse.
        for scheme in ["SmokeAlt", "Smoke", "SmokeAlt"]:
            send(b"\r", b"Type to filter")
            send(scheme.encode(), scheme.encode())
            send(b"\r", b"Actions")
            wait_until(lambda: build_value("Scheme") == "› " + scheme, "updated scheme in Build", timeout=5)
            os.write(master, b"j")
            wait_until(lambda: build_value("Target").startswith("› ") and build_value("Scheme") == scheme,
                       "focus moving from Scheme to Target without a pane switch", timeout=5)
            os.write(master, b"k")
            wait_until(lambda: build_value("Scheme") == "› " + scheme and not build_value("Target").startswith("› "),
                       "focus moving from Target to Scheme without a pane switch", timeout=5)
        os.write(master, b"j")
        wait_until(lambda: build_value("Target").startswith("› "), "target focus", timeout=5)
        # Exercise the target picker and its asynchronous refresh before menus.
        send(b"\r", b"Destination")
        send(b"Simulator", "/ Simulator".encode())
        def selected_destination_name():
            for row in screen.text().splitlines():
                menu_width = min(76, width - 2)
                left = (width - menu_width) // 2
                menu_row = row[left:left + menu_width]
                if menu_row.startswith("│") and menu_row[1:-1].strip().startswith("› "):
                    return menu_row[1:-1].strip()[2:].split("  ")[0]
            return ""
        wait_until(lambda: bool(selected_destination_name()), "a simulator in the picker")
        chosen_destination = selected_destination_name()
        send(b"\r", b"Actions")
        wait_until(lambda: build_value("Target").startswith("› ")
                   and chosen_destination.startswith(build_value("Target")[2:].rstrip("…")),
                   f"selected simulator {chosen_destination!r} in Build without a pane switch", timeout=5)
        os.write(master, b"k")
        wait_until(lambda: build_value("Scheme") == "› SmokeAlt", "scheme focus after choosing a simulator", timeout=5)
        send(b"c", b"Keep cache")
        os.write(master, b"\x1b")
        wait_until(lambda: "Clear build cache?" not in screen.text(), "cache dialog to close")
        if simulator_name:
            send(b"d", b"[n] New simulator")
            send(b"n", "New simulator · Runtime".encode())
            send(b"iOS", b"/ iOS")
            send(b"\r", b"Device model")
            send(b"iPhone", b"/ iPhone")
            send(b"\r", b"Name:")
            send(b"\x15" + simulator_name.encode(), simulator_name.encode())
            os.write(master, b"\r")
            wait_until(lambda: "New simulator · Name" not in screen.text()
                       and "\u203a " + simulator_name in screen.text(), "created simulator selected", timeout=60)
            os.write(master, b"\x1b")
            wait_until(lambda: "[n] New simulator" not in screen.text(), "devices modal to close")
            send(b"1j\r", b"Destination")
            send(simulator_name.encode(), ("/ " + simulator_name).encode())
            wait_until(lambda: selected_destination_name() == simulator_name,
                       "created simulator available as a build target", timeout=60)
            os.write(master, b"\x1b")
            wait_until(lambda: "Destination" not in screen.text(), "target picker to close")
            print("PASS: simulator created through Devices and found in Target picker", flush=True)
        send(b":", b"Type to filter")
        send(b"help", b"help")
        send(b"\r", b"Navigation")
        # The renderer may reuse unchanged cells in the title. Check new body text.
        send(b"\x1b", b"Choose a scheme")
        # Resize the real runtime and exercise all full-width compact panes.
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 10, 44, 0, 0))
        screen = TerminalScreen(44, 10)
        os.kill(process.pid, signal.SIGWINCH)
        send(b"1", b"Scheme")
        send(b"2", b"No activities yet")
        send(b"3", b"Ready when you are")
        send(b"d", b"[n] New simulator")
        send(b"n", "New simulator · Runtime".encode())
        os.write(master, b"\x1b")
        wait_until(lambda: "New simulator ·" not in screen.text(), "runtime picker to close")
        os.write(master, b"\x1b")
        wait_until(lambda: "[n] New simulator" not in screen.text() and "Ready when you are" in screen.text(),
                   "devices modal to close over Output")
        send(b":", b"Type to filter")
        send(b"\x1b", b"Ready when you are")
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))
        screen = TerminalScreen(width, height)
        os.kill(process.pid, signal.SIGWINCH)
        # Commands from another shell, as a coding agent runs them, go through the open window: the activity shows
        # live with a [cli] marker, and cancelling on either side stops both. Each starts a real xcodebuild, so it
        # is cancelled long before it would finish.
        def command(*arguments):
            child = subprocess.Popen(
                [str(executable), *arguments], cwd=directory, env=environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
            )
            commands.append(child)
            return child
        def stop(child):
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            return child.communicate(timeout=10)
        def finish(child, description):
            # Keep reading the window while the command finishes; a full PTY would stall the window.
            try:
                wait_until(lambda: child.poll() is not None, description, timeout=60)
            except AssertionError as error:
                output, errors = stop(child)
                raise AssertionError(f"{error}\nCommand output: {output!r}\nCommand errors: {errors!r}") from None
            return child.communicate(timeout=5)
        def wait_for_row(text, child):
            try:
                wait_for(text, timeout=60)
            except AssertionError as error:
                output, errors = stop(child)
                raise AssertionError(f"{error}\nCommand output: {output!r}\nCommand errors: {errors!r}") from None
        print("Checking agent commands in the open window", flush=True)
        # Narrow layouts show one pane at a time.
        send(b"2", b"No activities yet")
        build = command("build")
        wait_for_row(b"[cli] Build", build)
        os.write(master, b"x")
        output, errors = finish(build, "lazyxcode build to stop after x in the window")
        assert build.returncode == 130, f"build exited {build.returncode}: {output!r} {errors!r}"
        assert output.startswith(b"Building SmokeAlt on ") and b"Build cancelled after" in output, output
        wait_for(b"STOP [cli] Build")
        print("PASS: x in the window cancels lazyxcode build", flush=True)
        # A build rather than a test, which would boot a simulator that may outlive a failed check.
        interrupted = command("build", "--json")
        wait_until(lambda: screen.text().count("[cli] Build") == 2, "a second [cli] Build row", timeout=60)
        interrupted.send_signal(signal.SIGINT)
        output, errors = finish(interrupted, "lazyxcode build to stop after Ctrl-C")
        assert interrupted.returncode == 130, f"build exited {interrupted.returncode}: {output!r} {errors!r}"
        assert json.loads(output)["status"] == "cancelled", output
        wait_until(lambda: screen.text().count("STOP [cli] Build") == 2, "both builds stopped", timeout=30)
        print("PASS: Ctrl-C in lazyxcode build cancels it in the window", flush=True)
        standalone = command("build", "--standalone", "--scheme", "Missing")
        output, errors = finish(standalone, "lazyxcode build --standalone")
        assert standalone.returncode == 2 and b"no scheme named" in errors, errors
        send(b"m", b"Cloud")
        # Without a key, Cloud mode opens the setup form. Close it, since it would take the "q" that quits as text.
        wait_for(b"Set up Xcode Cloud \xc2\xb7 1 of 3")
        os.write(master, b"\x1b")
        wait_until(lambda: "1 of 3" not in screen.text(), "the setup form to close")
        # SIGCONT must re-report OSC 7577 and force the current OSC 7501 status out again. Let the status settle
        # first, so a report after the signal can only come from the forced re-report.
        osc7501_pattern = re.compile(rb"\x1b\]7501;([^\x07\x1b]+)\x1b\\")
        settle_deadline = time.monotonic() + 5
        previous_count = -1
        while time.monotonic() < settle_deadline:
            count = len(osc7501_pattern.findall(bytes(transcript)))
            if count == previous_count:
                break
            previous_count = count
            quiet_until = time.monotonic() + 0.5
            while time.monotonic() < quiet_until:
                if select.select([master], [], [], 0.05)[0]:
                    chunk = os.read(master, 65536)
                    transcript.extend(chunk)
                    screen.feed(chunk)
        settled_status = osc7501_pattern.findall(bytes(transcript))[-1]
        sigcont_offset = len(transcript)
        os.kill(process.pid, signal.SIGCONT)
        wait_until(
            lambda: b"\x1b]7577;" in transcript[sigcont_offset:]
            and settled_status in osc7501_pattern.findall(bytes(transcript[sigcont_offset:])),
            "OSC 7577 and the current OSC 7501 status re-reported on SIGCONT",
            sigcont_offset,
            timeout=5,
        )
        os.write(master, b"q")
        # Keep draining while it restores the screen; a full PTY blocks writes.
        deadline = time.monotonic() + 10
        while process.poll() is None and time.monotonic() < deadline:
            ready, _, _ = select.select([master], [], [], 0.1)
            if ready:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                transcript.extend(chunk)
        process.wait(timeout=1)
        # Drain any trailing bytes (such as OSC 7577 clear=1 and the quit status) buffered before exit.
        while select.select([master], [], [], 0.05)[0]:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            transcript.extend(chunk)
        assert process.returncode == 0, f"Exit status {process.returncode}"
        assert termios.tcgetattr(slave) == original, "Terminal settings were not restored"
        session_end = transcript[transcript.rfind(b"\x1b[?2031h"):]
        assert -1 < session_end.rfind(b"\x1b[?2031l") < session_end.rfind(b"\x1b[?1049l"), \
            "Colour-scheme reports were not disabled before leaving the alternate screen"
        # Startup asks once and the single report once; nothing else may query the terminal.
        assert transcript.count(b"\x1b]11;?\x07") == 2, "Unexpected colour queries"

        # Verify OSC 7501 (Program Status) and OSC 7577 (Program Resume) reports.
        osc7501 = [m.group(1).decode() for m in re.finditer(rb"\x1b\]7501;([^\x07\x1b]+)\x1b\\", bytes(transcript))]
        assert any("state=idle:app=lazyxcode" in body for body in osc7501), f"Missing OSC 7501 idle: {osc7501}"
        blocked_reports = [body for body in osc7501 if "state=blocked:kind=permission:app=lazyxcode" in body]
        assert blocked_reports, f"Missing OSC 7501 blocked prompt: {osc7501}"
        blocked_fields = dict(pair.split("=", 1) for pair in blocked_reports[0].split(":"))
        assert base64.b64decode(blocked_fields["msg"]).decode() == "Clear build cache?"
        # Quit reports idle; state=clear would erase every record on the terminal, not just ours.
        assert osc7501[-1] == "state=idle:app=lazyxcode", f"Expected OSC 7501 idle on quit, got {osc7501[-1]!r}"
        assert "state=clear" not in osc7501, f"Unexpected OSC 7501 clear: {osc7501}"
        # Reports go out between frames, never inside one of the frame's escape sequences.
        assert not re.search(rb"\x1b\[[0-?]*[ -/]*\x1b\]75(01|77);", bytes(transcript)), \
            "OSC report interrupted a CSI sequence"

        osc7577 = [m.group(1).decode() for m in re.finditer(rb"\x1b\]7577;([^\x07\x1b]+)\x1b\\", bytes(transcript))]
        assert len(osc7577) >= 3, f"Expected OSC 7577 startup, SIGCONT, and clear reports, got {osc7577}"
        last_time = 0
        now_epoch = int(time.time())
        for body in osc7577:
            prefix, sep, mac = body.rpartition(":mac=")
            assert sep == ":mac=", f"Missing trailing mac in OSC 7577: {body}"
            expected = hashlib.sha256(f"{prefix}:{resume_token}".encode()).hexdigest()
            assert mac == expected, f"Invalid OSC 7577 mac for {body}"
            fields = dict(pair.split("=", 1) for pair in body.split(":"))
            assert fields["pid"] == str(process.pid)
            ts = int(fields["time"])
            assert ts >= last_time and abs(now_epoch - ts) <= 60, f"Invalid OSC 7577 time {ts}"
            last_time = ts
            assert ("argv" in fields) ^ ("clear" in fields), f"Report must have exactly one of argv/clear: {body}"
        start_fields = dict(pair.split("=", 1) for pair in osc7577[0].split(":"))
        assert [base64.b64decode(a).decode() for a in start_fields["argv"].split(",")] == [str(executable)]
        decoded_cwd = base64.b64decode(start_fields["cwd"]).decode()
        assert decoded_cwd.startswith("/") and os.path.realpath(decoded_cwd) == str(pathlib.Path(directory).resolve())
        clear_fields = dict(pair.split("=", 1) for pair in osc7577[-1].split(":"))
        assert clear_fields.get("clear") == "1"

        print("PASS: startup focus, agent commands in the open window with cancellation both ways, colour-scheme report redraw, scheme/target selection and focus redraws, cache confirmation, action search, help, compact resize and navigation, Cloud mode, SIGCONT, quit, terminal restoration, OSC 7501/7577")
    finally:
        for child in commands:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        # Anything the window started, such as xcodebuild, must not outlive it and keep CI waiting.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.close(master)
        os.close(slave)
        if simulator_name:
            inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
            for devices in inventory["devices"].values():
                for device in devices:
                    if device["name"] == simulator_name:
                        subprocess.run(["xcrun", "simctl", "delete", device["udid"]], check=True)
            print("PASS: disposable manager simulator cleaned up")

    # Verify SIGTERM preserves the OSC 7577 resume record (MUST NOT send clear=1).
    sig_master, sig_slave = pty.openpty()
    fcntl.ioctl(sig_slave, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))
    sig_process = subprocess.Popen(
        [str(executable)], cwd=directory, stdin=sig_slave, stdout=sig_slave,
        stderr=sig_slave, env=environment, start_new_session=True,
    )
    sig_transcript = bytearray()
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            ready, _, _ = select.select([sig_master], [], [], 0.1)
            if ready:
                try:
                    sig_transcript.extend(os.read(sig_master, 65536))
                except OSError:
                    break
            if b"\x1b]7577;" in sig_transcript and b"[1] Build" in sig_transcript:
                break
        assert b"\x1b]7577;" in sig_transcript, "Missing OSC 7577 report before SIGTERM"
        sig_process.terminate()
        deadline = time.monotonic() + 10
        while sig_process.poll() is None and time.monotonic() < deadline:
            ready, _, _ = select.select([sig_master], [], [], 0.1)
            if ready:
                try:
                    chunk = os.read(sig_master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                sig_transcript.extend(chunk)
        sig_process.wait(timeout=1)
        # Drain any trailing bytes written right before exit so a regressed clear=1 cannot be missed.
        while select.select([sig_master], [], [], 0.05)[0]:
            try:
                chunk = os.read(sig_master, 65536)
            except OSError:
                break
            if not chunk:
                break
            sig_transcript.extend(chunk)
        sig_7577 = [m.group(1).decode() for m in re.finditer(rb"\x1b\]7577;([^\x07\x1b]+)\x1b\\", bytes(sig_transcript))]
        assert len(sig_7577) == 1 and "clear=1" not in sig_7577[0], \
            f"SIGTERM must not clear OSC 7577 resume record: {sig_7577}"
        print("PASS: SIGTERM preserves OSC 7577 resume record without clear=1")
    finally:
        if sig_process.poll() is None:
            sig_process.kill()
            sig_process.wait()
        os.close(sig_master)
        os.close(sig_slave)
