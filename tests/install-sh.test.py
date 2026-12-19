#!/usr/bin/env python3
"""install.sh end to end in a sandbox: the compositor choice, the attended
pacman upgrade, non-fatal optional steps, the reboot offer, the four package
families (pacman, dnf, zypper, apt) and --force.

Every external command the installer runs (pacman, sudo, systemctl, git, make,
go, curl, dnf, rpm, the built binary, the setup scripts) is a stub on a private
PATH that logs its argv; real tools are only the plain text utilities the
script needs. Nothing touches the system: sudo only logs.
"""

import hashlib
import os
import pty
import re
import select
import shutil
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
# The app this one was forked from, as the installer names it.
LEGACY_ID = re.search(r'^LEGACY_ID="(\w+)"', (REPO / "install.sh").read_text(), re.M).group(1)
INSTALL = REPO / "install.sh"
TOOLS = (
    "bash awk sort paste grep sed cat head tail mkdir rm mv install chmod readlink "
    "dirname basename id uname date fold tee sleep mktemp cp find cmp getent ln "
    "touch env tr wc"
).split()

# One printf per call: concurrent stubs append whole lines, never interleave.
LOGGER = 'l="${0##*/}"; for a in "$@"; do l+=$\'\\t\'"$a"; done; printf "%s\\n" "$l" >>"$STUB_LOG"\n'

STUBS = {
    # STUB_SUDO_DENY: no cached credentials and no password accepted.
    # STUB_SUDO_FAIL: a command line (e.g. "systemctl enable sddm") that fails.
    # Like systemd, a plain enable of a login manager fails while
    # display-manager.service (under YOZAKURA_SYSROOT) links to another unit,
    # even a removed one; --force replaces the link.
    "sudo": (
        '[[ -n "${STUB_SUDO_DENY:-}" ]] && exit 1\n'
        '[[ -n "${STUB_SUDO_FAIL:-}" && "$*" == "$STUB_SUDO_FAIL" ]] && exit 1\n'
        'dml="${YOZAKURA_SYSROOT:-/nonexistent}/etc/systemd/system/display-manager.service"\n'
        'if [[ "$1 $2" == "systemctl enable" && "$3" =~ ^(sddm|gdm|lightdm|lxdm|greetd) && -L "$dml" ]]; then\n'
        '  t="$(readlink "$dml")"; [[ "${t##*/}" == "${3%.service}.service" ]] || exit 1\n'
        'fi\nexit 0\n'
    ),
    "systemctl": 'case "$1" in is-active | is-enabled) exit 1 ;; esac\n',
    "git": 'case "$*" in *--abbrev-ref*) echo main ;; *--short*) echo abc1234 ;; esac\n',
    "make": (
        'printf "make-env\\tGOTOOLCHAIN=%s\\n" "${GOTOOLCHAIN:-}" >>"$STUB_LOG"\n'
        'if [[ "$1" == -C && "$3" == build ]]; then\n'
        '  for b in yozakura yozd; do cp "$FAKE_BIN" "$2/$b"; chmod 755 "$2/$b"; done\n'
        "fi\n"
    ),
    "go": 'echo "go version go1.24.0 linux/amd64"\n',
    "curl": "exit 22\n",
    "fc-list": "echo Phosphor\n",
    "paru": "exit 0\n",
    "sleep": "exit 0\n",
}
ARCH_STUBS = {
    # -T lists every package as missing; -Q/-Qq find only STUB_INSTALLED;
    # -Slq (the sync database) is STUB_REPO, or nothing (= cannot tell).
    "pacman": (
        'case "$1" in -Si) echo "Version : 30.0" ;; -T) shift; printf "%s\\n" "$@" ;;\n'
        '-Q | -Qq) shift; r=1; for p in "$@"; do [[ " ${STUB_INSTALLED:-} " == *" $p "* ]] && echo "$p" && r=0; done; exit $r ;;\n'
        '-Slq) [[ -n "${STUB_REPO:-}" ]] && printf "%s\\n" $STUB_REPO ;;\nesac\n'
    ),
}
FEDORA_STUBS = {
    "rpm": '[[ "$LC_ALL" == C ]] || exit 1; for p in "$@"; do [[ "$p" == -* ]] || echo "package $p is not installed"; done\n',
    "dnf": '[[ "$2" == repoquery ]] && echo 30.0; [[ "$1" == --version ]] && echo "dnf5 version 5.2"\nexit 0\n',
}
# apt: nothing installed; every package available but STUB_MISSING.
DEBIAN_STUBS = {
    # Known packages: `ii ` when in STUB_INSTALLED, else `un `.
    "dpkg-query": (
        'shift 2; for p in "$@"; do st="un "; [[ " ${STUB_INSTALLED:-} " == *" $p "* ]] && st="ii "\n'
        '  printf "%s %s\\n" "$p" "$st"; done; exit 1\n'
    ),
    "apt-cache": (
        '[[ "$LC_ALL" == C && "$1" == policy ]] || exit 0; shift\n'
        'for p in "$@"; do c="${STUB_VERSION:-30.0}"; [[ " ${STUB_MISSING:-} " == *" $p "* ]] && c="(none)"\n'
        '  printf "%s:\\n  Installed: (none)\\n  Candidate: %s\\n" "$p" "$c"; done\n'
    ),
    "apt-get": "exit 0\n",
    "flatpak": "exit 0\n",
}
# zypper: `search` lists every name but STUB_MISSING as a package.
SUSE_STUBS = {
    "rpm": FEDORA_STUBS["rpm"],
    "zypper": (
        '[[ "$LC_ALL" == C ]] || exit 1; [[ "$*" == *" info "* ]] && { echo "Version : 30.0"; exit 0; }\n'
        'for a in "$@"; do [[ "$a" == search ]] && s=1; done\n'
        '[[ -n "${s:-}" ]] || exit 0\n'
        '[[ " $* " == *" --provides "* ]] && exit 104\n'
        'echo "S | Name | Summary | Type"; echo "--+------+---------+-----"\n'
        'for p in "$@"; do [[ "$p" == -* || "$p" == search || "$p" == package ]] && continue\n'
        '  [[ " ${STUB_MISSING:-} " == *" $p "* ]] || echo "  | $p | x | package"; done\n'
    ),
    "flatpak": "exit 0\n",
}
# The built binary: knows install/doctor/version; --exclusive only with
# FAKE_EXCLUSIVE (Part E builds). Like the real one: `install --help` is an
# unknown target, `install --exclusive --help` prints the exclusive help,
# and `install hyprland --exclusive` without -y reads its answer from stdin
# (EOF under the installer: aborted, nothing changed).
FAKE_BIN = (
    "#!/bin/bash\n"
    + LOGGER
    + 'case "$1" in version) echo 0.0.0 ;; doctor) echo "doctor: fine"; exit "${FAKE_DOCTOR_RC:-0}" ;; esac\n'
    + '[[ "$*" == "install --help" ]] && { echo "Unknown target \'--help\'" >&2; exit 1; }\n'
    + 'if [[ "$*" == "install --exclusive --help" ]]; then\n'
    + '  [[ -n "${FAKE_EXCLUSIVE:-}" ]] && { echo "Usage: yozakura install hyprland --exclusive [-y]"; exit 0; }\n'
    + '  echo "Unknown target \'--exclusive\'" >&2; exit 1\n'
    + "fi\n"
    + 'if [[ "$1 $2 $3" == "install hyprland --exclusive" && " $* " != *" -y "* ]]; then\n'
    + '  read -r ans || { echo "Aborted; nothing changed."; exit 0; }\n'
    + "fi\n"
    + "exit 0\n"
)
SCRIPTS = {
    # Fails like a voice build without network; knows --vulkan) like Part B's.
    "voice_setup.sh": 'case "$1" in --vulkan) ;; esac\necho "fatal: unable to access github.com" >&2\nexit 1\n',
    "depth_setup.sh": "exit 0\n",
    "install-sddm-theme.sh": "exit 0\n",
    "deps/quickshell.sh": "exit 0\n",
    "deps/matugen.sh": "exit 0\n",
    "deps/starship.sh": "exit 0\n",
}
# --dry-run: every command that could change something writes a marker and
# fails; only the reads the plan needs (pacman -T/-Qq, systemctl
# is-active/is-enabled, go version, curl to stdout) are allowed through.
LOUD = 'printf "%s\\n" "${0##*/} $*" >>"$DRY_MARKER"\nexit 97\n'
DRY_STUBS = {
    name: LOUD
    for name in (
        "sudo pkexec git make reboot install ln mkdir rm mv cp chmod mktemp touch tee unzip fc-cache makepkg"
    ).split()
}
DRY_STUBS.update(
    {
        "pacman": 'case "$1" in -T) shift; printf "%s\\n" "$@"; exit 0 ;; -Qq | -Q | -Slq) exit 1 ;; esac\n' + LOUD,
        "systemctl": 'case "$1" in is-active | is-enabled) exit 1 ;; esac\n' + LOUD,
        "dnf": '[[ "$2" == repoquery ]] && echo 30.0; [[ "$1" == --version ]] && { echo "dnf5 version 5.2"; exit 0; }\n' + LOUD,
        "go": '[[ "$1" == version ]] && { [[ $# -eq 1 ]] && echo "go version go1.24.0 linux/amd64"; exit 0; }\n' + LOUD,
        # Reads to stdout only; a file:// URL is served (the package list).
        "curl": (
            'for a in "$@"; do [[ "$a" == -o ]] && { ' + LOUD.replace("\n", "; ", 1) + "}; done\n"
            'u="${*: -1}"; [[ "$u" == file://* ]] && exec cat "${u#file://}"\nexit 22\n'
        ),
    }
)
# The host decides whether the SDDM question comes (detect_system reads the
# real display-manager link; has_systemd the real /run/systemd/system).
ASKS_SDDM = not os.path.islink("/etc/systemd/system/display-manager.service") and os.path.isdir("/run/systemd/system")

