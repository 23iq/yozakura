#!/usr/bin/env bash
# Optional, interactive preparation of a fresh Arch installation.
# Run locally as root, then log in as the selected user for install.sh.
set -euo pipefail
export PATH=/usr/bin:/usr/sbin
fail() { printf '%s\n' "$*" >&2; exit 1; }

(( EUID == 0 )) || fail "Run as root on the installed Arch system."
[[ -f /etc/arch-release && ! -d /run/archiso ]] || fail "Boot the installed Arch system first."
[[ -t 0 && -t 1 ]] || fail "Run this script interactively from a terminal."
read -rp "Local account to grant administrator access: " account
[[ "$account" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || fail "Expected a lowercase local username."
action=create
if id "$account" >/dev/null 2>&1; then
    grep -q "^$account:" /etc/passwd || fail "Only local accounts are supported."
    uid=$(id -u "$account")
    (( uid >= 1000 && uid < 60000 )) || fail "Refusing to change a system account."
    action=use
fi
printf 'Upgrade Arch, install sudo and curl, %s %s and grant that account full password-protected sudo access.\n' "$action" "$account"
read -rp "Type the username again to continue: " confirm
[[ "$confirm" == "$account" ]] || fail "Cancelled."

pacman -Syu --needed sudo curl
if [[ "$action" == create ]]; then
    useradd -m -s /bin/bash "$account"
    passwd "$account"
fi
dest="/etc/sudoers.d/70-local-$account"
rule="$account ALL=(ALL:ALL) ALL"
if [[ -e "$dest" || -L "$dest" ]]; then
    [[ -f "$dest" && ! -L "$dest" && "$(cat "$dest")" == "$rule" ]] || fail "Review the existing $dest manually."
else
    tmp=$(mktemp /etc/sudoers.d/.local.XXXXXXXX)
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$rule" >"$tmp"
    chmod 0440 "$tmp"
    visudo -cf "$tmp"
    ln -T -- "$tmp" "$dest"
    if ! visudo -cq || ! sudo -l -U "$account" /usr/bin/pacman >/dev/null; then
        rm -f -- "$dest"
        fail "Check the includedir in /etc/sudoers."
    fi
fi
printf 'Log in as %s, check sudo -v, then run the installer as this user.\n' "$account"
