"""Runs `nix build` for the e2e test and shows compact progress instead of its logs.

Usage: e2e-progress LOGFILE nix build --log-format internal-json ...

Reads Nix's JSON log events from stderr and the NixOS test driver's messages inside them,
shows the build and each VM's state, and writes every log line to LOGFILE.
"""

import json
import os
import re
import select
import shutil
import subprocess
import sys
import time

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
SERIAL = re.compile(r"^([\w-]+) # ")
MACHINE = re.compile(r"^([\w-]+): (.*)$")
FINISHED_SUBTEST = re.compile(r"^\(finished: subtest: (.*), in ([\d.]+) seconds\)$")

# Nix activity and result types, see nix's src/libutil/logging.hh.
COPY_PATH, BUILDS, BUILD = 100, 104, 105
BUILD_LOG_LINE, PROGRESS = 101, 105


def drv_name(path):
    return path.rsplit("/", 1)[-1].split("-", 1)[-1].removesuffix(".drv")


def seconds(s):
    return f"{int(s) // 60}m{int(s) % 60:02d}s" if s >= 60 else f"{s:.1f}s"


class Progress:
    def __init__(self, log):
        self.log = log
        self.tty = sys.stderr.isatty()
        self.started = time.monotonic()
        self.builds = {}  # activity id -> derivation name
        self.builds_activity = None
        self.built = self.to_build = 0
        self.copies = set()
        self.test = None  # activity id of the test run
        self.vms = {}  # name -> state
        self.announced = set()  # (vm, state) pairs already printed without a terminal
        self.subtests = []  # [name, duration or None]
        self.failures = []  # the test driver's "!!!" lines
        self.errors = []
        self.warnings = []
        self.drawn = 0

    def elapsed(self):
        return time.monotonic() - self.started

    def event(self, e):
        action, id = e.get("action"), e.get("id")
        if action == "start" and e.get("type") == BUILD:
            name = drv_name(e["fields"][0])
            self.builds[id] = name
            if name.startswith("vm-test-run-"):
                self.test = id
                self.say("built everything; running the test")
        elif action == "start" and e.get("type") == BUILDS:
            self.builds_activity = id
        elif action == "start" and e.get("type") == COPY_PATH:
            self.copies.add(id)
        elif action == "stop":
            self.builds.pop(id, None)
            self.copies.discard(id)
        elif action == "result" and e.get("type") == PROGRESS and id == self.builds_activity:
            self.built, self.to_build = e["fields"][0], e["fields"][1]
        elif action == "result" and e.get("type") == BUILD_LOG_LINE:
            line = ANSI.sub("", e["fields"][0])
            self.log.write(f"{self.builds.get(id, '?')}> {line}\n")
            if id == self.test:
                self.test_line(line)
        elif action == "msg":
            message = ANSI.sub("", e["msg"])
            self.log.write(message + "\n")
            if e["level"] == 0:
                self.errors.append(message)
            elif e["level"] == 1 and "has uncommitted changes" not in message:
                self.warnings.append(message)

    def test_line(self, line):
        if m := SERIAL.match(line):
            self.vms.setdefault(m[1], "booting")
            return
        if line.startswith("!!! "):
            self.failures.append(line[4:])
        elif line.startswith("subtest: "):
            self.subtests.append([line[9:], None])
        elif m := FINISHED_SUBTEST.match(line):
            for subtest in self.subtests:
                if subtest[0] == m[1]:
                    subtest[1] = float(m[2])
                    self.say(f"✓ {m[1]} ({seconds(subtest[1])})")
        elif (m := MACHINE.match(line)) and (m[1] in self.vms or m[2] == "starting vm"):
            self.vm_message(m[1], m[2])

    def vm_message(self, vm, message):
        state = self.vms.get(vm)
        if message == "starting vm":
            state = "booting"
        elif message == "connected to guest root shell":
            state = "up"
        elif message.startswith("(finished: waiting for unit multi-user.target"):
            state = "ready"
        elif message.startswith("(finished: "):
            state = "ready" if state not in (None, "booting") else state
        elif message.startswith(("waiting for", "must succeed: ", "must fail: ")):
            state = message
        self.vms[vm] = state
        if state in ("booting", "ready") and (vm, state) not in self.announced:
            self.announced.add((vm, state))
            self.say(f"{vm}: {state}")

    def say(self, message):
        """A line for logs that aren't a terminal, like CI's."""
        if not self.tty:
            print(f"[{seconds(self.elapsed()):>6}] {message}", file=sys.stderr, flush=True)

    def status(self):
        if self.test is not None:
            return "testing"
        if self.builds:
            names = ", ".join(sorted(set(self.builds.values())))
            done = f" ({self.built}/{self.to_build} done)" if self.to_build else ""
            return f"building{done}: {names}"
        return "copying" if self.copies else "evaluating"

    def draw(self):
        if not self.tty:
            return
        width = shutil.get_terminal_size().columns
        lines = [f"e2e  {seconds(self.elapsed())}  {self.status()}"]
        pad = max((len(vm) for vm in self.vms), default=0)
        lines += [f"  {vm:<{pad}}  {state}" for vm, state in self.vms.items()]
        lines += [f"  {'✓' if d is not None else '…'} {name}" for name, d in self.subtests]
        out = "\x1b[1A\x1b[2K" * self.drawn + "\r\x1b[2K"
        out += "\n".join(line[:width] for line in lines)
        sys.stderr.write(out + "\n")
        sys.stderr.flush()
        self.drawn = len(lines)

    def clear(self):
        if self.tty and self.drawn:
            sys.stderr.write("\x1b[1A\x1b[2K" * self.drawn)
            sys.stderr.flush()
            self.drawn = 0

    def summary(self, ok, log_path):
        self.clear()
        took = seconds(self.elapsed())
        if ok and self.test is None:
            print("✓ e2e passed (cached; nothing changed since the last run)")
            return
        if ok:
            print(f"✓ e2e passed in {took}")
            for name, duration in self.subtests if self.tty else []:
                print(f"  ✓ {name} ({seconds(duration or 0)})")
            return

        print(f"✗ e2e failed after {took}")
        for name, duration in self.subtests:
            print(f"  {'✓' if duration is not None else '✗'} {name}")
        for line in self.failures:
            print(f"  {line}")
        for warning in self.warnings:
            print(warning)
        if self.errors:
            print(self.errors[0])
        if len(self.errors) > 1:
            print(f"(and {len(self.errors) - 1} more errors in the full log)")
        print(f"\nFull log: {log_path}\nRaw output: nix run .#e2e -- --debug")


def main():
    log_path, command = sys.argv[1], sys.argv[2:]
    with open(log_path, "w") as log:
        progress = Progress(log)
        nix = subprocess.Popen(command, stderr=subprocess.PIPE)
        try:
            while True:
                readable, _, _ = select.select([nix.stderr], [], [], 0.5)
                if readable:
                    raw = nix.stderr.readline()
                    if not raw:
                        break
                    line = raw.decode(errors="replace").rstrip("\n")
                    if line.startswith("@nix "):
                        progress.event(json.loads(line[5:]))
                    else:
                        log.write(line + "\n")
                progress.draw()
        except KeyboardInterrupt:
            nix.wait()
            progress.clear()
            sys.exit(130)
        code = nix.wait()
    progress.summary(code == 0, log_path)
    if code != 0 and os.environ.get("CI"):
        with open(log_path) as log:
            print("\n--- full log ---\n" + log.read())
    sys.exit(code)


main()