OS_RELEASE = {
    "arch": 'ID=arch\nPRETTY_NAME="Arch Linux"\n',
    "fedora": 'ID=fedora\nPRETTY_NAME="Fedora Linux 42"\n',
    "suse": 'ID="opensuse-tumbleweed"\nID_LIKE="opensuse suse"\nPRETTY_NAME="openSUSE Tumbleweed"\n',
    "debian": 'ID=debian\nPRETTY_NAME="Debian GNU/Linux 13 (trixie)"\n',
    "nixos": 'ID=nixos\nPRETTY_NAME="NixOS 25.05 (Warbler)"\n',
}
FAMILY_STUBS = {"arch": ARCH_STUBS, "fedora": FEDORA_STUBS, "suse": SUSE_STUBS, "debian": DEBIAN_STUBS}


class Sandbox:
    def __init__(self, distro="arch", strict=False, tools=TOOLS):
        self.root = Path(tempfile.mkdtemp(prefix="install-sh-"))
        self.bin = self.root / "bin"
        self.home = self.root / "home"
        self.src = self.home / ".local/src/yozakura"
        self.log = self.root / "argv.log"
        self.bin.mkdir()
        for tool in tools:
            real = shutil.which(tool)
            assert real, f"missing host tool {tool}"
            (self.bin / tool).symlink_to(real)
        stubs = dict(STUBS, **FAMILY_STUBS[distro])
        if strict:
            stubs.update({k: v for k, v in DRY_STUBS.items() if k not in ("pacman", "dnf") or k in stubs})
        for name, body in stubs.items():
            if (self.bin / name).is_symlink():
                (self.bin / name).unlink()
            self._script(self.bin / name, "#!/bin/bash\n" + LOGGER + body)
        self._script(self.root / "fake-yozakura", FAKE_BIN)
        # An existing checkout (sync_repo fetches it; load_deps reads its list).
        (self.src / ".git").mkdir(parents=True)
        (self.src / "version").write_text("0.0.0\n")
        deps = self.src / "backend/pkg/deps"
        deps.mkdir(parents=True)
        shutil.copy(REPO / "backend/pkg/deps/packages.tsv", deps / "packages.tsv")
        for name, body in SCRIPTS.items():
            self._script(self.src / "scripts" / name, "#!/bin/bash\n" + LOGGER + body)
        self.os_release = self.root / "os-release"
        self.os_release.write_text(OS_RELEASE[distro])
        (self.root / "sysbin").mkdir()
        (self.root / "tmp").mkdir()
        self.marker = self.root / "dry-marker"
        self.extra_env = {}

    @staticmethod
    def _script(path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)
        path.chmod(0o755)

    def env(self):
        return {
            "PATH": str(self.bin),
            "HOME": str(self.home),
            "LANG": "C.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "STUB_LOG": str(self.log),
            "FAKE_BIN": str(self.root / "fake-yozakura"),
            "YOZAKURA_OS_RELEASE": str(self.os_release),
            "YOZAKURA_RAW_BASE": "file:///nonexistent",
            "YOZAKURA_GPU": "AMD",
            "YOZAKURA_SYS_BIN": str(self.root / "sysbin"),
            "CUDA_PATH": str(self.root / "no-cuda"),
            "TMPDIR": str(self.root / "tmp"),
            "DRY_MARKER": str(self.marker),
            # No background `sudo -n true; sleep 50` loop outliving a run.
            "YOZAKURA_NO_SUDO_KEEPALIVE": "1",
            **self.extra_env,
        }

    def run(self, *args, answers=None):
        """Runs install.sh; with answers, on a pseudo-terminal that types them.
        Returns (exit code, stderr, what the terminal showed)."""
        self.log.write_text("")
        err_path = self.root / "stderr"
        shown = []
        with open(err_path, "w") as err:
            if answers is None:
                proc = subprocess.Popen(
                    ["bash", str(INSTALL), *args],
                    env=self.env(),
                    stdin=subprocess.DEVNULL,
                    stdout=err,
                    stderr=err,
                    start_new_session=True,
                )
                rc = proc.wait(timeout=120)
            else:
                rc = self._run_on_tty(args, answers, err, shown)
        # Dry-run notes wrap long commands; join them back for matching.
        err = re.sub(r"\n    \S {3,}", " ", err_path.read_text())
        return rc, err, "".join(shown)

    def _run_on_tty(self, args, answers, err, shown):
        """Runs install.sh with a pseudo-terminal as its controlling terminal
        (/dev/tty) and stdout/stderr in err; the terminal output goes to shown.
        The parent keeps the slave open so nothing written is lost on exit."""
        master, slave = pty.openpty()
        name = os.ttyname(slave)
        pid = os.fork()
        if pid == 0:
            os.setsid()
            os.close(os.open(name, os.O_RDWR))  # becomes the controlling tty
            os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
            os.dup2(err.fileno(), 1)
            os.dup2(err.fileno(), 2)
            os.execve("/bin/bash", ["bash", str(INSTALL), *args], self.env())
        os.write(master, answers.encode())
        done = threading.Event()

        def drain():
            while True:
                ready, _, _ = select.select([master], [], [], 0.05)
                if ready:
                    shown.append(os.read(master, 4096).decode(errors="replace"))
                elif done.is_set():
                    return

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        rc = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
        done.set()
        reader.join(timeout=5)
        os.close(master)
        os.close(slave)
        return rc

    def calls(self, prog):
        """The logged argv lists of one stub."""
        out = []
        for line in self.log.read_text().splitlines():
            parts = line.split("\t")
            if parts[0] == prog:
                out.append(parts[1:])
        return out

    def snapshot(self):
        """Every path under the sandbox (but the run's own logs) with its type,
        mode, mtime and content: two equal snapshots mean nothing changed."""
        out = {}
        for path in sorted(self.root.rglob("*")):
            rel = str(path.relative_to(self.root))
            if rel in ("argv.log", "stderr", "dry-marker"):
                continue
            st = path.lstat()
            if path.is_symlink():
                out[rel] = ("link", os.readlink(path))
            elif path.is_dir():
                out[rel] = ("dir", st.st_mode, st.st_mtime_ns)
            else:
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                out[rel] = ("file", st.st_mode, st.st_mtime_ns, digest)
        return out

    def cleanup(self):
        shutil.rmtree(self.root, ignore_errors=True)


FAILURES = []


