#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Host check for deps/uml/guest/alpine-init.
#
# PID 1 of the HiSH guest must run its shutdown sequence as soon as a
# poweroff, halt or reboot request arrives, even while the login shell is
# busy, and must mount the HostFS slots the way HiSH's shared folder needs.
#
# The script runs unprivileged on the host with Alpine's own arm64 busybox
# under qemu-aarch64 (the binary the guest really uses: Alpine's busybox looks
# its applets up through PATH). Every applet on the PATH is a small host
# script that hands over to that busybox, except mount, a stand-in that
# records its arguments and refuses. A pseudo-terminal stands in for hvc0 and
# a prepared file for /proc/cmdline. Mounts and reboot(2) fail with EPERP for
# the unprivileged user, so the host is never touched. The signals are the
# ones busybox poweroff, halt and reboot send to PID 1: USR2, USR1 and TERM.
#
# A real PID 1 ignores an unhandled signal. Here the script is an ordinary
# process, so the same defect shows up differently: the request kills the
# script itself and the busy job survives as an orphan. Both outcomes fail:
# the job must be gone and the script must be alive, not a zombie.
#
# Only host paths are substituted in the copy under test.
#
# Usage: check_alpine_init.py INIT_SCRIPT ALPINE_ROOT QEMU_AARCH64
#   ALPINE_ROOT   the extracted Alpine minirootfs (arm64)
# Exit status: 0 passed, 1 failed.
import os
import pty
import pwd
import signal
import stat
import subprocess
import sys
import tempfile
import time

BUSY = "sleep 300.4242"
POLL_SECONDS = 8.0
# The direct root boot command line the launcher builds, without the optional
# read-only hint.
CMDLINE = "console=hvc0 root=/dev/ubda1 rw rootfstype=ext4 init=/init"
# The Alpine paths the script names; each is replaced by a host equivalent.
CONSOLE = "/dev/hvc0"
BUSYBOX = "/bin/busybox"
LOGIN_SHELL = "/bin/sh -li"
CMDLINE_FILE = "/proc/cmdline"
ALPINE_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"


def fail(message):
    print("FAIL: " + message)
    return 1


def process_table():
    """(pid, parent, cmdline) for every process, zombies excluded."""
    rows = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/stat") as handle:
                fields = handle.read().rsplit(") ", 1)[1].split()
            with open(f"/proc/{entry}/cmdline", "rb") as handle:
                cmdline = handle.read().replace(b"\0", b" ").decode(errors="replace").strip()
        except OSError:
            continue
        if fields[0] != "Z":
            rows.append((int(entry), int(fields[1]), cmdline))
    return rows


def descendants(pid):
    """Live pids below pid."""
    children = {}
    for child, parent, _ in process_table():
        children.setdefault(parent, []).append(child)
    found, pending = set(), [pid]
    while pending:
        for child in children.get(pending.pop(), []):
            if child not in found:
                found.add(child)
                pending.append(child)
    return found


def alive(pid):
    """True while pid exists and is not a zombie (an unreaped PID 1 is dead)."""
    try:
        with open(f"/proc/{pid}/stat") as handle:
            return handle.read().rsplit(") ", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def busy_jobs():
    """Every live process running the busy job, wherever it was reparented to.
    qemu shows a guest process under the guest's own command line."""
    return [pid for pid, _, cmdline in process_table()
            if cmdline == BUSY or cmdline.endswith(" " + BUSY)]


def login_shells_below(pid):
    """Command lines of the login shells that still run below pid. PID 1 may
    keep other children after a shutdown (its keep-alive loop, udhcpc)."""
    pids = descendants(pid)
    return [cmdline for child, _, cmdline in process_table() if child in pids and "-li" in cmdline]


def wait_until(predicate, timeout=POLL_SECONDS):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    return predicate()


def read_until(master, markers, timeout):
    import select
    data = b""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], max(deadline - time.monotonic(), 0))
        if not ready:
            break
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
        if any(marker in data for marker in markers):
            break
    return data, any(marker in data for marker in markers)


def unprivileged_ids():
    try:
        entry = pwd.getpwnam("nobody")
        return entry.pw_uid, entry.pw_gid
    except KeyError:
        return 65534, 65534


