"""Install from a local git snapshot, including interactive sudo and the real AUR helper."""

import os
import pty
import secrets
import subprocess
import sys
import tempfile
from pathlib import Path

# Only this temporary repository is mounted. No credentials or host git config.
SETUP = r"""
set -eu
bash /source/scripts/prepare-arch.sh
cp -r /source /tmp/project
chown -R trial:trial /tmp/project
exec runuser -u trial -- bash -ec '
    cd "$HOME"
    export YOZAKURA_RAW_BASE=file:///tmp/project YOZAKURA_REPO_URL=file:///tmp/project
    bash /tmp/project/install.sh --branch main --yes --with-sddm --no-reboot
    yay --version
    "$HOME/.local/bin/yozakura" doctor
    XDG_RUNTIME_DIR=$(mktemp -d) Hyprland --verify-config
    sudo -n pacman -S --needed --noconfirm niri mangowm
    export XDG_DATA_HOME="$HOME/custom data" XDG_CONFIG_HOME="$HOME/test-config"
    "$HOME/.local/bin/yozakura" install niri
    niri validate
    "$HOME/.local/bin/yozakura" install mango
    report=$(mango -p -c "$XDG_CONFIG_HOME/mango/config.conf" 2>&1)
    echo "$report"
    [[ "$report" != *ERROR* ]]
'
"""


def install(source):
    password = secrets.token_hex(18).encode()
    answers = {
        b"administrator access: ": b"trial",
        b"again to continue: ": b"trial",
        b"Proceed with installation? [Y/n]": b"y",
        b"New password:": password,
        b"Retype new password:": password,
        b"password for trial:": password,
    }
    pid, fd = pty.fork()
    if not pid:
        engine = sys.argv[1] if len(sys.argv) > 1 else "docker"
        os.execvp(engine, [
            engine, "run", "--rm", "-it", "-v", f"{source}:/source:ro",
            "docker.io/library/archlinux:base", "bash", "-c", SETUP,
        ])
    pending = b""
    while True:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        sys.stdout.buffer.write(chunk.replace(password, b"***"))
        sys.stdout.flush()
        pending = (pending + chunk)[-512:]
        for prompt in list(answers):
            if prompt in pending:
                os.write(fd, answers.pop(prompt) + b"\n")
                pending = b""
                break
        if b"password for trial:" in pending:
            raise RuntimeError("unexpected second sudo prompt")
    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    if status or b"password for trial:" in answers:
        raise SystemExit(f"Arch install failed or did not test password authentication (exit {status})")


with tempfile.TemporaryDirectory() as tmp:
    repo = Path(tmp) / "snapshot"
    repo.mkdir()
    with tempfile.TemporaryFile() as archive:
        subprocess.run(["git", "archive", "HEAD"], stdout=archive, check=True)
        archive.seek(0)
        subprocess.run(["tar", "-xf", "-"], stdin=archive, cwd=repo, check=True)
    subprocess.run(["git", "init", "-qb", "main"], cwd=repo, check=True)
    subprocess.run(["git", "add", "-f", "."], cwd=repo, check=True)
    subprocess.run(["git", "-c", "user.name=CI", "-c", "user.email=ci@example.invalid",
                    "commit", "-qm", "snapshot"], cwd=repo, check=True)
    install(repo)