def check(cond, msg, context=""):
    if not cond:
        FAILURES.append(msg)
        print(f"FAIL: {msg}", file=sys.stderr)
        if context:
            print(context[-3000:], file=sys.stderr)


def pacman_upgrades(sb):
    return [c[1:] for c in sb.calls("sudo") if c[:2] == ["pacman", "-Syu"]]


def test_dry_run_niri_plan():
    sb = Sandbox("arch")
    try:
        rc, err, _ = sb.run("--compositor", "niri", "-y", "--no-sddm", "--dry-run")
        check(rc == 0, f"dry run exit {rc}", err)
        for pkg in ("niri", "xwayland-satellite", "xdg-desktop-portal-gnome", "hyprpolkitagent"):
            check(re.search(rf"(?<![\w-]){re.escape(pkg)}(?![\w-])", err), f"niri plan lacks {pkg}", err)
        check(not re.search(r"(?<![\w-])hyprland(?![\w-])", err), "niri plan installs hyprland", err)
        check("xdg-desktop-portal-hyprland" not in err, "niri plan installs the Hyprland portal", err)
        check(".config/niri/config.kdl" in err, "niri plan does not name the niri config", err)
        check("yozakura-sys" in err, "plan does not show the system helper", err)
        check(not pacman_upgrades(sb) and not sb.calls("yozakura"), "dry run changed something", sb.log.read_text())
        check(not (sb.home / ".local/share/yozakura/compositor").exists(), "dry run wrote the compositor file")
    finally:
        sb.cleanup()


def test_fedora_mango_falls_back_and_niri_hint():
    sb = Sandbox("fedora")
    try:
        rc, err, _ = sb.run("--compositor", "mango", "-y", "--no-sddm", "--dry-run")
        check(rc == 0, f"fedora mango dry run exit {rc}", err)
        check("not packaged" in err and "Hyprland" in err, "mango on Fedora does not fall back to Hyprland", err)
        check(re.search(r"(?<![\w-])hyprland(?![\w-])", err), "fallback plan lacks the hyprland package", err)
        rc, err, _ = sb.run("--compositor", "niri", "-y", "--no-sddm", "--dry-run")
        check(rc == 0 and "yalter/niri" in err, "niri on Fedora shows no COPR hint", err)
    finally:
        sb.cleanup()


def test_yes_install_optional_failure_does_not_abort():
    sb = Sandbox("arch")
    try:
        rc, err, _ = sb.run("--compositor", "niri", "-y", "--no-sddm", "--with-voice")
        check(rc == 0, f"install with a failing voice step exit {rc}", err)
        ups = pacman_upgrades(sb)
        check(len(ups) == 1 and "--noconfirm" in ups[0], f"-y upgrade lacks --noconfirm: {ups}")
        installs = [c for c in sb.calls("yozakura") if c[:1] == ["install"]]
        check(["install", "niri"] in installs, f"'yozakura install niri' not run: {installs}")
        check(["install", "hyprland"] not in installs, "Hyprland config installed for niri")
        compositor = sb.home / ".local/share/yozakura/compositor"
        check(compositor.exists() and compositor.read_text().strip() == "niri", "compositor file not written")
        voice = sb.calls("voice_setup.sh")
        check(voice == [["--vulkan"]], f"voice on AMD not built with --vulkan: {voice}")
        check(re.search(r"voice: failed \(see log\)", err), "summary lacks the voice failure", err)
        check("an optional part failed" in err and "blossoms are out" not in err, "optional failure has an unqualified headline", err)
        check(any("doctor" in c for c in sb.calls("yozakura")), "doctor did not run after the failure")
        helper = [c for c in sb.calls("sudo") if c[:1] == ["install"]]
        check(
            helper
            == [
                [
                    "install",
                    "-D",
                    "-o",
                    "root",
                    "-g",
                    "root",
                    "-m",
                    "0755",
                    str(sb.home / ".local/bin/yozakura"),
                    "/usr/local/lib/yozakura/yozakura-sys",
                ]
            ],
            f"system helper not installed root-owned: {helper}",
        )
        check(["reboot"] not in sb.calls("systemctl"), "-y rebooted")
    finally:
        sb.cleanup()


# The polkit line of the user's Hyprland entry: the text is the one
# backend/cmd/yozakura/hypr_polkit.go writes and goodbye removes
# (hypr_polkit_test.go checks both against the same literals).
OLD_POLKIT = {
    "hyprland.conf": "exec-once = systemctl --user start hyprpolkitagent # yozakura: polkit",
    "hyprland.lua": 'hl.on("hyprland.start", function() hl.exec_cmd("systemctl --user start hyprpolkitagent") end) -- yozakura: polkit',
}


def new_polkit(name, bin_path):
    cmd = f"{bin_path} polkit-fallback"
    if name.endswith(".lua"):
        return f'hl.on("hyprland.start", function() hl.exec_cmd("{cmd}") end) -- yozakura: polkit'
    return f"exec-once = {cmd} # yozakura: polkit"


def test_hyprland_polkit_fallback_line():
    for name in ("hyprland.conf", "hyprland.lua"):
        # A fresh install: the line runs the installed binary's fallback verb.
        sb = Sandbox("arch")
        try:
            hypr = sb.home / ".config/hypr"
            hypr.mkdir(parents=True)
            entry = hypr / name
            if name.endswith(".conf"):
                entry.write_text("monitor = , preferred, auto, 1\n")
            rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-sddm")
            check(rc == 0, f"{name}: hyprland install exit {rc}", err)
            check(["install", "hyprland"] in sb.calls("yozakura"), f"{name}: 'install hyprland' not run", sb.log.read_text())
            want = new_polkit(name, sb.home / ".local/bin/yozakura")
            text = entry.read_text() if entry.exists() else ""
            check(text.splitlines().count(want) == 1, f"{name}: fresh install lacks {want!r}", text)
            check("hyprpolkitagent" not in text, f"{name}: still starts hyprpolkitagent directly", text)
            # A re-run adds nothing.
            rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-sddm")
            again = entry.read_text() if entry.exists() else ""
            check(again == text, f"{name}: re-run changed the entry", again)

            # An install that has our old line: left to the binary's repair
            # ('install hyprland', Go tests), never a second agent line.
            entry.write_text("misc {\n}\n\n" + OLD_POLKIT[name] + "\n")
            rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-sddm")
            check(rc == 0, f"{name}: re-install exit {rc}", err)
            check(["install", "hyprland"] in sb.calls("yozakura"), f"{name}: repair not run", sb.log.read_text())
            check(entry.read_text().count("polkit") == 2, f"{name}: second polkit line added", entry.read_text())

            # The user's own agent line stays the only one.
            own = "exec-once = /usr/lib/polkit-kde-authentication-agent-1\n"
            entry.write_text(own)
            rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-sddm")
            check(entry.read_text() == own, f"{name}: the user's polkit line was touched", entry.read_text())
        finally:
            sb.cleanup()

    # Dry run: names the fallback verb, writes nothing.
    sb = Sandbox("arch", strict=True)
    try:
        before = sb.snapshot()
        rc, err, _ = sb.run("--dry-run", "-y", "--compositor", "hyprland", "--no-sddm")
        check(rc == 0, f"polkit dry run exit {rc}", err)
        check_untouched(sb, before, err)
        check(
            re.search(r"would run: append '~/\.local/bin/yozakura polkit-fallback' to ~/\.config/hypr/hyprland\.lua", err),
            "dry run does not show the polkit-fallback line",
            err,
        )
        check("polkit-fallback': the fallback polkit agent" in err, "plan does not name the fallback line", err)
        check("hyprpolkitagent autostart" not in err, "dry run still describes the old line", err)
    finally:
        sb.cleanup()


