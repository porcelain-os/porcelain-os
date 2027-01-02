#!/usr/bin/env python3
"""Boots a Porcelain OS image in a VM and checks that it reaches the desktop.

    boot_test.py --disk disk.raw --out results/ [--image-bytes N]

It logs in at the real login screen, checks that niri and the shell run with the bar and the
dock on screen and that no systemd unit failed, then measures memory, idle work, times and
sizes, and compares them with limits.toml. Last, it opens Settings and checks its window, tries
git and sudo, and gives the password for the sudo mode of Files and uses it.

The image itself is booted unchanged. The test needs a root shell inside: QEMU's command line
passes one as a systemd credential (see systemd.system-credentials(7)), so it exists only in
this VM. Through it the test adds a user with a random password. The VM writes to a snapshot
of the disk, which is gone when it stops.

Runs on Linux with KVM. niri needs a GPU with OpenGL, so the VM gets virtio-gpu, drawn by
the host's OpenGL (Mesa's software renderer in CI, inside Xvfb). That is enough to see that the
desktop is there, but it says nothing about how smooth it is on real hardware.
"""

import argparse
import base64
import gzip
import json
import os
import re
import secrets
import shlex
import socket
import subprocess
import sys
import threading
import time
import tomllib
from pathlib import Path

from PIL import Image, ImageChops, ImageGrab

HERE = Path(__file__).parent
USER = "tester"
WIDTH, HEIGHT = 1920, 1080
BAR_HEIGHT = 30
# The dock's upper edge, from the bottom of the screen (60 px tall, 12 px above the edge).
DOCK_TOP = 72
# The browser sorts its data for about 40 s, the very first time it gets ready after a login.
SETTLE_SECONDS = 60
IDLE_SECONDS = 120
KERNEL_MESSAGE = "porcelain-boot-test-message"


class Failed(Exception):
    """A check that didn't pass. The message says what is wrong with the image."""


def log(message):
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