def open_console():
    """The pseudo-terminal that stands in for hvc0, owned by the user that
    runs the guest (a slave opened by root belongs to root, mode 0620)."""
    master, slave = pty.openpty()
    if os.geteuid() == 0:
        uid, gid = unprivileged_ids()
        os.fchown(slave, uid, gid)
        os.fchmod(slave, 0o620)
    return master, slave


def prepare(directory, busybox, qemu, alpine_root, init_script, console, cmdline_text):
    """A copy of the guest for the host: the busybox applets of Alpine's PATH
    as scripts that hand over to its arm64 busybox under qemu, mount replaced
    by a stand-in, and the init script with its host paths substituted.
    Returns (applet directory, script, mount log)."""
    applets_dir = os.path.join(directory, "bin")
    os.makedirs(applets_dir)
    names = subprocess.run([qemu, "-L", alpine_root, busybox, "--list"], check=True,
                           capture_output=True, text=True).stdout.split()
    handover = ("#!/bin/sh\n"
                "# Alpine exposes this applet through PATH; run it with Alpine's busybox.\n"
                f'exec "{qemu}" -L "{alpine_root}" "{busybox}" APPLET "$@"\n')
    for name in names:
        if name == "busybox":
            continue
        path = os.path.join(applets_dir, name)
        with open(path, "w") as destination:
            destination.write(handover.replace("APPLET", name))
        os.chmod(path, 0o755)
    mount_log = os.path.join(directory, "mount.log")
    with open(os.path.join(applets_dir, "mount"), "w") as destination:
        destination.write("#!/bin/sh\n"
                          "# Stand-in for mount: record the call, refuse like an unprivileged user.\n"
                          "printf '%s\\n' \"$*\" >> '" + mount_log + "'\n"
                          "echo 'mount: permission denied (are you root?)' >&2\n"
                          "exit 1\n")
    os.chmod(os.path.join(applets_dir, "mount"), 0o755)
    open(mount_log, "w").close()
    os.chmod(mount_log, 0o666)

    # The script also calls busybox by absolute path; that needs the same
    # hand-over as the applets on the PATH.
    busybox_wrapper = os.path.join(directory, "busybox")
    with open(busybox_wrapper, "w") as destination:
        destination.write("#!/bin/sh\n"
                          f'exec "{qemu}" -L "{alpine_root}" "{busybox}" "$@"\n')
    os.chmod(busybox_wrapper, 0o755)

    with open(init_script, "r") as source:
        body = source.read()
    for needle in (CONSOLE, BUSYBOX, LOGIN_SHELL, CMDLINE_FILE, "export PATH=" + ALPINE_PATH):
        if needle not in body:
            raise SystemExit(f"the init script no longer names {needle}; update this check")
    cmdline_file = os.path.join(directory, "cmdline")
    with open(cmdline_file, "w") as destination:
        destination.write(cmdline_text + "\n")
    body = body.replace("export PATH=" + ALPINE_PATH, "export PATH=" + applets_dir)
    body = body.replace(LOGIN_SHELL, os.path.join(applets_dir, "sh") + " -li")
    body = body.replace(CONSOLE, console).replace(BUSYBOX, busybox_wrapper)
    body = body.replace(CMDLINE_FILE, cmdline_file)
    script = os.path.join(directory, "init")
    with open(script, "w") as destination:
        destination.write(body)
    os.chmod(script, 0o755)
    for path in (directory, applets_dir):
        os.chmod(path, 0o755)
    return applets_dir, script, mount_log


def start(qemu, alpine_root, busybox, script, applets_dir):
    pid = os.fork()
    if pid == 0:
        try:
            if os.geteuid() == 0:
                uid, gid = unprivileged_ids()
                os.setgid(gid)
                os.setgroups([])
                os.setuid(uid)
            # Root must never run the guest: its mounts and poweroff would hit the host.
            if os.geteuid() == 0:
                raise PermissionError("the guest must not run as root")
            os.environ["PATH"] = applets_dir
            os.environ["HOME"] = "/nonexistent"
            null = os.open("/dev/null", os.O_RDWR)
            os.dup2(null, 0)
            os.dup2(null, 1)
            os.dup2(null, 2)
            os.execv(qemu, [qemu, "-L", alpine_root, busybox, "sh", script])
        except BaseException as error:  # noqa: BLE001 - reported through the exit status
            sys.stderr.write(f"init harness: {error}\n")
        os._exit(126)
    return pid