def test_attended_install_menu_and_reboot():
    sb = Sandbox("arch")
    try:
        # Menu: 2 = niri; Proceed: y; Reboot: y.
        rc, err, shown = sb.run("--no-sddm", answers="2\ny\ny\n")
        check(rc == 0, f"attended install exit {rc}", err + shown)
        check("Choose your compositor" in err, "no compositor menu", err)
        ups = pacman_upgrades(sb)
        check(len(ups) == 1 and "--noconfirm" not in ups[0], f"attended upgrade has --noconfirm: {ups}")
        check(["install", "niri"] in sb.calls("yozakura"), "menu choice 2 did not pick niri", sb.log.read_text())
        check("Reboot now to start Yozakura?" in shown, "no reboot question", shown)
        check(["reboot"] in sb.calls("systemctl"), "answered yes but did not reboot", sb.log.read_text())

        # A re-run keeps the compositor and asks neither it nor the reboot.
        rc, err, shown = sb.run("--no-sddm", answers="y\n")
        check(rc == 0, f"re-run exit {rc}", err + shown)
        check("Choose your compositor" not in err, "re-run asked for the compositor again", err)
        check(["install", "niri"] in sb.calls("yozakura"), "re-run lost the configured compositor", sb.log.read_text())
        check("Reboot now" not in shown and ["reboot"] not in sb.calls("systemctl"), "re-run offered a reboot", shown)
    finally:
        sb.cleanup()


def test_headless_without_yes_upgrades_noconfirm():
    sb = Sandbox("arch")
    try:
        rc, err, _ = sb.run("--compositor", "niri", "--no-sddm")
        check(rc == 0, f"headless install exit {rc}", err)
        ups = pacman_upgrades(sb)
        check(len(ups) == 1 and "--noconfirm" in ups[0], f"headless upgrade lacks --noconfirm: {ups}")
        check(["reboot"] not in sb.calls("systemctl"), "headless run rebooted")
    finally:
        sb.cleanup()


def test_exclusive_needs_a_binary_that_knows_it():
    sb = Sandbox("arch")
    try:
        rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-deps", "--exclusive")
        installs = [c for c in sb.calls("yozakura") if c[:1] == ["install"]]
        check(rc == 0 and "--exclusive skipped" in err, "no skip warning for a binary without --exclusive", err)
        check(not any(c[:3] == ["install", "hyprland", "--exclusive"] for c in installs), f"--exclusive run anyway: {installs}")
        sb.extra_env["FAKE_EXCLUSIVE"] = "1"
        rc, err, _ = sb.run("--compositor", "hyprland", "-y", "--no-deps", "--exclusive")
        installs = [c for c in sb.calls("yozakura") if c[:1] == ["install"]]
        check(rc == 0 and ["install", "hyprland", "--exclusive", "-y"] in installs,
              f"--exclusive not run with -y (the plan was confirmed already): {installs}", err)
    finally:
        sb.cleanup()


def test_fedora_menu_has_no_mango():
    sb = Sandbox("fedora")
    try:
        # Menu: 1; Proceed: n (the dry run would otherwise walk on).
        rc, err, shown = sb.run("--no-sddm", "--dry-run", answers="1\nn\n")
        check(rc == 0 and "Choose your compositor" in err, "no compositor menu on Fedora", err + shown)
        check(not re.search(r"\d\s+Mango", err), "Fedora menu offers Mango", err)
        check("Mango is not listed" in err, "Fedora menu does not say why Mango is missing", err)
        check("[1-2," in shown, "Fedora menu prompt is not 1-2", shown)
        check("asks to confirm" not in err, "Fedora plan says dnf asks to confirm", err)
    finally:
        sb.cleanup()


def test_voice_and_depth_flags_on_nvidia():
    sb = Sandbox("arch")
    try:
        sb.extra_env["YOZAKURA_GPU"] = "NVIDIA"
        rc, err, _ = sb.run("--compositor", "niri", "-y", "--no-deps", "--with-voice", "--with-depth")
        check(rc == 0, f"nvidia install exit {rc}", err)
        check(sb.calls("voice_setup.sh") == [["--cpu"]], f"NVIDIA without nvcc not --cpu: {sb.calls('voice_setup.sh')}")
        check(sb.calls("depth_setup.sh") == [["--gpu"]], f"NVIDIA depth not --gpu: {sb.calls('depth_setup.sh')}")
        cuda = sb.root / "cuda"
        Sandbox._script(cuda / "bin/nvcc", "#!/bin/bash\n")
        sb.extra_env["CUDA_PATH"] = str(cuda)
        sb.run("--compositor", "niri", "-y", "--no-deps", "--with-voice")
        check(sb.calls("voice_setup.sh") == [[]], f"NVIDIA with nvcc not CUDA (no flag): {sb.calls('voice_setup.sh')}")
    finally:
        sb.cleanup()


def test_helper_without_sudo_is_a_warning():
    sb = Sandbox("arch")
    try:
        # Binaries on PATH: nothing else needs sudo; sudo itself refuses.
        sb.extra_env.update(STUB_SUDO_DENY="1", YOZAKURA_BIN_DIR=str(sb.bin))
        rc, err, _ = sb.run("--compositor", "niri", "-y", "--no-deps")
        check(rc == 0, f"install without sudo exit {rc}", err)
        check("sudo cannot run here" in err, "no warning about the missing helper", err)
        check("system helper: failed (see log)" in err, "summary lacks the helper", err)
        check(not [c for c in sb.calls("sudo") if c[:1] == ["install"]], "helper installed without sudo")
        check(["install", "niri"] in sb.calls("yozakura"), "install stopped at the helper", sb.log.read_text())
    finally:
        sb.cleanup()


DRY_ALLOWED = {"paru", "pacman", "systemctl", "go", "curl", "fc-list", "rpm", "dnf"}


def check_untouched(sb, before, err):
    check(not sb.marker.exists(), "dry run executed a command", sb.marker.read_text() if sb.marker.exists() else "")
    progs = {line.split("\t")[0] for line in sb.log.read_text().splitlines()}
    check(progs <= DRY_ALLOWED, f"dry run ran {sorted(progs - DRY_ALLOWED)}", sb.log.read_text())
    after = sb.snapshot()
    changed = sorted(k for k in before.keys() | after.keys() if before.get(k) != after.get(k))
    check(not changed, f"dry run changed the sandbox: {changed[:10]}", err)


def test_dry_run_walks_everything_headless():
    sb = Sandbox("arch", strict=True)
    try:
        # A first install: no checkout yet, so the clone is shown too.
        sb.extra_env["YOZAKURA_SRC"] = str(sb.root / "fresh-src")
        raw = sb.root / "raw/backend/pkg/deps"
        raw.mkdir(parents=True)
        shutil.copy(REPO / "backend/pkg/deps/packages.tsv", raw)
        sb.extra_env["YOZAKURA_RAW_BASE"] = "file://" + str(sb.root / "raw")
        before = sb.snapshot()
        rc, err, _ = sb.run(
            "--dry-run", "-y", "--compositor", "hyprland", "--with-voice", "--with-depth", "--with-sddm", "--exclusive"
        )
        check(rc == 0, f"headless dry run exit {rc}", err)
        check_untouched(sb, before, err)
        lines = err.splitlines()
        check(sum("DRY RUN" in line for line in lines) >= 2, "no DRY RUN banner at the top and the bottom", err)
        for want in (
            r"would run: sudo pacman -Syu --needed --noconfirm .*hyprland",
            r"would run: git clone .* " + re.escape(str(sb.root / "fresh-src")),
            r"would run: make -C \S+ build",
            r"would run: install -m 755 ",
            r"would write: ~/\.local/share/yozakura/shell_repo",
            r"would run: sudo install -D -o root -g root -m 0755 .*yozakura-sys",
            r"would write: ~/\.local/share/yozakura/compositor",
            r"would run: \S+/yozakura install hyprland$",
            r"would run: \S+/yozakura install hyprland --exclusive -y",
            r"would run: bash \S+/voice_setup\.sh",
            r"would run: bash \S+/depth_setup\.sh",
            r"would run: sudo bash \S+/install-sddm-theme\.sh",
            r"would run: \S+/yozakura doctor --with voice,depth,sddm",
            r"yozakura onboarding --dry-run",
        ):
            check(re.search(want, err, re.M), f"dry run does not show {want!r}", err)
        if os.path.isdir("/run/systemd/system"):
            check(re.search(r"would run: sudo systemctl enable", err), "services not shown", err)
        check("would run: systemctl reboot" not in err, "-y dry run offers a reboot", err)
        check("NEEDS ATTENTION" not in err, "dry run reports failures", err)
    finally:
        sb.cleanup()