class Vm:
    """The VM: QEMU, its monitor (QMP) and a root shell inside."""

    def __init__(self, disk, out, more=(), keep=False):
        """With `keep`, what it writes stays on the disk, for the next VM."""
        self.out = out
        self.qmp_path = out / "qmp.sock"
        self.shell_path = out / "shell.sock"
        firmware = next(p for p in ("/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/share/OVMF/OVMF_CODE.fd") if os.path.exists(p))
        credentials = {
            "systemd.extra-unit.boot-test-shell.service": (
                "[Unit]\nDescription=Root shell for the boot test\n"
                "[Service]\nType=exec\n"
                "ExecStart=/bin/bash -c 'exec /bin/bash 0<>/dev/virtio-ports/boot-test 1>&0 2>&1'\n"
            ),
            "systemd.unit-dropin.multi-user.target": "[Unit]\nWants=boot-test-shell.service\n",
        }
        command = [
            "qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host",
            "-smp", "4", "-m", "4G",
            "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}",
            "-drive", f"if=virtio,format=raw,file={disk}" + ("" if keep else ",snapshot=on"),
            "-device", "virtio-vga-gl", "-display", "sdl,gl=on", "-full-screen",
            "-nic", "user,model=virtio-net-pci",
            "-audiodev", "none,id=snd", "-device", "intel-hda", "-device", "hda-duplex,audiodev=snd",
            "-serial", f"file:{out}/serial.log",
            "-qmp", f"unix:{self.qmp_path},server=on,wait=off",
            "-device", "virtio-serial",
            "-chardev", f"socket,id=shell,path={self.shell_path},server=on,wait=off",
            "-device", "virtserialport,chardev=shell,name=boot-test",
        ]
        command += more
        for name, value in credentials.items():
            encoded = base64.b64encode(value.encode()).decode()
            command += ["-smbios", f"type=11,value=io.systemd.credential.binary:{name}={encoded}"]
        self.started = time.monotonic()
        self.process = subprocess.Popen(command, stdout=open(out / "qemu.log", "w"), stderr=subprocess.STDOUT)
        self.qmp = self._connect(self.qmp_path)
        self.qmp_file = self.qmp.makefile("rw")
        self.qmp_file.readline()
        self.monitor("qmp_capabilities")
        self.shell = self._connect(self.shell_path)
        self.buffer = b""

    def _connect(self, path):
        for _ in range(100):
            if self.process.poll() is not None:
                raise RuntimeError(f"QEMU stopped: {(self.out / 'qemu.log').read_text()}")
            try:
                connection = socket.socket(socket.AF_UNIX)
                connection.connect(str(path))
                return connection
            except OSError:
                time.sleep(0.1)
        raise RuntimeError(f"can't connect to {path}")

    def monitor(self, command, **arguments):
        self.qmp_file.write(json.dumps({"execute": command, "arguments": arguments}) + "\n")
        self.qmp_file.flush()
        while True:
            reply = json.loads(self.qmp_file.readline())
            if "error" in reply:
                raise RuntimeError(f"{command}: {reply['error']}")
            if "return" in reply:
                return reply["return"]

    def type(self, text):
        for character in text:
            key = "ret" if character == "\n" else character
            # Released well before the next key, or a repeated letter would be lost.
            self.monitor("send-key", keys=[{"type": "qcode", "data": key}], **{"hold-time": 30})
            time.sleep(0.12)

    def run(self, script, timeout=30, check=True):
        """Runs a bash script as root in the VM and returns what it prints."""
        token = secrets.token_hex(8)
        encoded = base64.b64encode(script.encode()).decode()
        self.shell.sendall(
            f"bash -c \"$(echo {encoded} | base64 -d)\" </dev/null; printf '\\n%s %s\\n' {token} $?\n".encode()
        )
        deadline = time.monotonic() + timeout
        end = re.compile(rb"\n" + token.encode() + rb" (\d+)\n")
        while not (match := end.search(self.buffer)):
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"no answer from the VM in {timeout} s: {script[:80]!r}")
            self.shell.settimeout(left)
            try:
                self.buffer += self.shell.recv(1 << 16)
            except TimeoutError:
                continue
        output = self.buffer[: match.start()].decode(errors="replace")
        self.buffer = self.buffer[match.end():]
        if check and match[1] != b"0":
            raise RuntimeError(f"exit code {match[1].decode()}: {script[:200]!r}\n{output}")
        return output.strip()

    def answers(self):
        try:
            return self.run("echo yes", timeout=1) == "yes"
        except TimeoutError:
            return False

    def run_as_user(self, script, **options):
        """The same as the logged-in user, inside the desktop session."""
        encoded = base64.b64encode(script.encode()).decode()
        return self.run(
            "export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus\n"
            "export NIRI_SOCKET=$(ls -t /run/user/1000/niri.*.sock 2>/dev/null | head -1)\n"
            f"cd / && runuser -u {USER} -- bash -c \"$(echo {encoded} | base64 -d)\"",
            **options,
        )

    def fetch(self, path, to):
        to.write_bytes(gzip.decompress(base64.b64decode(self.run(f"gzip -c {path} | base64 -w0", timeout=60))))

    def stop(self):
        self.process.kill()
        self.process.wait()

    def shut_down(self):
        """Turns it off the way people do, and makes room for the next VM in the same folder."""
        self.shell.sendall(b"systemctl poweroff\n")
        try:
            self.process.wait(60)
        except subprocess.TimeoutExpired:
            raise Failed("it didn't turn off within 60 s") from None
        self.qmp_path.unlink(missing_ok=True)
        self.shell_path.unlink(missing_ok=True)
        (self.out / "serial.log").rename(self.out / "serial-before.log")


def wait_for(what, check, timeout):
    """Waits until `check` returns something true; returns it."""
    deadline = time.monotonic() + timeout
    while True:
        if value := check():
            return value
        if time.monotonic() > deadline:
            raise Failed(f"{what}: not there after {timeout} s")
        time.sleep(0.25)


