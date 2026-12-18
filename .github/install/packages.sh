#!/usr/bin/env bash
# Run only in the workflow's disposable container.
set -euo pipefail
# shellcheck disable=SC1090
source <(sed '$d' install.sh)
export DEPS_TSV WITH_SDDM
DEPS_TSV=$(cat backend/pkg/deps/packages.tsv)
detect_system
case "$DISTRO" in
fedora)
  dnf install -y -q glibc-langpack-ru
  dnf copr enable -y "$FEDORA_COPR"
  export LC_ALL=ru_RU.UTF-8
  ;;
debian) apt-get update -qq ;;
*) exit 1 ;;
esac
WITH_SDDM=1
for COMPOSITOR in hyprland niri; do
  make_plan
  echo "$COMPOSITOR on $DISTRO_NAME, ${#PKGS[@]} new packages"
  [[ " ${PKGS[*]} " == *" git "* && " ${PKGS[*]} " == *" sddm "* ]]
  if [[ "$DISTRO" == fedora ]]; then
    preflight_versions
  elif (preflight_versions) > /tmp/check 2>&1; then
    echo "Repository now has a compatible compositor, check the supported versions."
  else
    grep -E "^ *x $COMPOSITOR .* (too old|unavailable)" /tmp/check
  fi
done