def test_dry_run_fedora_and_update():
    for distro, args, want in (
        ("fedora", ("--dry-run", "-y", "--compositor", "niri"), r"would run: sudo dnf install -y .*niri"),
        ("arch", ("--update", "--dry-run"), r"would run: make -C \S+ build"),
    ):
        sb = Sandbox(distro, strict=True)
        try:
            before = sb.snapshot()
            rc, err, _ = sb.run(*args)
            check(rc == 0, f"{distro} {args} exit {rc}", err)
            check_untouched(sb, before, err)
            check(re.search(want, err), f"{distro} {args} does not show {want!r}", err)
            check(err.count("DRY RUN") >= 2, f"{distro} {args} lacks the DRY RUN lines", err)
        finally:
            sb.cleanup()


def test_dry_run_interactive_walkthrough():
    sb = Sandbox("arch", strict=True)
    try:
        before = sb.snapshot()
        # Menu: 2 = niri; SDDM (when the host has no login manager): no;
        # Proceed: y; Reboot: y.
        answers = "2\n" + ("n\n" if ASKS_SDDM else "") + "y\ny\n"
        rc, err, shown = sb.run("--dry-run", answers=answers)
        check(rc == 0, f"interactive dry run exit {rc}", err + shown)
        check_untouched(sb, before, err + shown)
        check("Choose your compositor" in err, "no compositor menu", err)
        check(("No login screen found" in shown) == ASKS_SDDM, "SDDM question mismatch", shown)
        check("Proceed?" in shown and "Reboot now to start Yozakura?" in shown, "a question is missing", shown)
        check(
            re.search(r"would run: sudo pacman -Syu --needed (?!.*--noconfirm).*niri", err),
            "attended pacman not shown",
            err,
        )
        check(re.search(r"would run: \S+/yozakura install niri$", err, re.M), "niri config step not shown", err)
        check("would run: systemctl reboot" in err, "reboot not shown", err)
        check("yozakura onboarding --dry-run" in err, "no onboarding dry-run hint", err)
        check("opens by itself" in err, "hint does not say the wizard opens after a reboot", err)
        tail = "\n".join(err.rstrip().splitlines()[-15:])
        check("DRY RUN" in tail, "no closing DRY RUN line", tail)
    finally:
        sb.cleanup()


def sudo_calls(sb, *prefix):
    return [c for c in sb.calls("sudo") if c[: len(prefix)] == list(prefix)]


def test_debian_without_awk_builds_what_apt_lacks():
    sb = Sandbox("debian", tools=[t for t in TOOLS if t != "awk"])
    try:
        sb.extra_env["STUB_MISSING"] = "gpu-screen-recorder hyprland"
        sb.extra_env["STUB_INSTALLED"] = "curl"
        rc, err, _ = sb.run("-y", "--compositor", "hyprland", "--no-sddm")
        check(rc == 1 and "hyprland is unavailable" in err, "missing compositor not blocked", err)
        check(not any("install" in c for c in sb.calls("sudo")), "installed apps without a compositor")
        sb.extra_env.update(STUB_MISSING="gpu-screen-recorder", STUB_VERSION="0.53.3+ds-4")
        rc, err, _ = sb.run("-y", "--compositor", "hyprland", "--no-sddm")
        check(rc == 1 and "requires >= 0.56" in err, "old Hyprland accepted", err)
        sb.extra_env["STUB_VERSION"] = "30.0"
        rc, err, _ = sb.run("-y", "--compositor", "hyprland", "--no-sddm", "--with-tools")
        check(rc == 0, f"debian install exit {rc}", err)
        apt = [c[3:] for c in sudo_calls(sb, "env", "DEBIAN_FRONTEND=noninteractive", "apt-get")]
        check(any("update" in c for c in apt), f"no apt-get update: {apt}")
        installs = [c for c in apt if "install" in c]
        check(len(installs) > 1, f"optional packages not separate: {apt}")
        pkgs = installs[0] if installs else []
        check("kitty" in pkgs and "qml6-module-qtquick-effects" in pkgs, f"apt install lacks packages: {pkgs}")
        check("curl" not in pkgs, f"installed package planned again: {pkgs}")
        check("gpu-screen-recorder" not in pkgs and "hyprland" in pkgs, f"unavailable packages installed: {pkgs}")
        check(not any(p.startswith(("src:", "flatpak:", "aur:")) for p in pkgs), f"tokens passed to apt: {pkgs}")
        check(sb.calls("quickshell.sh") == [["debian"]], f"quickshell not built: {sb.calls('quickshell.sh')}")
        check(sb.calls("matugen.sh") == [[]], f"matugen not fetched: {sb.calls('matugen.sh')}")
        flat = [c for c in sb.calls("flatpak") if "install" in c]
        check(flat and flat[0][-1] == "be.alexandervanhee.gradia", f"gradia not from Flathub: {sb.calls('flatpak')}")
        check(["make-env", "GOTOOLCHAIN=auto"] in [ln.split("\t") for ln in sb.log.read_text().splitlines()],
              "make did not run with GOTOOLCHAIN=auto", sb.log.read_text())
        check(not any(c[:1] == ["--fix-broken"] for c in apt), "--fix-broken without --force")
    finally:
        sb.cleanup()


def test_arch_force_replaces_conflicts():
    sb = Sandbox("arch")
    try:
        sb.extra_env["STUB_INSTALLED"] = "tlp pulseaudio archlinux-keyring"
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        ups = pacman_upgrades(sb)
        check(rc == 0 and ups, f"plain install exit {rc}", err)
        check(ups and "power-profiles-daemon" not in ups[0] and "pipewire-pulse" not in ups[0],
              f"clashing packages planned without --force: {ups}")
        check(ups and "--ask=4" not in ups[0], "--ask=4 without --force")
        rc, err, _ = sb.run("-y", "--force", "--compositor", "niri", "--no-sddm")
        check(rc == 0, f"--force install exit {rc}", err)
        ups = pacman_upgrades(sb)
        check(len(ups) == 1 and "--ask=4" in ups[0], f"--force upgrade lacks --ask=4: {ups}")
        check(ups and "power-profiles-daemon" in ups[0] and "pipewire-pulse" in ups[0], f"--force skipped rivals: {ups}")
        check("Replaces     tlp by power-profiles-daemon" in err and "pulseaudio by pipewire-pulse" in err,
              "plan does not list the replacements", err)
        keys = sudo_calls(sb, "pacman", "-Sy")
        check(keys == [["pacman", "-Sy", "--needed", "--noconfirm", "archlinux-keyring"]], f"keyring not refreshed: {keys}")
    finally:
        sb.cleanup()


def test_arch_package_missing_from_repos():
    tsv = (REPO / "backend/pkg/deps/packages.tsv").read_text()
    names = {p for line in tsv.splitlines() if line and not line.startswith("#")
             for p in line.split("\t")[3].split() if ":" not in p}
    sb = Sandbox("arch")
    try:
        sb.extra_env["STUB_REPO"] = " ".join(sorted(names - {"quickshell"}) + ["pipewire-jack", "base-devel"])
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        check(rc == 0, f"exit {rc}", err)
        ups = pacman_upgrades(sb)
        check(ups and "quickshell" not in ups[0], f"pacman asked for a package it lacks: {ups}")
        aur = [c for c in sb.calls("paru") if "-S" in c]
        check(not aur and sb.calls("quickshell.sh") == [["arch"]], "missing repo package must use the source builder")
        rc, err, _ = sb.run("-y", "--no-aur", "--compositor", "niri", "--no-sddm")
        check(rc == 0 and sb.calls("quickshell.sh") == [["arch"]], f"--no-aur did not build quickshell: {sb.calls('quickshell.sh')}", err)
    finally:
        sb.cleanup()