def layers(vm):
    reply = vm.run_as_user("niri msg --json layers", check=False)
    try:
        return {layer["namespace"] for layer in json.loads(reply)}
    except (json.JSONDecodeError, KeyError, TypeError):
        return set()


def window(vm, app_id):
    """The first window of an app, as niri describes it, or None."""
    reply = vm.run_as_user("niri msg --json windows", check=False)
    try:
        return next((window for window in json.loads(reply) if window["app_id"] == app_id), None)
    except (json.JSONDecodeError, KeyError, TypeError):
        return None


def screen_size(vm):
    [output] = json.loads(vm.run_as_user("niri msg --json outputs")).values()
    return output["logical"]["width"], output["logical"]["height"]


def photograph(to):
    """Saves what the VM's monitor shows (QEMU's window, the only one on this X display)."""
    ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).save(to)


def screenshot(vm, to):
    path = f"/run/user/1000/{to.name}"
    vm.run_as_user(f"niri msg action screenshot-screen --show-pointer false --path {path}")
    wait_for("a screenshot from niri", lambda: vm.run(f"tail -c 12 {path} | grep -c IEND", check=False) == "1", 15)
    vm.fetch(path, to)
    return Image.open(to).convert("RGB")


def edge(image, y):
    """The share of a row's width with an edge at `y`: where the pixels 3 above and 3 below
    differ. The wallpaper changes much more slowly than that; the edge of a glass panel doesn't."""
    row = lambda at: image.crop((0, at, image.width, at + 1))
    difference = ImageChops.difference(row(y - 4), row(y + 3)).convert("L").point(lambda v: 255 if v > 8 else 0)
    return difference.histogram()[255] / image.width


def darkened(before, after):
    """The share of the screen that was light in `before` and is nearly black in `after`."""
    level = lambda image, test: image.convert("L").point(lambda v: 255 if test(v) else 0)
    both = ImageChops.darker(level(before, lambda v: v > 90), level(after, lambda v: v < 60))
    return both.histogram()[255] / (after.width * after.height)


def screen_of(image):
    """What the VM shows, without the black around it: its screen can be smaller than the monitor."""
    return image.crop(image.convert("L").point(lambda v: 255 if v > 3 else 0).getbbox() or (0, 0, *image.size))