def stop(pid, master, slave):
    for target in list(descendants(pid)) + busy_jobs():
        try:
            os.kill(target, signal.SIGKILL)
        except OSError:
            pass
    try:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    except (OSError, ChildProcessError):
        pass
    os.close(master)
    os.close(slave)


class Guest:
    """One booted guest for the duration of a `with` block."""

    def __init__(self, init_script, busybox, qemu, alpine_root, cmdline_text=CMDLINE):
        self.master, self.slave = open_console()
        self.temporary = tempfile.TemporaryDirectory(prefix="hish-init-check-")
        self.applets_dir, self.script, self.mount_log = prepare(self.temporary.name, busybox, qemu, alpine_root,
                                                               init_script, os.ttyname(self.slave), cmdline_text)
        self.pid = start(qemu, alpine_root, busybox, self.script, self.applets_dir)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        stop(self.pid, self.master, self.slave)
        self.temporary.cleanup()

    def login_prompt(self):
        output, ready = read_until(self.master, [b"# ", b"$ "], 20)
        if not (ready and b"[HiSH] Guest ready" in output):
            for line in output.decode(errors="replace").splitlines()[-8:]:
                print("  console: " + line)
            return False
        return True


def assert_pid1_survives(guest, label):
    time.sleep(0.5)
    if not alive(guest.pid):
        return fail(f"{label}: PID 1 died instead of staying alive")
    return 0


def shutdown_request(init_script, busybox, qemu, alpine_root, request_signal, label):
    """Start the guest, keep the login shell busy, deliver the request and
    require the job and the login shell to die while PID 1 survives."""
    with Guest(init_script, busybox, qemu, alpine_root) as guest:
        if not guest.login_prompt():
            return fail("guest did not reach the login prompt")
        if not descendants(guest.pid):
            return fail("login shell is not a child of PID 1")
        os.write(guest.master, (BUSY + "\n").encode())
        if not wait_until(busy_jobs):
            return fail("the busy foreground job never started")
        if not set(busy_jobs()) & descendants(guest.pid):
            return fail("the busy job does not run below PID 1")

        os.kill(guest.pid, request_signal)
        if not wait_until(lambda: not busy_jobs()):
            return fail(f"{label}: the busy job outlived the request")
        if not wait_until(lambda: not login_shells_below(guest.pid)):
            return fail(f"{label}: the login shell is still alive")
        return assert_pid1_survives(guest, label)


def shell_exit_ends_the_session(init_script, busybox, qemu, alpine_root):
    """Typing exit in the login shell ends the session the same way."""
    with Guest(init_script, busybox, qemu, alpine_root) as guest:
        if not guest.login_prompt():
            return fail("guest did not reach the login prompt")
        shells = descendants(guest.pid)
        if not shells:
            return fail("login shell is not a child of PID 1")
        os.write(guest.master, b"exit\n")
        if not wait_until(lambda: not shells & descendants(guest.pid)):
            return fail("the login shell survived exit")
        return assert_pid1_survives(guest, "exit")


def mounts_the_api_filesystems(init_script, busybox, qemu, alpine_root):
    """A direct root boot leaves /dev, /proc and /sys to PID 1. They must be
    mounted before the HostFS slots and before the script reads /proc/cmdline.
    /tmp stays on the root filesystem: a tmpfs is capped at half of the guest
    RAM, too small for package installers that unpack large archives."""
    required = [("devtmpfs", "/dev"), ("proc", "/proc"), ("sysfs", "/sys")]
    with Guest(init_script, busybox, qemu, alpine_root) as guest:
        if not guest.login_prompt():
            return fail("guest did not reach the login prompt")
        with open(guest.mount_log) as handle:
            calls = [line.split() for line in handle.read().splitlines()]

    def index_of(fstype, target):
        for index, words in enumerate(calls):
            if "-t" in words and words[words.index("-t") + 1] == fstype and target in words:
                return index
        return None

    if index_of("tmpfs", "/tmp") is not None:
        return fail("the guest mounts a tmpfs on /tmp; keep /tmp on the root filesystem")

    hostfs = next((index for index, words in enumerate(calls) if "/mnt/share" in words), None)
    for fstype, target in required:
        index = index_of(fstype, target)
        if index is None:
            return fail(f"the guest never mounts {fstype} on {target}")
        if hostfs is None or index > hostfs:
            return fail(f"the guest mounts {fstype} after the shared folder")
    return 0