def test_suse_force_upgrades_and_resolves():
    sb = Sandbox("suse")
    try:
        sb.extra_env["STUB_MISSING"] = "cava"
        rc, err, _ = sb.run("-y", "--force", "--compositor", "niri", "--no-sddm")
        check(rc == 0, f"suse install exit {rc}", err)
        zyp = [c[3:] for c in sudo_calls(sb, "env", "ZYPP_LOCK_TIMEOUT=300", "zypper")]
        check(["--non-interactive", "refresh"] in zyp, f"no zypper refresh: {zyp}")
        check(any(c[1:2] == ["dup"] for c in zyp), f"--force on Tumbleweed did not dup: {zyp}")
        inst = [c for c in zyp if c[1:2] == ["install"]]
        check(inst and "--force-resolution" in inst[0] and "niri" in inst[0], f"install lacks --force-resolution: {inst}")
        check(inst and "cava" not in inst[0], f"unavailable cava installed: {inst}")
        check(sb.calls("quickshell.sh") == [["suse", "--force"]], f"quickshell not rebuilt: {sb.calls('quickshell.sh')}")
        check("zypper dup" in err, "plan does not show the upgrade", err)
    finally:
        sb.cleanup()


def test_arch_profiles_and_retry():
    sb = Sandbox("arch")
    try:
        # Even with an installed font, a failed helper is retried on the next run.
        (sb.bin / "paru").unlink()
        rc, err, _ = sb.run("-y", "--minimal", "--compositor", "niri")
        check(rc == 0 and "AUR helper (yay): failed" in err, "helper failure not reported", err)
        pkgs = pacman_upgrades(sb)[0]
        check("base-devel" in pkgs and "kitty" in pkgs and "bluez" not in pkgs and "cava" not in pkgs, "minimal profile", err)
        Sandbox._script(sb.bin / "makepkg", "#!/bin/bash\n" + LOGGER + 'touch "$PKGDEST/yay-bin-13.1-1-x86_64.pkg.tar.zst"\n')
        original = (sb.bin / "sudo").read_text()
        Sandbox._script(sb.bin / "sudo", original.replace(LOGGER, LOGGER + (
            'if [[ "$*" == *"pacman -U"* ]]; then cp "$HOME/.local/src/yozakura/yozakura" "${0%/*}/yay"; fi\n'
        )))
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        check(rc == 0 and "AUR helper (yay): failed" not in err, "retry failed", err)
        check(sb.calls("makepkg") == [["--noconfirm"]], "makepkg must never run sudo -k", err)
        check(any(c[:3] == ["-n", "pacman", "-U"] for c in sb.calls("sudo")), "no noninteractive pacman -U", err)
        check(["--version"] in sb.calls("yay"), "helper not verified", err)
        (sb.bin / "yay").unlink()
        rc, err, _ = sb.run("-y", "--no-aur", "--compositor", "niri", "--no-sddm")
        check(rc == 0 and not sb.calls("makepkg") and "base-devel" not in pacman_upgrades(sb)[0], "--no-aur", err)
    finally:
        sb.cleanup()


def terminal_sets(sb):
    return {c[2]: c[3] for c in sb.calls("yozakura") if c[:2] == ["config", "set"] and c[2].startswith("terminal.")}


def test_fresh_install_sets_up_fish_in_kitty():
    full = {"terminal.shell": "fish", "terminal.fastfetchPreset": "sakura", "terminal.greeting": "fastfetch", "terminal.enabled": "true"}
    sb = Sandbox("arch")
    args = ("-y", "--compositor", "niri", "--no-sddm")
    saved = sb.home / ".local/share/yozakura/compositor"
    conf = sb.home / ".config"

    def fresh(shell="/bin/bash"):
        for name in ("compositor", "shell_repo"):
            (saved.parent / name).unlink(missing_ok=True)
        (sb.bin / "getent").unlink(missing_ok=True)  # a link to the real one
        Sandbox._script(sb.bin / "getent", f'#!/bin/bash\n[[ "$1" == passwd ]] && echo "u:x:1000:1000::/home/u:{shell}"\nexit 0\n')

    try:
        Sandbox._script(sb.bin / "fish", "#!/bin/bash\nexit 0\n")
        fresh()
        rc, err, _ = sb.run(*args)
        check(rc == 0 and terminal_sets(sb) == full, f"fresh install: {terminal_sets(sb)}", err)
        check({"fish", "starship", "fastfetch", "kitty"} <= set(pacman_upgrades(sb)[0]), "terminal packages", err)
        check(not any("chsh" in c or "usermod" in c and "-s" in c for c in sb.calls("sudo")), "login shell changed")
        rc, err, _ = sb.run(*args)
        check(rc == 0 and not terminal_sets(sb), f"a second run touched the terminal: {terminal_sets(sb)}", err)
        fresh("/usr/bin/zsh")
        (conf / "fastfetch").mkdir(parents=True)
        (conf / "fastfetch/config.jsonc").write_text("{}")
        rc, err, _ = sb.run(*args)
        got = terminal_sets(sb)
        check("terminal.shell" not in got and got.get("terminal.fastfetchPreset") == "own", f"zsh user: {got}", err)
        for opt in ("--no-fish", "--minimal"):
            fresh()
            rc, err, _ = sb.run(*args, opt)
            check(rc == 0 and not terminal_sets(sb) and "fish" not in pacman_upgrades(sb)[0], f"{opt} set up fish", err)
        for kept in ("yozakura/config/terminal.json", f"{LEGACY_ID}/config/bar.json"):
            fresh()
            (conf / kept).parent.mkdir(parents=True)
            (conf / kept).write_text("{}")
            rc, err, _ = sb.run(*args)
            check(rc == 0 and not terminal_sets(sb), f"existing {kept} overridden", err)
            shutil.rmtree(conf / kept.split("/")[0])
        fresh()
        (sb.bin / "fish").unlink()
        rc, err, _ = sb.run(*args)
        check(rc == 0 and not terminal_sets(sb) and "fish is not installed" in err, "fish missing", err)
    finally:
        sb.cleanup()


def test_fedora_fetches_starship():
    sb = Sandbox("fedora")
    try:
        rc, err, _ = sb.run("-y", "--compositor", "hyprland", "--no-sddm")
        check(rc == 0 and sb.calls("starship.sh") == [[]], f"starship not fetched: {sb.calls('starship.sh')}", err)
    finally:
        sb.cleanup()


def systemd_root(sb, dm=None):
    """A systemd host; dm: the unit display-manager.service links to."""
    root = sb.root / "sysroot"
    (root / "run/systemd/system").mkdir(parents=True, exist_ok=True)
    link = root / "etc/systemd/system/display-manager.service"
    link.parent.mkdir(parents=True, exist_ok=True)
    if link.is_symlink():
        link.unlink()
    if dm:
        unit = root / f"usr/lib/systemd/system/{dm}.service"
        unit.parent.mkdir(parents=True, exist_ok=True)
        unit.write_text("")
        link.symlink_to(unit)
    sb.extra_env["YOZAKURA_SYSROOT"] = str(root)


def test_sddm_installed_but_disabled_is_set_up():
    sb = Sandbox("arch")
    try:
        # sddm is installed (an earlier run stopped before its services step)
        # but nothing is linked as display-manager.service.
        systemd_root(sb)
        Sandbox._script(sb.bin / "sddm", "#!/bin/bash\n")
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0, f"exit {rc}", err)
        check("sddm is installed but not enabled" in err, "plan does not say SDDM is off", err)
        check(["systemctl", "enable", "sddm"] in sb.calls("sudo"), "SDDM not enabled", sb.log.read_text())
        check(any(c[:1] == ["bash"] and c[1].endswith("install-sddm-theme.sh") for c in sb.calls("sudo")), "SDDM theme not installed", sb.log.read_text())
        check("pick niri on the new login screen" in err, "next steps do not point at the login screen", err)

        # An enabled login manager: SDDM is left alone.
        systemd_root(sb, dm="gdm")
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0 and re.search(r"Login\s+gdm", err), "gdm not detected", err)
        check(["systemctl", "enable", "sddm"] not in sb.calls("sudo"), "SDDM enabled next to gdm", sb.log.read_text())

        # Enabling SDDM fails: the other services still run, and the summary
        # does not promise a login screen.
        systemd_root(sb)
        sb.extra_env["STUB_SUDO_FAIL"] = "systemctl enable sddm"
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 2, f"failing sddm enable exit {rc}, want 2", err)
        check("is installed, but needs attention" in err and "blossoms are out" not in err, "failed login screen has a success headline", err)
        check(["systemctl", "enable", "--now", "bluetooth"] in sb.calls("sudo"), "bluetooth skipped after sddm failed")
        check(re.search(r"sddm: failed", err), "summary lacks the sddm failure", err)
        check("new login screen" not in err and "niri-session" in err, "next steps promise a login screen", err)
    finally:
        sb.cleanup()