def shows_dots(image):
    """Whether this is the start screen: the dark background, and on it only the dots in the middle."""
    image = screen_of(image).convert("L")
    middle, down = image.width // 2, image.height
    if down < 400:
        return False
    # A little lighter at the top than at the bottom. The screen before it is black. Not at the very
    # edge: until the graphics driver is there, the VM's screen has another shape, and grey bars.
    top, bottom = image.getpixel((middle, down // 10)), image.getpixel((middle, down - down // 10))
    if not (20 <= top <= 36 and 4 <= bottom <= 20):
        return False
    light = image.point(lambda v: 255 if v > 100 else 0).getbbox()
    if not light:
        return False
    left, upper, right, lower = light
    # The login screen's mouse pointer waits in the middle too, but only to the right of it.
    return (image.width * 0.44 < left < middle - down * 0.01 and right < image.width * 0.56
            and upper > down * 0.42 and lower < down * 0.58)


def shows_menu(image):
    """Whether this is GRUB's menu: the chosen line is a light bar across a dark screen."""
    image = screen_of(image).convert("L")
    if image.resize((1, 1)).getpixel((0, 0)) > 60:
        return False
    rows = image.point(lambda v: 255 if v > 120 else 0).resize((1, image.height), Image.Resampling.BOX)
    return max(rows.tobytes()) > 0.85 * 255


class Watcher(threading.Thread):
    """Looks at the monitor while the computer starts, until it's told to stop."""

    def __init__(self, out):
        super().__init__(daemon=True)
        self.out, self.dots, self.menu, self.looks, self.done = out, 0, 0, 0, threading.Event()
        # How many looks in a row were black after the first dots, now and at the most.
        self.black, self.longest = 0, 0

    def run(self):
        last = None
        while not self.done.wait(0.25):
            image = ImageGrab.grab(xdisplay=os.environ["DISPLAY"])
            self.looks += 1
            # Every fourth look, to see what happened when something is wrong.
            if self.looks % 4 == 0 and image != last:
                image.save(self.out / f"start-{self.looks:03}.png")
                last = image
            middle, down = image.width // 2, image.height // 2
            black = image.convert("L").crop((middle - 100, down - 100, middle + 100, down + 100)).getextrema()[1] <= 6
            self.black = self.black + 1 if black and self.dots else 0
            self.longest = max(self.longest, self.black)
            if shows_dots(image):
                self.dots += 1
                if self.dots == 2:
                    image.save(self.out / "start.png")
            elif self.dots == 0:
                image.save(self.out / "before-the-dots.png")
                if shows_menu(image):
                    self.menu += 1
                    image.save(self.out / "menu.png")

    def stop(self):
        """What it saw has to be right: no boot menu, only the dots."""
        self.done.set()
        self.join()
        log(f"the dots were in {self.dots} of {self.looks} looks at the screen; then it was black for up to {self.longest}")
        if self.menu:
            raise Failed("the boot menu showed (see menu.png)")
        if self.dots < 2:
            raise Failed("the start screen with the dots didn't show (see before-the-dots.png)")
        if self.longest > 3:
            raise Failed(f"the screen was black for {self.longest} looks between the dots and the login screen")


# Written once the login screen can be seen.
LOGIN_SHOWN = "/run/porcelain-login/shown"


def wait_for_hidden_menu(vm):
    """The system hides the boot menu for the next start, once the login screen is there."""
    wait_for("the hidden boot menu", lambda: vm.run("systemctl is-active porcelain-started.service", check=False) == "active", 20)


def wait_for_login(vm):
    wait_for("the login screen", lambda: vm.run(f"test -e {LOGIN_SHOWN} && echo yes", check=False) == "yes", 60)


SAMPLE = r"""
for name in niri porcelain-shell; do
  pid=$(pgrep -o -u 1000 -x "$name")
  echo "$name.pid $pid"
  echo "$name.wakeups $(cat /proc/$pid/task/*/status | awk '/^voluntary_ctxt/ {n += $2} END {print n}')"
  echo "$name.cpu_ns $(cat /proc/$pid/task/*/schedstat | awk '{n += $1} END {printf "%d\n", n}')"
  echo "$name.pss_kb $(awk '/^Pss:/ {print $2}' /proc/$pid/smaps_rollup)"
done
echo "system.switches $(awk '/^ctxt/ {print $2}' /proc/stat)"
echo "system.cpu_us $(awk '/^usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat)"
echo "system.memory_kb $(awk '/^MemTotal/ {t = $2} /^MemAvailable/ {a = $2} END {print t - a}' /proc/meminfo)"
echo "uptime $(cut -d' ' -f1 /proc/uptime)"
"""


def sample(vm):
    return {key: float(value) for key, value in (line.split() for line in vm.run(SAMPLE).splitlines())}


def check_desktop(vm, out, password, measured):
    """Every check that the desktop is there, in order."""
    log("waiting for the VM to boot")
    start = Watcher(out)
    start.start()
    # What is sent before the shell listens is lost, so keep knocking.
    wait_for("an answer from the system (see serial.log)", vm.answers, 120)
    wait_for_login(vm)
    uptime = lambda: float(vm.run("cut -d' ' -f1 /proc/uptime"))
    measured["boot_to_login_s"] = uptime()
    start.stop()
    # The next start has no boot menu either.
    wait_for_hidden_menu(vm)

    # The login screen asks who there is when it starts.
    vm.run(f"useradd --create-home --uid 1000 {USER} && echo {USER}:{password} | chpasswd")
    vm.run(f"systemctl stop greetd; rm -f {LOGIN_SHOWN}; systemctl start greetd")
    wait_for_login(vm)
    time.sleep(2)
    # Drivers log while the login screen is up (Wi-Fi connecting, Bluetooth starting). Log a
    # warning too: it must not land on the screen. /dev/vcs1 is the text the screen shows.
    vm.run(f"echo '<4>{KERNEL_MESSAGE}' > /dev/kmsg; sleep 1")
    photograph(out / "login.png")
    if vm.run(f"grep -ac {KERNEL_MESSAGE} /dev/vcs1", check=False) != "0":
        raise Failed("kernel messages are printed over the login screen")

    log("logging in")
    # Its only user is chosen already.
    vm.type(f"{password}\n")
    login = uptime()
    wait_for("a session after logging in", lambda: vm.run(f"loginctl list-sessions --no-legend | grep -w {USER}", check=False), 20)
    wait_for("niri", lambda: vm.run("pgrep -u 1000 -x niri", check=False), 30)
    wait_for("porcelain-shell", lambda: vm.run("pgrep -u 1000 -x porcelain-shell", check=False), 30)
    wait_for("the bar and the dock", lambda: {"porcelain-bar", "porcelain-dock", "porcelain-desktop"} <= layers(vm), 30)
    measured["login_to_desktop_s"] = uptime() - login
    log("the bar, the dock and the desktop's files are on screen")

    # A virtual monitor starts at 640x480. Memory depends on the size, so use a usual one.
    vm.run_as_user(f"niri msg output Virtual-1 mode {WIDTH}x{HEIGHT}")
    wait_for(f"a {WIDTH}x{HEIGHT} screen", lambda: screen_size(vm) == (WIDTH, HEIGHT), 10)

    state = vm.run("timeout 60 systemctl is-system-running --wait", timeout=70, check=False)
    failed = vm.run("systemctl --failed --plain --no-legend | awk '{print $1}'").split()
    failed += vm.run_as_user("systemctl --user --failed --plain --no-legend | awk '{print $1}'").split()
    log(f"system state: {state}")
    # niri starts with its built-in settings when its config is broken.
    config = vm.run_as_user("niri validate >/dev/null 2>&1 && echo valid || niri validate 2>&1", check=False)
    if config != "valid":
        raise Failed(f"niri rejects its config: {config[-300:]}")
    if failed:
        raise Failed(f"failed units: {', '.join(failed)}")

    log(f"idle for {SETTLE_SECONDS} + {IDLE_SECONDS} s")
    time.sleep(SETTLE_SECONDS)
    before = sample(vm)
    time.sleep(IDLE_SECONDS)
    after = sample(vm)
    for name in ("niri", "porcelain-shell"):
        if before[f"{name}.pid"] != after[f"{name}.pid"]:
            raise Failed(f"{name} restarted while idle")
    seconds = after["uptime"] - before["uptime"]
    rate = lambda key: (after[key] - before[key]) / seconds
    measured["shell_memory_mb"] = after["porcelain-shell.pss_kb"] / 1024
    measured["niri_memory_mb"] = after["niri.pss_kb"] / 1024
    measured["system_memory_mb"] = after["system.memory_kb"] / 1024
    measured["shell_wakeups_per_s"] = rate("porcelain-shell.wakeups")
    measured["niri_wakeups_per_s"] = rate("niri.wakeups")
    measured["shell_cpu_ms_per_s"] = rate("porcelain-shell.cpu_ns") / 1e6
    measured["niri_cpu_ms_per_s"] = rate("niri.cpu_ns") / 1e6
    measured["system_cpu_ms_per_s"] = rate("system.cpu_us") / 1e3
    measured["system_switches_per_s"] = rate("system.switches")
    measured["packages"] = int(vm.run("rpm -qa | wc -l"))

    photograph(out / "monitor.png")

    # Both panels are really drawn: the bar's lower edge and the dock's upper edge stand out from
    # the wallpaper. (The shell draws the wallpaper too, so stopping it shows nothing useful.)
    desktop = screenshot(vm, out / "desktop.png")
    width, height = desktop.size
    bar, dock = edge(desktop, BAR_HEIGHT), edge(desktop, height - DOCK_TOP)
    log(f"{width}x{height}; drawn: bar {bar:.0%} of the width, dock {dock:.0%}")
    if bar < 0.9:
        raise Failed(f"the bar isn't drawn (its edge covers {bar:.0%} of the width)")
    if not 0.05 < dock < 0.5:
        raise Failed(f"the dock isn't drawn (its edge covers {dock:.0%} of the width)")

    # After the measurements, so that they are still those of an empty desktop.
    check_settings(vm, out, desktop, measured)
    check_files(vm, out, measured)
    check_browser(vm, out, measured)
    check_terminal(vm)
    check_sudo_mode(vm, out, password)


def check_settings(vm, out, desktop, measured):
    """Settings opens, stays open and draws its first page."""
    log("opening Settings")
    # niri starts it, as it does for the dock and the control center.
    started = time.monotonic()
    vm.run_as_user("niri msg action spawn -- porcelain-settings")
    opened = wait_for("the Settings window", lambda: window(vm, "porcelain-settings"), 30)
    measured["settings_open_s"] = time.monotonic() - started
    time.sleep(3)
    still = window(vm, "porcelain-settings")
    if not still or still["pid"] != opened["pid"]:
        raise Failed("Settings closed by itself")
    pss = vm.run(f"awk '/^Pss:/ {{print $2}}' /proc/{opened['pid']}/smaps_rollup")
    measured["settings_memory_mb"] = float(pss) / 1024

    # The window is drawn: its first page has a picture of the dark desktop, nearly black. The
    # light wallpaper has nothing like it, and neither does an empty glass window.
    dark = darkened(desktop, screenshot(vm, out / "settings.png"))
    log(f"Settings is on screen; its dark picture covers {dark:.2%} of the screen")
    if dark < 0.005:
        raise Failed(f"the Settings window is empty (its dark picture covers {dark:.2%} of the screen)")


def check_files(vm, out, measured):
    """Files opens the home folder and stays open. What it draws is tested in the shell repo."""
    log("opening Files")
    started = time.monotonic()
    vm.run_as_user("niri msg action spawn -- porcelain-files")
    opened = wait_for("the Files window", lambda: window(vm, "porcelain-files"), 30)
    measured["files_open_s"] = time.monotonic() - started
    time.sleep(3)
    still = window(vm, "porcelain-files")
    if not still or still["pid"] != opened["pid"]:
        raise Failed("Files closed by itself")
    pss = vm.run(f"awk '/^Pss:/ {{print $2}}' /proc/{opened['pid']}/smaps_rollup")
    measured["files_memory_mb"] = float(pss) / 1024
    screenshot(vm, out / "files.png")


def check_browser(vm, out, measured):
    """It has been waiting since login, so a click opens it at once. What it does is tested in its own repo."""
    log("opening the browser")
    if window(vm, "porcelain-browser"):
        raise Failed("the browser shows a window while it waits")
    started = time.monotonic()
    vm.run_as_user("niri msg action spawn -- porcelain-browser")
    wait_for("the browser's window", lambda: window(vm, "porcelain-browser"), 30)
    measured["browser_open_s"] = time.monotonic() - started
    time.sleep(3)
    if not window(vm, "porcelain-browser"):
        raise Failed("the browser closed by itself")
    if vm.run_as_user("xdg-mime query default x-scheme-handler/https") != "porcelain-browser.desktop":
        raise Failed("links don't open in the browser")
    screenshot(vm, out / "browser.png")


def check_terminal(vm):
    """git is there, and sudo asks for the password without a speech."""
    made = vm.run_as_user("cd $(mktemp -d) && git init -q . && git -c user.name=a -c user.email=a@example.com "
                          "commit -q --allow-empty -m first && git log --format=%s", check=False)
    if made != "first":
        raise Failed(f"git doesn't work: {made[-300:]}")
    said = vm.run_as_user("echo wrong | sudo -S -p 'Password: ' true 2>&1", check=False)
    if not said.startswith("Password: ") or "lecture" in said.lower() or "privacy" in said.lower():
        raise Failed(f"sudo says more than it should: {said[:300]!r}")
    log("git and sudo are right")


# Asks the helper behind the sudo mode of Files for one thing, as Files does: one line of JSON each
# way. The last line is the answer.
ASK_HELPER = r"""
import json, os, socket, sys
def thing(path):
    about = os.lstat(path)
    return {"path": path, "id": {"device": about.st_dev, "number": about.st_ino}}
ask = eval(sys.argv[1])
to = socket.socket(socket.AF_UNIX)
to.connect("/run/porcelain-files-helper.socket")
to.sendall(json.dumps(ask).encode() + b"\n")
print([line for line in to.makefile()][-1])
"""


def ask_helper(vm, ask):
    return json.loads(vm.run_as_user(f"python3 ~/ask.py {shlex.quote(ask)}", timeout=20))


def check_sudo_mode(vm, out, password):
    """Only an administrator can use the sudo mode of Files, after the password window. What it
    moves into the system gets the label that SELinux wants there, or services couldn't read it."""
    group = vm.run("getent group 780 | cut -d: -f1", check=False)
    if group != "porcelain-password":
        raise Failed(f"group 780 is {group or 'missing'}, not porcelain-password")
    if vm.run("cat /proc/sys/kernel/yama/ptrace_scope") != "1":
        raise Failed("programs can look into each other (ptrace_scope)")
    if vm.run("journalctl -b --no-pager -o cat | grep \"password window won't be protected\"", check=False):
        raise Failed("niri doesn't protect the password window")

    encoded = base64.b64encode(ASK_HELPER.encode()).decode()
    vm.run_as_user(f"echo {encoded} | base64 -d > ~/ask.py; echo hello > ~/boot-test.conf")
    move = f'{{"Do": {{"Move": {{"from": [thing("/var/home/{USER}/boot-test.conf")], "into": "/etc"}}}}}}'
    if (said := ask_helper(vm, '"State"')) != {"State": {"allowed": False, "administrator": False}}:
        raise Failed(f"sudo mode for someone who isn't an administrator: {said}")
    if (said := ask_helper(vm, move)) != {"Refused": "NotAnAdministrator"}:
        raise Failed(f"sudo mode moved a file for someone who may not: {said}")
    vm.run(f"usermod -aG wheel {USER}")
    if (said := ask_helper(vm, move)) != {"Refused": "NotAllowed"}:
        raise Failed(f"sudo mode moved a file before the password was given: {said}")

    log("opening the password window")
    answer = f"/var/home/{USER}/answer"
    # niri starts it, so it belongs to the session that has the window.
    vm.run_as_user(f"niri msg action spawn -- sh -c 'python3 ~/ask.py \\\"Allow\\\" > {answer} 2>&1'")
    wait_for("the password window", lambda: "porcelain-password" in layers(vm), 15)
    time.sleep(1.5)
    photograph(out / "password.png")
    vm.type("wrong\n")
    time.sleep(5)
    photograph(out / "password-wrong.png")
    if "porcelain-password" not in layers(vm) or vm.run(f"cat {answer}", check=False):
        raise Failed("the password window went away after a wrong password")
    vm.type(f"{password}\n")
    wait_for("an answer after the password", lambda: vm.run(f"cat {answer}", check=False), 15)
    said = vm.run(f"cat {answer}")
    if '"allowed":true' not in said:
        raise Failed(f"the right password doesn't allow sudo mode: {said[-300:]}")
    wait_for("the end of the password window", lambda: "porcelain-password" not in layers(vm), 10)

    said = ask_helper(vm, move)
    if "Ended" not in said or vm.run("cat /etc/boot-test.conf", check=False) != "hello":
        raise Failed(f"sudo mode didn't move a file into /etc: {said}")
    if vm.run("getenforce") != "Enforcing":
        raise Failed("SELinux is off")
    if wrong := vm.run("restorecon -nv /etc/boot-test.conf"):
        raise Failed(f"a file that sudo mode moved into /etc has the wrong label: {wrong}")
    if (said := ask_helper(vm, '"TakeBack"')) != {"State": {"allowed": False, "administrator": True}}:
        raise Failed(f"sudo mode can't be taken back: {said}")
    if denied := vm.run("journalctl -b --no-pager -o cat | grep 'avc:  denied' | grep porcelain", check=False):
        raise Failed(f"SELinux stops our programs: {denied[:500]}")
    log("the password window and the sudo mode of Files are right")


def save_logs(vm, out):
    try:
        vm.run("journalctl -b --no-pager -o short-precise > /run/journal.txt", timeout=60)
        vm.fetch("/run/journal.txt", out / "journal.txt")
    except Exception as error:  # The VM may be gone; serial.log is what's left then.
        log(f"no journal: {error}")


def compare(measured, limits):
    """The summary table, and the numbers over their limit."""
    rows, over = [], []
    for name, limit in limits.items():
        value = measured.get(name)
        unit = limit["unit"]
        if value is None:
            rows.append(f"| {limit['title']} | not measured | | |")
            continue
        maximum = limit.get("max")
        shown = f"{value:,.0f}" if value >= 100 or float(value).is_integer() else f"{value:.2f}"
        if maximum is None:
            rows.append(f"| {limit['title']} | {shown} {unit} | none | reported only |")
        elif value > maximum:
            rows.append(f"| {limit['title']} | **{shown} {unit}** | {maximum:,} {unit} | ❌ over |")
            over.append(f"{limit['title']}: {shown} {unit}, limit {maximum:,} {unit}")
        else:
            rows.append(f"| {limit['title']} | {shown} {unit} | {maximum:,} {unit} | ✅ |")
    return ["| | Measured | Limit | |", "|---|---|---|---|", *rows], over


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--disk", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--image-bytes", type=int, help="the image's compressed size")
    arguments = parser.parse_args()
    out = arguments.out.resolve()
    out.mkdir(parents=True, exist_ok=True)

    limits = tomllib.loads((HERE / "limits.toml").read_text())
    password = secrets.token_hex(8)
    measured = {}
    if arguments.image_bytes:
        measured["image_mb"] = arguments.image_bytes / 2**20
    problem = None
    vm = Vm(arguments.disk.resolve(), out)
    try:
        check_desktop(vm, out, password, measured)
    except (Failed, RuntimeError, TimeoutError) as error:
        problem = str(error)
        try:
            photograph(out / "failed.png")
        except Exception:
            pass
    finally:
        save_logs(vm, out)
        vm.stop()

    (out / "measured.json").write_text(json.dumps(measured, indent=2) + "\n")
    table, over = compare(measured, limits)
    if problem:
        headline = f"❌ **The desktop didn't come up right:** {problem}"
    elif over:
        headline = "❌ **The desktop works, but it is over a limit:** " + "; ".join(over)
    else:
        headline = "✅ **Boots to the desktop, within every limit.**"
    summary = "\n".join(["## Boot test", "", headline, "", *table, "",
                         "Limits: `tests/boot/limits.toml`. Drawn by a software renderer, so this says nothing about smoothness."])
    print(summary, flush=True)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as file:
            file.write(summary + "\n")
    sys.exit(1 if problem or over else 0)


if __name__ == "__main__":
    main()
