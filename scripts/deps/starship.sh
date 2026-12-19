#!/usr/bin/env bash
# Installs Starship (the fish prompt engine) where the distribution has no
# package: the upstream static release binary, checked against its published
# sha256. Goes to /usr/local/bin (through sudo). Called by install.sh; safe
# to re-run.
#
#   scripts/deps/starship.sh [--force]
set -euo pipefail

# shellcheck source=scripts/lib/brand.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/brand.sh"

STARSHIP_VERSION="$(brand_env STARSHIP_VERSION 1.28.0)"
DEST="/usr/local/bin/starship"

if [[ "${1:-}" != --force ]] && command -v starship >/dev/null 2>&1; then
  echo "starship is installed"
  exit 0
fi

case "$(uname -m)" in
x86_64) target=x86_64-unknown-linux-musl ;;
aarch64) target=aarch64-unknown-linux-musl ;;
*)
  echo "no starship release binary for $(uname -m)" >&2
  exit 1
  ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
url="https://github.com/starship/starship/releases/download/v$STARSHIP_VERSION/starship-$target.tar.gz"
echo "== downloading $url"
curl -fsSL --retry 3 "$url" -o "$tmp/starship.tar.gz"
sum="$(curl -fsSL --retry 3 "$url.sha256")"
echo "${sum%% *}  $tmp/starship.tar.gz" | sha256sum -c -
tar -xzf "$tmp/starship.tar.gz" -C "$tmp" starship
sudo install -D -m 755 "$tmp/starship" "$DEST"
"$DEST" --version