def test_dangling_display_manager_link():
    sb = Sandbox("arch")
    try:
        # display-manager.service still links to a removed gdm: no login
        # manager is enabled; the installed sddm is found and set up.
        systemd_root(sb, dm="gdm")
        (sb.root / "sysroot/usr/lib/systemd/system/gdm.service").unlink()
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0 and re.search(r"Login\s+none: SDDM", err), "dangling link counted as an enabled gdm", err)
        # systemd refuses a plain enable over the stale link: --force.
        check(["systemctl", "enable", "--force", "sddm"] in sb.calls("sudo"), "SDDM not enabled over the dangling link", sb.log.read_text())
        check("sddm: failed" not in err, "enabling SDDM over the dangling link failed", err)
        installed_unit(sb, "sddm.service")
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0 and "sddm is installed but not enabled" in err, "installed sddm behind a dangling link not reported", err)
        check(["systemctl", "enable", "--force", "sddm"] in sb.calls("sudo"), "installed sddm not enabled over the dangling link", sb.log.read_text())
    finally:
        sb.cleanup()


def test_suse_display_manager_unit_is_left_alone():
    sb = Sandbox("suse")
    try:
        # Tumbleweed: display-manager.service is a real unit that starts the
        # login manager update-alternatives selects; no /etc link.
        systemd_root(sb)
        installed_unit(sb, "display-manager.service")
        installed_unit(sb, "sddm.service")
        dms = sb.root / "sysroot/usr/lib/X11/displaymanagers"
        dms.mkdir(parents=True)
        (dms / "gdm").write_text("")
        alt = sb.root / "sysroot/etc/alternatives"
        alt.mkdir(parents=True)
        (alt / "default-displaymanager").symlink_to(dms / "gdm")
        for args in (("-y",), ("-y", "--with-sddm")):
            rc, err, _ = sb.run(*args, "--compositor", "niri")
            check(rc == 0, f"{args} exit {rc}", err)
            check(re.search(r"Login\s+gdm \(display-manager.service of the distribution", err), f"{args}: managed login manager not reported", err)
            enables = [c for c in sb.calls("sudo") if c[:2] == ["systemctl", "enable"]]
            check(not any("sddm" in c or "gdm" in " ".join(c) for c in enables), f"{args}: enabled a login manager: {enables}")
            check(not any(c[:1] == ["bash"] and c[1].endswith("install-sddm-theme.sh") for c in sb.calls("sudo")), f"{args}: SDDM theme installed")
            check("not enabled" not in err and "Install SDDM" not in err, f"{args}: SDDM offered", err)
        # Without the alternatives link it is reported under the unit's name.
        (alt / "default-displaymanager").unlink()
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0 and re.search(r"Login\s+display-manager \(", err), "unnamed managed login manager not reported", err)
    finally:
        sb.cleanup()


def installed_unit(sb, name):
    """A login manager unit installed in the fake systemd root, not enabled."""
    unit = sb.root / "sysroot/usr/lib/systemd/system" / name
    unit.parent.mkdir(parents=True, exist_ok=True)
    unit.write_text("")


def test_other_login_manager_installed_but_disabled():
    sb = Sandbox("arch")
    try:
        systemd_root(sb)
        installed_unit(sb, "gdm.service")
        # --yes: reported, never enabled; no SDDM next to it; console steps.
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0, f"--yes exit {rc}", err)
        check("gdm is installed but not enabled" in err, "--yes does not report the disabled gdm", err)
        check(re.search(r"Login\s+gdm is installed but not enabled: left as it is", err), "plan lacks the login outcome", err)
        enables = [c for c in sb.calls("sudo") if c[:2] == ["systemctl", "enable"]]
        check(not any("gdm.service" in c or "sddm" in c for c in enables), f"--yes enabled a login manager: {enables}")
        check("sddm" not in " ".join(c for call in pacman_upgrades(sb) for c in call).split(), "--yes installed SDDM next to gdm")
        check("niri-session" in err and "new login screen" not in err, "next steps promise a login screen", err)
        check("sudo systemctl enable gdm.service" in err, "next steps lack how to enable gdm", err)
        # A folded next-steps row keeps its hanging indent.
        check(re.search(r"for a login screen: sudo\s*│\n\s*│ {4}systemctl enable gdm.service", err), "folded row lost its indent", err)

        # Interactive: 1 = enable gdm (Proceed: y, Reboot: n).
        rc, err, shown = sb.run("--compositor", "niri", answers="1\ny\nn\n")
        check(rc == 0, f"enable gdm exit {rc}", err + shown)
        check("Login screen" in err and "Enable gdm" in err, "no login screen menu", err)
        check(["systemctl", "enable", "gdm.service"] in sb.calls("sudo"), "gdm not enabled", sb.log.read_text())
        check(["systemctl", "enable", "--now", "gdm.service"] not in sb.calls("sudo"), "gdm started mid-install")
        check(re.search(r"Login\s+gdm is installed but not enabled: enable it", err), "plan lacks the enable outcome", err)
        check("pick niri on the new login screen" in err, "next steps do not point at gdm", err)

        # Interactive: 2 = SDDM with the theme instead.
        rc, err, shown = sb.run("--compositor", "niri", answers="2\ny\nn\n")
        check(rc == 0, f"sddm instead exit {rc}", err + shown)
        check(["systemctl", "enable", "sddm"] in sb.calls("sudo"), "SDDM not enabled", sb.log.read_text())
        check(not any("gdm.service" in c for c in sb.calls("sudo")), "gdm touched when SDDM was chosen")
        check(any("sddm" in u for u in pacman_upgrades(sb)), "SDDM not installed", sb.log.read_text())

        # Interactive: 3 = leave it.
        rc, err, shown = sb.run("--compositor", "niri", answers="3\ny\nn\n")
        check(rc == 0, f"leave exit {rc}", err + shown)
        check(not any(c[:2] == ["systemctl", "enable"] and ("gdm.service" in c or "sddm" in c) for c in sb.calls("sudo")), "leave enabled something")
        check("niri-session" in err and "Ctrl+Alt+F2" in err, "leave lacks the console steps", err)

        # --no-sddm: SDDM is not offered (1 = enable, 2 = leave).
        rc, err, shown = sb.run("--compositor", "niri", "--no-sddm", answers="2\ny\nn\n")
        check(rc == 0 and "Install SDDM" not in err, "--no-sddm still offers SDDM", err)
        check(not any("gdm.service" in c for c in sb.calls("sudo")), "--no-sddm: 2 should leave gdm")

        # --with-sddm --yes: SDDM takes the place of the disabled gdm.
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--with-sddm")
        check(rc == 0, f"--with-sddm exit {rc}", err)
        check(["systemctl", "enable", "sddm"] in sb.calls("sudo"), "--with-sddm did not enable SDDM", sb.log.read_text())
        check(not any("gdm.service" in c for c in sb.calls("sudo")), "--with-sddm touched gdm")

        # A dry run shows the choice and runs nothing.
        rc, err, shown = sb.run("--compositor", "niri", "--dry-run", answers="1\ny\nn\n")
        check(rc == 0 and "would run: sudo systemctl enable gdm.service" in err, "dry run does not show the enable", err)
        check(["systemctl", "enable", "gdm.service"] not in sb.calls("sudo"), "dry run enabled gdm")
    finally:
        sb.cleanup()


