#!/usr/bin/env python3
"""Updates the published version to a new image, the way people do, and restarts into it.

    update_test.py --disk disk.raw --new new.raw --out results/

`disk.raw` has the published version, made by make-disk.sh so that it finds its updates in
/var/new, and gets changed. `new.raw` is an ext4 disk with the new image (an OCI folder), and gets mounted there.
The boot test looks at the new image on a new disk. This one sees what only goes wrong on the way:
for example, files with SELinux labels that the old version doesn't know.
"""

import argparse
import json
import sys
import time
from pathlib import Path

from boot_test import Failed, Vm, Watcher, log, wait_for, wait_for_hidden_menu, wait_for_login

UPDATE = "systemctl start porcelain-update.service; cat /run/porcelain/update.json"


def versions(vm):
    status = json.loads(vm.run("bootc status --format json"))["status"]
    return {which: ((status[which] or {}).get("image") or {}).get("imageDigest") for which in ("booted", "staged", "rollback")}


def update(vm):
    """What `update` in a Terminal starts, and what it says at the end."""
    said = vm.run(UPDATE, timeout=900, check=False).splitlines()
    return json.loads(said[-1]) if said else {}


def check(turn_on):
    vm = turn_on()
    log("waiting for the published version to boot")
    wait_for("an answer from the system (see serial.log)", vm.answers, 120)
    vm.run("mkdir -p /var/new && mount -o ro,context=system_u:object_r:var_t:s0 /dev/disk/by-id/virtio-new /var/new")
    old = versions(vm)["booted"]
    log(f"it is {old}; updating")

    start = time.monotonic()
    said = update(vm)
    new = versions(vm)["staged"]
    if said.get("state") != "ready" or not new or new == old:
        raise Failed(f"the published version can't update to this one: {said}")
    log(f"{new} is ready after {time.monotonic() - start:.0f} s; restarting")

    vm.shell.sendall(b"systemctl reboot\n")
    # The old system still answers for a moment.
    time.sleep(15)
    wait_for("an answer after the restart (see serial.log)", lambda: vm.answers() and versions(vm)["booted"] != old, 180)
    now = versions(vm)
    if now["booted"] != new or now["rollback"] != old:
        raise Failed(f"after the restart: {now}")
    wait_for_login(vm)
    state = vm.run("timeout 60 systemctl is-system-running --wait", timeout=70, check=False)
    if failed := vm.run("systemctl --failed --plain --no-legend | awk '{print $1}'").split():
        raise Failed(f"failed units after the update: {', '.join(failed)}")
    if (enforced := vm.run("getenforce")) != "Enforcing":
        raise Failed(f"SELinux after the update: {enforced}")
    log(f"system state: {state}; the new version runs")

    # A version without the hidden boot menu made this start. The next one must not show it any more.
    # It starts in a new VM: after a restart in the same one, QEMU's OpenGL shows nothing but black until the
    # login screen in about one of four starts, whatever the system draws. Never in a new VM, or without OpenGL.
    wait_for_hidden_menu(vm)
    vm.shut_down()
    watcher = Watcher(vm.out)
    watcher.start()
    vm = turn_on()
    wait_for("an answer after the second start (see serial.log)", vm.answers, 180)
    wait_for_login(vm)
    watcher.stop()
    if versions(vm)["booted"] != new:
        raise Failed(f"after the second start: {versions(vm)}")

    vm.run("mkdir -p /var/new && mount -o ro,context=system_u:object_r:var_t:s0 /dev/disk/by-id/virtio-new /var/new")
    if (said := update(vm)).get("state") != "up_to_date":
        raise Failed(f"the new version's own update: {said}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--disk", required=True, type=Path)
    parser.add_argument("--new", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    options = parser.parse_args()
    options.out.mkdir(parents=True, exist_ok=True)
    disk = ["-drive", f"if=none,id=new,format=raw,readonly=on,file={options.new}", "-device", "virtio-blk-pci,drive=new,serial=new"]
    vms = []

    def turn_on():
        vms.append(Vm(options.disk, options.out, disk, keep=True))
        return vms[-1]

    try:
        check(turn_on)
        log("the published version updates to this one")
    except (Failed, TimeoutError, RuntimeError) as problem:
        log(f"FAILED: {problem}")
        sys.exit(1)
    finally:
        if vms:
            try:
                (options.out / "journal.txt").write_text(vms[-1].run("journalctl --no-pager -o short-precise", timeout=60, check=False))
            except (OSError, TimeoutError):
                pass
            vms[-1].stop()


if __name__ == "__main__":
    main()