def console_tab_marker(init_script, busybox, qemu, alpine_root):
    """The host enables console tabs only when the init reports the contract.
    The launcher passes hish_tabs=N; the marker carries the accepted count,
    clamped to the 15 stdio consoles the kernel registers."""
    for requested, reported in ((2, b"[HiSH] Tabs 2"), (99, b"[HiSH] Tabs 15")):
        with Guest(init_script, busybox, qemu, alpine_root,
                   CMDLINE + f" hish_tabs={requested}") as guest:
            output, ready = read_until(guest.master, [b"# ", b"$ "], 20)
            if not ready:
                return fail(f"console tabs {requested}: guest did not reach the login prompt")
            if reported not in output:
                return fail(f"console tabs {requested}: marker {reported.decode()} is missing")
    return 0


def shared_folder_mount_options(init_script, busybox, qemu, alpine_root, readonly):
    """Slot 0 is the shared folder and slot 1 the usershare. The shared folder
    is mounted read-only only when the kernel command line carries
    hish_shared_ro=1, the hint the launcher passes for a read-only folder."""
    label = "read-only shared folder" if readonly else "writable shared folder"
    cmdline = CMDLINE + (" hish_shared_ro=1" if readonly else "")
    with Guest(init_script, busybox, qemu, alpine_root, cmdline) as guest:
        if not guest.login_prompt():
            return fail("guest did not reach the login prompt")
        with open(guest.mount_log) as handle:
            calls = [line.split() for line in handle.read().splitlines()]

    def options(target):
        for words in calls:
            if target in words:
                return words[words.index("-o") + 1].split(",") if "-o" in words else []
        return None

    shared, usershare = options("/mnt/share"), options("/mnt/usershare")
    if shared is None:
        return fail(f"{label}: the shared folder is never mounted")
    if "hostfs=0" not in shared:
        return fail(f"{label}: the shared folder does not select HostFS slot 0")
    if ("ro" in shared) != readonly:
        return fail(f"{label}: mounted {'read-only' if 'ro' in shared else 'writable'}")
    if usershare is None or "hostfs=1" not in usershare:
        return fail(f"{label}: the usershare does not select HostFS slot 1")
    if "ro" in usershare:
        return fail(f"{label}: the usershare is mounted read-only")
    return 0


def main():
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    init_script, alpine_root, qemu = sys.argv[1], sys.argv[2], sys.argv[3]
    busybox = os.path.join(alpine_root, "bin/busybox")
    tests = [
        ("poweroff request", lambda: shutdown_request(init_script, busybox, qemu, alpine_root, signal.SIGUSR2,
                                                      "poweroff request")),
        ("halt request", lambda: shutdown_request(init_script, busybox, qemu, alpine_root, signal.SIGUSR1,
                                                  "halt request")),
        ("reboot request", lambda: shutdown_request(init_script, busybox, qemu, alpine_root, signal.SIGTERM,
                                                    "reboot request")),
        ("exit", lambda: shell_exit_ends_the_session(init_script, busybox, qemu, alpine_root)),
        ("API filesystems", lambda: mounts_the_api_filesystems(init_script, busybox, qemu, alpine_root)),
        ("console tabs marker", lambda: console_tab_marker(init_script, busybox, qemu, alpine_root)),
        ("writable shared folder", lambda: shared_folder_mount_options(init_script, busybox, qemu, alpine_root,
                                                                       False)),
        ("read-only shared folder", lambda: shared_folder_mount_options(init_script, busybox, qemu, alpine_root,
                                                                       True)),
    ]
    failed = [name for name, test in tests if test()]
    if failed:
        print("uml_alpine_init FAILED: " + ", ".join(failed))
        return 1
    print("uml_alpine_init OK (" + ", ".join(name for name, _ in tests) + ")")
    return 0


if __name__ == "__main__":
    sys.exit(main())