def test_ly_and_no_systemd_login_managers():
    sb = Sandbox("arch")
    try:
        # ly 1.1+ is a ly@ttyN template with no display-manager link.
        systemd_root(sb)
        installed_unit(sb, "ly@.service")
        rc, err, shown = sb.run("--compositor", "niri", answers="1\ny\nn\n")
        check(rc == 0 and ["systemctl", "enable", "ly@tty2.service"] in sb.calls("sudo"), "ly not enabled on tty2", err + sb.log.read_text())
        # Enabled ly: taken as the working login screen, no question.
        wants = sb.root / "sysroot/etc/systemd/system/multi-user.target.wants"
        wants.mkdir(parents=True, exist_ok=True)
        (wants / "ly@tty2.service").symlink_to(sb.root / "sysroot/usr/lib/systemd/system/ly@.service")
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0 and re.search(r"Login\s+ly\s", err), "enabled ly not detected", err)
        check("not enabled" not in err and "Log out (or reboot)" in err, "enabled ly reported as off", err)
        # ly removed, its wants link left behind: nothing is enabled.
        (sb.root / "sysroot/usr/lib/systemd/system/ly@.service").unlink()
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        check(rc == 0 and re.search(r"Login\s+none", err), "dangling ly link counted as enabled", err)
        (wants / "ly@tty2.service").unlink()

        # No systemd: what was found is reported, nothing is guessed.
        sb.extra_env["YOZAKURA_SYSROOT"] = str(sb.root / "nosystemd")
        Sandbox._script(sb.bin / "lightdm", "#!/bin/bash\n")
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 0, f"no-systemd exit {rc}", err)
        check("lightdm found (no systemd" in err, "plan does not say lightdm was found without systemd", err)
        check(not any(c[:2] == ["systemctl", "enable"] for c in sb.calls("sudo")), "services enabled without systemd")
        check("if lightdm shows a login screen" in err and "niri-session" in err, "next steps lack both ways", err)
    finally:
        sb.cleanup()


def test_missing_required_component_exits_2():
    sb = Sandbox("arch")
    try:
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        check(rc == 0 and "blossoms are out" in err and "NEEDS ATTENTION" not in err, f"clean install exit {rc}", err)
        # The closing doctor reports a missing required component (exit 1).
        sb.extra_env["FAKE_DOCTOR_RC"] = "1"
        rc, err, _ = sb.run("-y", "--compositor", "niri", "--no-sddm")
        check(rc == 2, f"missing required component exit {rc}, want 2", err)
        check("is installed, but needs attention" in err and "blossoms are out" not in err, "headline claims success", err)
        check("NEEDS ATTENTION" in err and "required components are missing" in err, "NEEDS ATTENTION lacks the doctor result", err)
        check("doctor: fine" in err, "doctor output not shown", err)
    finally:
        sb.cleanup()


def test_root_and_missing_sudo_give_guidance():
    sb = Sandbox("arch")
    try:
        (sb.bin / "sudo").unlink()
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(rc == 1 and "sudo is not installed" in err, f"missing sudo exit {rc}", err)
        me = subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
        for line in ("pacman -Syu sudo", f"usermod -aG wheel {me}", "/etc/sudoers.d/10-wheel", f"log in again as {me}"):
            check(line in err, f"missing-sudo guidance lacks {line!r}", err)
        check("useradd" not in err, "the user exists: no useradd", err)
        sb.os_release.write_text(OS_RELEASE["debian"])
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check("apt install sudo" in err and f"usermod -aG sudo {me}" in err, "debian guidance wrong", err)
        wheel = "[ -e /etc/sudoers.d/10-wheel ] || echo '%wheel ALL=(ALL:ALL) ALL' | install -m 0440 /dev/stdin /etc/sudoers.d/10-wheel"
        sb.os_release.write_text(OS_RELEASE["arch"])
        rc, err, _ = sb.run("-y", "--compositor", "niri")
        check(wheel in err and "> /etc/sudoers.d" not in err, "sudoers line is not 0440 and non-clobbering", err)
    finally:
        sb.cleanup()


def test_root_guidance_per_distribution():
    """Run as root (an unprivileged user namespace maps us to uid 0): how to
    create a user with sudo rights; on NixOS through the configuration."""
    unshare = shutil.which("unshare")
    if not unshare or subprocess.run([unshare, "-r", "true"], capture_output=True).returncode != 0:
        print("skip  test_root_guidance_per_distribution (no unprivileged user namespaces)")
        return
    sb = Sandbox("arch")
    try:

        def as_root():
            p = subprocess.run([unshare, "-r", "bash", str(INSTALL), "-y"], env=sb.env(), capture_output=True, text=True, timeout=60)
            return p.returncode, p.stderr

        rc, err = as_root()
        check(rc == 1 and "not root" in err and "useradd -m -G wheel yourname" in err, f"arch root guidance (exit {rc})", err)
        sb.os_release.write_text(OS_RELEASE["nixos"])
        rc, err = as_root()
        check(rc == 1 and 'extraGroups = [ "wheel" ]' in err and "nixos-rebuild switch" in err, f"nixos root guidance (exit {rc})", err)
        check("useradd" not in err and "sudoers.d" not in err, "nixos root guidance suggests useradd/sudoers.d", err)
    finally:
        sb.cleanup()


def test_refused_sudo_password_guidance():
    sb = Sandbox("arch")
    try:
        me = subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
        sb.extra_env["STUB_SUDO_DENY"] = "1"
        rc, err, shown = sb.run("--compositor", "niri", "--no-sddm", answers="y\n")
        check(rc == 1 and "sudo authentication failed." in err, f"refused sudo exit {rc}", err + shown)
        check("If the password was right" in err and "install -m 0440" in err, "arch guidance lacks the wheel line", err)
        # Debian, the user already in the sudo group: only the password was wrong.
        sb.os_release.write_text(OS_RELEASE["debian"])
        real_id = shutil.which("id")
        (sb.bin / "id").unlink()
        Sandbox._script(sb.bin / "id", f'#!/bin/bash\n[[ "$1" == -nG ]] && {{ echo "{me} sudo"; exit 0; }}\nexec {real_id} "$@"\n')
        rc, err, shown = sb.run("--compositor", "niri", "--no-sddm", answers="y\n")
        check(rc == 1 and "password was not accepted" in err, f"debian wrong password exit {rc}", err + shown)
        check("usermod" not in err, "a sudo group member is told to join it", err)
    finally:
        sb.cleanup()


def test_dry_run_without_git():
    sb = Sandbox("arch", strict=True)
    try:
        (sb.bin / "git").unlink()
        before = sb.snapshot()
        rc, err, _ = sb.run("--dry-run", "-y", "--compositor", "niri", "--no-sddm")
        check(rc == 0, f"dry run on a system without git exit {rc}", err)
        check_untouched(sb, before, err)
        check(re.search(r"would run: \S+/yozakura install niri$", err, re.M), "dry run stopped before the end", err)
    finally:
        sb.cleanup()


def main():
    for test in (
        test_arch_profiles_and_retry,
        test_fresh_install_sets_up_fish_in_kitty,
        test_fedora_fetches_starship,
        test_sddm_installed_but_disabled_is_set_up,
        test_other_login_manager_installed_but_disabled,
        test_ly_and_no_systemd_login_managers,
        test_dangling_display_manager_link,
        test_suse_display_manager_unit_is_left_alone,
        test_root_and_missing_sudo_give_guidance,
        test_root_guidance_per_distribution,
        test_refused_sudo_password_guidance,
        test_missing_required_component_exits_2,
        test_dry_run_without_git,
        test_debian_without_awk_builds_what_apt_lacks,
        test_arch_force_replaces_conflicts,
        test_arch_package_missing_from_repos,
        test_suse_force_upgrades_and_resolves,
        test_dry_run_walks_everything_headless,
        test_dry_run_interactive_walkthrough,
        test_dry_run_fedora_and_update,
        test_headless_without_yes_upgrades_noconfirm,
        test_exclusive_needs_a_binary_that_knows_it,
        test_fedora_menu_has_no_mango,
        test_voice_and_depth_flags_on_nvidia,
        test_helper_without_sudo_is_a_warning,
        test_dry_run_niri_plan,
        test_fedora_mango_falls_back_and_niri_hint,
        test_yes_install_optional_failure_does_not_abort,
        test_attended_install_menu_and_reboot,
        test_hyprland_polkit_fallback_line,
    ):
        before = len(FAILURES)
        test()
        print(f"{'ok' if len(FAILURES) == before else 'FAIL'}  {test.__name__}")
    if FAILURES:
        sys.exit(1)


if __name__ == "__main__":
    main()
