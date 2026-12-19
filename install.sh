#!/usr/bin/env bash
# Yozakura installer and updater.
#
#   curl -fsSL https://raw.githubusercontent.com/23iq/yozakura/main/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- --compositor niri --yes
#
# It installs the core (the shell, one compositor, a login screen) and shows
# the full plan first; apps, voice and the rest come from the setup wizard
# on the first login. --dry-run walks the same flow and only shows what each
# step would run. Re-running it updates an
# existing install; `yozakura update` runs the checkout's copy with --update.
# The package list is backend/pkg/deps/packages.tsv (shared with
# `yozakura doctor`). Run with --help for every option.
#
# Everything lives in functions and runs from the last line, so a truncated
# download never runs half a script, and `git pull` rewriting this file while
# it runs (--update) does not affect the copy bash already parsed.

set -euo pipefail

# === Identity and defaults (overridable through the environment) ===
APP_ID="yozakura"
DISPLAY_NAME="Yozakura"
LEGACY_ID="ambxst"
DAEMON_ID="yozd"
# The binary's verb that starts the external polkit agent only while the
# shell's own agent is off or unavailable (polkit_autostart).
POLKIT_FALLBACK="polkit-fallback"
REPO_URL="${YOZAKURA_REPO_URL:-https://github.com/23iq/yozakura.git}"
BRANCH="${YOZAKURA_BRANCH:-}"
RAW_BASE="${YOZAKURA_RAW_BASE:-https://raw.githubusercontent.com/23iq/yozakura/${BRANCH:-main}}"
FLAKE_URI="${YOZAKURA_FLAKE:-github:23iq/yozakura}"
SRC_DIR="${YOZAKURA_SRC:-$HOME/.local/src/$APP_ID}"
BIN_DIR="${YOZAKURA_BIN_DIR:-$HOME/.local/bin}"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/$APP_ID"
LOG_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/$APP_ID"
LOG_FILE="$LOG_DIR/install.log"
DEPS_PATH="backend/pkg/deps/packages.tsv"
FEDORA_COPR="lionheartp/Hyprland"
MINIMAL=0 WITH_TOOLS=0 WITH_FISH=1
SYS_BIN="${YOZAKURA_SYS_BIN:-/usr/local/bin}"
# Root-owned copy of the binary that pkexec runs for the setup wizard's app
# installs: user-level code cannot replace it (unlike ~/.local/bin).
SYS_HELPER="/usr/local/lib/$APP_ID/$APP_ID-sys"
OS_RELEASE="${YOZAKURA_OS_RELEASE:-/etc/os-release}"
# Where the systemd state is looked up (/run/systemd/system, the
# display-manager link); the tests point it at a fake tree.
SYSROOT="${YOZAKURA_SYSROOT:-}"
COMPOSITORS=(hyprland niri mango)

WITH_VOICE="" WITH_DEPTH="" WITH_SDDM="" REBOOT="" # "" = default, 1 = yes, 0 = no
INSTALL_DEPS=1 UPDATE_ONLY=0 ASSUME_YES=0 COMP_CONFIG=1 DRY_RUN=0 VERBOSE=0 USE_AUR=1 EXCLUSIVE=0 FORCE=0
COMPOSITOR="" FRESH_TERMINAL=0 PREV_INSTALL=0 LEGACY_PENDING=0 FAILED=()
# Update channel (stable, beta, git; see sync_repo), the release tag to check
# out (--ref, from `yozakura update`), whether --channel was given, the tag
# the checkout ended up on (download_release) and --allow-downgrade.
CHANNEL="" REF="" CHANNEL_SET=0 RELEASE_TAG="" ALLOW_DOWNGRADE=0
# The options `<app> update` may pass (it reads this line from the checkout's
# install.sh; keep it a single quoted literal).
# shellcheck disable=SC2034 # read by the Go side only
INSTALLER_FEATURES="channels allow-downgrade"
# DOCTOR_FAILED: the closing doctor reported a missing required component.
DOCTOR_FAILED=0
# DM: the login manager found; DM_STATE: enabled, disabled, managed or unknown;
# DM_ENABLE: its unit when this run enables it (choose_login).
TTY="" DISTRO="" DISTRO_NAME="" GPU="" DM="" DM_STATE="" DM_ENABLE="" DM_STALE_LINK=0 SUDO_OK=0 SUDO_FAILED=0 KEEPALIVE_PID=""
DEPS_TSV=""
PKGS=() TOOL_PKGS=() SERVICES=() LINK_BINS=0 ADD_INPUT_GROUP=0 AUR_HELPER="" REPO_ACTION=""
# UNAVAILABLE: planned packages this distribution release does not carry;
# SRC_BUILDS: scripts/deps/<name>.sh to run; REPLACES: installed packages
# --force swaps out ("old>new").
UNAVAILABLE=() SRC_BUILDS=() REPLACES=() FLATPAKS=()

# === Output ===
# Everything is written to stderr, so stderr decides: colour depth (truecolor,
# 256, 16 or none), UTF-8 glyphs or ASCII, and the width. NO_COLOR and
# TERM=dumb turn colour off; a non-UTF-8 locale gets ASCII art.
UI_COLOR=0 UI_UTF8=0 UI_COLS=80 UI_W=80 UI_OUT="" UI_R=0 UI_G=0 UI_B=0

detect_output() {
  local n loc probe='█'
  if [[ -t 2 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
    case "${COLORTERM:-}" in
    truecolor | 24bit) UI_COLOR=24 ;;
    *)
      n="$(tput colors 2>/dev/null || true)"
      if [[ "$n" =~ ^[0-9]+$ ]] && ((n >= 256)); then UI_COLOR=256; else UI_COLOR=16; fi
      ;;
    esac
  fi
  # Both the locale and bash itself must agree on UTF-8: when the locale is
  # not installed, bash counts bytes and the art would be cut mid-character.
  loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  [[ "${loc,,}" =~ utf-?8 && ${#probe} -eq 1 ]] && UI_UTF8=1
  n="${COLUMNS:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n="$( (stty size </dev/tty) 2>/dev/null || true)" n="${n#* }"
  [[ "$n" =~ ^[0-9]+$ ]] || n="$(tput cols 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ && "$n" -ge 20 ]] && UI_COLS="$n"
  UI_W=$((UI_COLS < 92 ? UI_COLS - 2 : 90))
}

# ui_c6 V: REPLY = the 6x6x6 cube level of a channel (xterm: 0,95,135,..).
ui_c6() { if (($1 < 48)); then REPLY=0; elif (($1 < 115)); then REPLY=1; else REPLY=$((($1 - 35) / 40)); fi; }

# ui_rgb R G B [16-colour SGR]: UI_OUT = the foreground escape at this depth.
ui_rgb() {
  case "$UI_COLOR" in
  24) printf -v UI_OUT '\033[38;2;%d;%d;%dm' "$1" "$2" "$3" ;;
  256)
    local c=16
    ui_c6 "$1" && c=$((c + 36 * REPLY))
    ui_c6 "$2" && c=$((c + 6 * REPLY))
    ui_c6 "$3" && c=$((c + REPLY))
    printf -v UI_OUT '\033[38;5;%dm' "$c"
    ;;
  16) printf -v UI_OUT '\033[%sm' "${4:-35}" ;;
  *) UI_OUT="" ;;
  esac
}

# Brand colours: the petal gradient of the logo (#f4a7c0 -> #d4709a), led in
# by a paler blossom tone so the art reads as lit from the top left.
GRADIENT=(255 220 232 244 167 192 200 92 142)

# ui_grad T: UI_R/G/B = the gradient at T (0..1000).
ui_grad() {
  local t="$1" a=0
  ((t < 0)) && t=0
  ((t > 1000)) && t=1000
  if ((t > 500)); then a=3 t=$((t - 500)); fi
  t=$((t * 2))
  UI_R=$((GRADIENT[a] + (GRADIENT[a + 3] - GRADIENT[a]) * t / 1000))
  UI_G=$((GRADIENT[a + 1] + (GRADIENT[a + 4] - GRADIENT[a + 1]) * t / 1000))
  UI_B=$((GRADIENT[a + 2] + (GRADIENT[a + 5] - GRADIENT[a + 2]) * t / 1000))
}

# The same gradient as a 256-colour ladder: the cube cannot interpolate
# pinks smoothly, so a few hand-picked steps read better than rounding.
GRADIENT_256=(224 218 211 175 168)

# ui_paint TEXT X Y W H: UI_OUT = TEXT coloured cell by cell along the
# diagonal gradient of a W x H canvas whose column X, row Y TEXT starts at.
ui_paint() {
  local text="$1" x="$2" y="$3" w="$4" h="$5" i t ch last="" out=""
  if [[ "$UI_COLOR" == 0 ]]; then
    UI_OUT="$text"
    return
  fi
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    if [[ "$ch" != " " ]]; then
      t=$((((x + i) * 2000 / w + y * 1000 / h) / 3))
      case "$UI_COLOR" in
      24) ui_grad "$t" && ui_rgb "$UI_R" "$UI_G" "$UI_B" ;;
      256) printf -v UI_OUT '\033[38;5;%dm' "${GRADIENT_256[t * 5 / 1001]}" ;;
      *) ((t < 500)) && UI_OUT=$'\033[95m' || UI_OUT=$'\033[35m' ;;
      esac
      [[ "$UI_OUT" != "$last" ]] && out+="$UI_OUT" last="$UI_OUT"
    fi
    out+="$ch"
  done
  UI_OUT="$out$C_OFF"
}

# ui_strip TEXT: UI_OUT = TEXT without colour escapes (for measuring).
ui_strip() {
  local re=$'\033\\[[0-9;]*m'
  UI_OUT="$1"
  while [[ "$UI_OUT" =~ $re ]]; do UI_OUT="${UI_OUT//"${BASH_REMATCH[0]}"/}"; done
}

ui_init() {
  detect_output
  C_OFF="" C_BOLD="" C_DIM="" C_LINE="" C_PINK="" C_ROSE="" C_GREEN="" C_YELLOW="" C_RED=""
  if [[ "$UI_COLOR" != 0 ]]; then
    C_OFF=$'\033[0m' C_BOLD=$'\033[1m' C_DIM=$'\033[2m' C_LINE=$'\033[2m'
    # Rules and frames: a muted plum where there are enough colours.
    [[ "$UI_COLOR" != 16 ]] && ui_rgb 112 76 98 && C_LINE="$UI_OUT"
    ui_rgb 244 167 192 95 && C_PINK="$UI_OUT"
    ui_rgb 212 112 154 35 && C_ROSE="$UI_OUT"
    ui_rgb 134 214 166 32 && C_GREEN="$UI_OUT"
    ui_rgb 236 196 112 33 && C_YELLOW="$UI_OUT"
    ui_rgb 240 108 124 31 && C_RED="$UI_OUT"
  fi
  if [[ "$UI_UTF8" == 1 ]]; then
    G_OK="✓" G_FAIL="✗" G_WARN="!" G_INFO="·" G_ASK="?" G_SEP="·" G_STEP="✿" G_ON="■" G_OFF="□" G_LEAD="·"
    G_SPIN='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' G_PIPE="│"
    B_H="─" B_V="│" B_TL="╭" B_TR="╮" B_BL="╰" B_BR="╯"
  else
    G_OK="+" G_FAIL="x" G_WARN="!" G_INFO="-" G_ASK="?" G_SEP="-" G_STEP="*" G_ON="[x]" G_OFF="[ ]" G_LEAD="."
    G_SPIN='|/-\|/-\|/' G_PIPE="|"
    B_H="-" B_V="|" B_TL="+" B_TR="+" B_BL="+" B_BR="+"
  fi
  # A spinner needs a terminal on stderr (it redraws its line).
  if [[ -t 2 ]]; then SPINNER=1; else SPINNER=0; fi
}
ui_init

# ui_rep N CHAR: UI_OUT = CHAR repeated N times.
ui_rep() {
  local i out=""
  for ((i = 0; i < $1; i++)); do out+="$2"; done
  UI_OUT="$out"
}

info() { printf '  %s%s%s %s\n' "$C_DIM" "$G_INFO" "$C_OFF" "$*" >&2; }
ok() { printf '  %s%s%s %s\n' "$C_GREEN" "$G_OK" "$C_OFF" "$*" >&2; }
warn() { printf '  %s%s%s %s\n' "$C_YELLOW" "$G_WARN" "$C_OFF" "$*" >&2; }
die() {
  printf '\n  %s%s %s%s\n' "$C_RED$C_BOLD" "$G_FAIL" "$1" "$C_OFF" >&2
  [[ $# -gt 1 ]] && printf '    %s\n' "${@:2}" >&2
  exit 1
}

# step TITLE: a section heading with a hairline to the right edge.
step() {
  local rule=$((UI_W - ${#1} - 6))
  ((rule < 3)) && rule=3
  ui_rep "$rule" "$B_H"
  printf '\n  %s%s%s %s%s%s %s%s%s\n' "$C_PINK" "$G_STEP" "$C_OFF" "$C_BOLD" "$1" "$C_OFF" "$C_LINE" "$UI_OUT" "$C_OFF" >&2
}

# done_line LABEL TIME: "✓ label ········ 12s".
done_line() {
  local label="$1" t="$2" dots mark="$C_GREEN$G_OK"
  # A dry run did nothing: no check mark.
  [[ "$DRY_RUN" == 1 ]] && mark="$C_DIM$G_INFO"
  dots=$((UI_W - ${#label} - ${#t} - 8))
  if ((dots < 2)); then
    printf '  %s%s %s %s%s%s\n' "$mark" "$C_OFF" "$label" "$C_DIM" "$t" "$C_OFF" >&2
    return
  fi
  ui_rep "$dots" "$G_LEAD"
  printf '  %s%s %s %s%s %s%s\n' "$mark" "$C_OFF" "$label" "$C_DIM" "$UI_OUT" "$t" "$C_OFF" >&2
}

# --- Boxes: the plan and the final screen ---
# ui_box_top TITLE / ui_box_row TEXT / ui_box_kv KEY VALUE / ui_box_head NAME /
# ui_box_bottom. Rows are padded by their visible width; a row too long for
# the box is folded as plain text.
ui_box_width() { UI_OUT=$((UI_W - 2 < 44 ? 44 : UI_W - 2)); }

ui_box_top() {
  local w
  ui_box_width && w="$UI_OUT"
  ui_rep $((w - ${#1} - 5)) "$B_H"
  printf '  %s%s%s %s%s%s%s %s%s%s\n' "$C_LINE" "$B_TL$B_H" "$C_OFF" "$C_PINK$C_BOLD" "$1" "$C_OFF" "$C_LINE" "$UI_OUT" "$B_TR" "$C_OFF" >&2
}

ui_box_bottom() {
  ui_box_width
  ui_rep $((UI_OUT - 2)) "$B_H"
  printf '  %s%s%s%s%s\n' "$C_LINE" "$B_BL" "$UI_OUT" "$B_BR" "$C_OFF" >&2
}

# ui_box_row TEXT [HANG]: a folded row's next lines are indented by HANG.
ui_box_row() {
  local text="$1" hang="${2:-0}" w vis pad="" first=1
  ui_box_width && w=$((UI_OUT - 4))
  ui_strip "$text" && vis="$UI_OUT"
  if ((${#vis} > w)); then
    ((hang > 0)) && printf -v pad '%*s' "$hang" ""
    while IFS= read -r text; do
      if [[ "$first" == 1 ]]; then ui_box_row "$text"; else ui_box_row "$pad$text"; fi
      first=0
    done < <(fold -s -w $((w - hang)) <<<"$vis")
    return
  fi
  printf '  %s%s%s %s%*s %s%s%s\n' "$C_LINE" "$B_V" "$C_OFF" "$1" $((w - ${#vis})) "" "$C_LINE" "$B_V" "$C_OFF" >&2
}

# ui_box_kv KEY VALUE [COLOUR]: a key column and a value folded under itself.
ui_box_kv() {
  local key="$1" value="$2" color="${3:-}" w vis first=1 line
  ui_box_width && w=$((UI_OUT - 4 - 13))
  ui_strip "$value" && vis="$UI_OUT"
  if ((${#vis} <= w)); then
    ui_box_row "$(printf '%s%-12s%s %s%s%s' "$C_ROSE" "$key" "$C_OFF" "$color" "$value" "${color:+$C_OFF}")"
    return
  fi
  while IFS= read -r line; do
    if [[ "$first" == 1 ]]; then
      ui_box_row "$(printf '%s%-12s%s %s%s%s' "$C_ROSE" "$key" "$C_OFF" "$color" "$line" "${color:+$C_OFF}")"
      first=0
    else
      ui_box_row "$(printf '%-12s %s%s%s' "" "$color" "$line" "${color:+$C_OFF}")"
    fi
  done < <(fold -s -w "$w" <<<"$vis")
}

ui_box_head() {
  ui_box_row ""
  ui_box_row "$C_PINK$C_BOLD$1$C_OFF"
}

# === Art ===
# The Yozakura mark: the five-petal blossom of assets/yozakura (rasterised
# into quadrant blocks, 2x2 pixels a cell) and a thin, rounded wordmark drawn
# with box-drawing lines. Only data and drawing live here.
ART_FLOWER=(
  "       ▄▄▖▗▄▄       "
  "      ▐██████▌      "
  " ▗▄▄▄▄ ▜████▛ ▄▄▄▄▖ "
  " ▝█████ ▝▀▀▘ █████▘ "
  "▐██████▌    ▐██████▌"
  " ▝▀▀▀▀        ▀▀▀▀▘ "
  "   ▗▟███▙  ▟███▙▖   "
  "  ▗██████▌▐██████▖  "
  "   ▀▀▜███▘▝███▛▀▀   "
  "      ▀▘    ▝▀      "
)
ART_FLOWER_SMALL=(
  "     ▄▄▄▄     "
  " ▗▄▖▝████▘▗▄▖ "
  " ▟██▙ ▀▀ ▟██▙ "
  "▝███▀    ▀███▘"
  "  ▗▟██▖▗██▙▖  "
  "  ▜███▌▐███▛  "
  "    ▀▀  ▀▀    "
)
ART_FLOWER_ASCII=(
  "    _  _    "
  "  _( \\/ )_  "
  " (_  ()  _) "
  "   (_/\\_)   "
)
# Pixel capitals in half blocks, like the blossom: a 10-pixel grid of
# square pixels (a cell is 1 x 2) with 1-pixel strokes. Y is 7 wide and
# the rest 6, 2 apart; below 90 columns every letter is 5 wide.
ART_WORD=(
  "▀▄   ▄▀  ▄▀▀▀▀▄  ▀▀▀▀▀█  ▄▀▀▀▀▄  █   ▄▀  █    █  █▀▀▀▀▄  ▄▀▀▀▀▄"
  "  ▀▄▀    █    █      █   █    █  █ ▄▀    █    █  █    █  █    █"
  "   █     █    █    ▄▀    █▄▄▄▄█  ██      █    █  █▄▄▄▄▀  █▄▄▄▄█"
  "   █     █    █   █      █    █  █ ▀▄    █    █  █ ▀▄    █    █"
  "   █     ▀▄▄▄▄▀  █▄▄▄▄▄  █    █  █   ▀▄  ▀▄▄▄▄▀  █   ▀▄  █    █"
)
ART_WORD_NARROW=(
  "▀▄ ▄▀  ▄▀▀▀▄  ▀▀▀▀█  ▄▀▀▀▄  █  ▄▀  █   █  █▀▀▀▄  ▄▀▀▀▄"
  "  █    █   █     █   █   █  █ █    █   █  █   █  █   █"
  "  █    █   █    █    █▄▄▄█  ██     █   █  █▄▄▄▀  █▄▄▄█"
  "  █    █   █   █     █   █  █ █    █   █  █ ▀▄   █   █"
  "  █    ▀▄▄▄▀  █▄▄▄▄  █   █  █  ▀▄  ▀▄▄▄▀  █  ▀▄  █   █"
)
ART_KANJI="夜桜"
ART_TAGLINE="desktop shell for Hyprland, niri and Mango"

# art_version: the version of an existing checkout, if there is one.
art_version() {
  local v=""
  [[ -r "$SRC_DIR/version" ]] && v="$(head -n1 "$SRC_DIR/version" 2>/dev/null)"
  UI_OUT="${v:+v$v}"
}

# art_emit LINE: one line of art, with a short pause while animating.
art_emit() {
  printf '%s\n' "$1" >&2
  [[ "$UI_ANIM" == 1 ]] && sleep 0.035
  return 0
}

# art_brush WIDTH [ROOM]: UI_OUT = the brush stroke under the wordmark: a stroke
# a little heavier than the letters that thins out and fades past its end,
# like the logo's underline.
art_brush() {
  local tail=$(($1 / 5)) stroke
  [[ -n "${2:-}" ]] && ((tail > $2)) && tail=$2
  ((tail < 0)) && tail=0
  ui_rep $(($1 - 1)) "▂" && stroke="▁$UI_OUT"
  ui_paint "$stroke" 0 1 "$1" 2 && stroke="$UI_OUT"
  ui_rep "$tail" "▁"
  UI_OUT="$stroke$C_LINE$UI_OUT$C_OFF"
}

banner() {
  local ver
  art_version && ver="$UI_OUT"
  # A ≤0.4 s line-by-line reveal, only for a person at a colour terminal.
  UI_ANIM=0
  [[ "$UI_COLOR" != 0 && -n "$TTY" && "$ASSUME_YES" == 0 && -z "${CI:-}" ]] && UI_ANIM=1
  echo >&2
  if [[ "$UI_UTF8" == 0 ]]; then
    banner_ascii "$ver"
  elif ((UI_COLS < 80)); then
    banner_compact "$ver"
  else
    banner_full "$ver"
  fi
  echo >&2
}

# The blossom (10 rows) beside the wordmark, its underline and the tagline.
banner_full() {
  local i rows=${#ART_FLOWER[@]} words=("${ART_WORD[@]}") flower right=() w
  ((UI_COLS < 90)) && words=("${ART_WORD_NARROW[@]}")
  w=${#words[0]}
  for ((i = 0; i < ${#words[@]}; i++)); do
    ui_paint "${words[i]}" 0 "$i" "$w" "${#words[@]}" && right[i + 1]="$UI_OUT"
  done
  art_brush "$w" $((UI_COLS - w - 26)) && right[6]="$UI_OUT"
  # The version goes where it fits beside the tagline.
  local ver="$1"
  ((UI_COLS < 2 + 20 + 3 + 6 + ${#ART_TAGLINE} + 5 + ${#ver})) && ver=""
  ui_paint "$ART_KANJI" 0 0 4 1 && right[8]="$C_BOLD$UI_OUT  $C_DIM$ART_TAGLINE${ver:+  $G_SEP  $ver}$C_OFF"
  for ((i = 0; i < rows; i++)); do
    ui_paint "${ART_FLOWER[i]}" 0 "$i" "${#ART_FLOWER[0]}" "$rows" && flower="$UI_OUT"
    art_emit "  $flower   ${right[i]:-}"
  done
}

# Under 80 columns: the small blossom, a letter-spaced name and the tagline.
banner_compact() {
  local i rows=${#ART_FLOWER_SMALL[@]} flower right=() word="Y O Z A K U R A"
  ui_paint "$word" 0 0 "${#word}" 1 && right[2]="$C_BOLD$UI_OUT"
  art_brush "${#word}" && right[3]="$UI_OUT"
  ui_paint "$ART_KANJI" 0 0 4 1 && right[4]="$C_BOLD$UI_OUT  ${C_DIM}${ART_TAGLINE#desktop }$C_OFF"
  for ((i = 0; i < rows; i++)); do
    ui_paint "${ART_FLOWER_SMALL[i]}" 0 "$i" "${#ART_FLOWER_SMALL[0]}" "$rows" && flower="$UI_OUT"
    art_emit "  $flower   ${right[i]:-}"
  done
}

banner_ascii() {
  local i right=("" "${C_PINK}${C_BOLD}Y O Z A K U R A$C_OFF" "${C_DIM}night-sakura $ART_TAGLINE$C_OFF" "${1:+$C_DIM$1$C_OFF}")
  for ((i = 0; i < ${#ART_FLOWER_ASCII[@]}; i++)); do
    art_emit "  $C_PINK${ART_FLOWER_ASCII[i]}$C_OFF  ${right[i]}"
  done
}

has_cmd() { command -v "$1" >/dev/null 2>&1; }
log() { [[ "$DRY_RUN" == 1 ]] || printf '%s\n' "$*" >>"$LOG_FILE" 2>/dev/null || true; }

# === Dry run ===
# --dry-run walks the whole flow: questions, plan and every step, but each
# command that would change something is only shown ("would run: ..."). The
# helpers below and run/run_attended/try_sudo are the only places that
# decide; reads (detection, the plan) stay real.

# dry_banner TEXT: the "DRY RUN" line at the top and the bottom.
dry_banner() {
  printf '\n  %s%s DRY RUN %s%s %s%s\n' "$C_YELLOW$C_BOLD" "$B_H$B_H" "$B_H$B_H" "$C_OFF" "$C_YELLOW" "$1$C_OFF" >&2
}

# dry_note VERB TEXT: "would VERB: TEXT", dim, under the step it belongs to;
# a long TEXT wraps between words, indented under its start.
dry_note() {
  local head="would $1: " words=() word line="" w pad
  w=$((UI_W - 8 - ${#head}))
  ((w < 24)) && w=24
  printf -v pad '%*s' "${#head}" ""
  read -ra words <<<"$2"
  for word in "${words[@]}"; do
    if [[ -n "$line" ]] && ((${#line} + 1 + ${#word} > w)); then
      printf '    %s%s %s%s%s\n' "$C_DIM" "$G_PIPE" "$head" "$line" "$C_OFF" >&2
      head="$pad" line=""
    fi
    line+="${line:+ }$word"
  done
  printf '    %s%s %s%s%s\n' "$C_DIM" "$G_PIPE" "$head" "$line" "$C_OFF" >&2
}

# done_or_would DONE WOULD: "✓ DONE", or in a dry run a dim "· would WOULD".
done_or_would() {
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '  %s%s would %s%s\n' "$C_DIM" "$G_INFO" "$2" "$C_OFF" >&2
  else
    ok "$1"
  fi
}

# dry_line CMD...: shows CMD as it would run; the installer's own helper
# functions are spelled out as what they do.
dry_line() {
  local what
  [[ "$1" == retry ]] && shift
  case "$1" in
  clone_repo) printf -v what 'git clone %s%q %q' "${BRANCH:+--branch $BRANCH }" "$REPO_URL" "$SRC_DIR" ;;
  bootstrap_yay) what="git clone https://aur.archlinux.org/yay-bin.git, makepkg as your user, sudo pacman -U, verify yay --version" ;;
  add_input_group) what="sudo usermod -aG input $(id -un) (after sudo groupadd --system input, if it is missing)" ;;
  download_release) what="curl matching release binaries (exact tag only) and SHA256SUMS into $(tilde "$SRC_DIR"), verify them, chmod 755" ;;
  polkit_autostart) what="append '$(tilde "$BIN_DIR/$APP_ID") $POLKIT_FALLBACK' to $(tilde "${XDG_CONFIG_HOME:-$HOME/.config}/hypr/$(hypr_entry)") (if no polkit agent is configured there): it starts hyprpolkitagent only when $DISPLAY_NAME's own polkit agent is off or unavailable" ;;
  *)
    local a q="'" plain='^[][A-Za-z0-9_./=:,@%+~{}-]+$'
    what=""
    for a in "$@"; do
      # Plain words as they are, anything else single-quoted.
      [[ "$a" =~ $plain ]] || a="$q${a//$q/$q\\$q$q}$q"
      what+="${what:+ }$a"
    done
    ;;
  esac
  dry_note run "$what"
}

# would CMD...: runs CMD, or in a dry run shows it (status 0).
would() {
  if [[ "$DRY_RUN" == 1 ]]; then
    dry_line "$@"
    return 0
  fi
  "$@"
}

# logged CMD...: would, with CMD's output in the log.
logged() {
  if [[ "$DRY_RUN" == 1 ]]; then
    dry_line "$@"
    return 0
  fi
  "$@" >>"$LOG_FILE" 2>&1
}

# write_file PATH TEXT: PATH (and its directory) with TEXT, or in a dry run
# only named.
write_file() {
  if [[ "$DRY_RUN" == 1 ]]; then
    dry_note write "$(tilde "$1")"
    return 0
  fi
  mkdir -p "$(dirname "$1")" && printf '%s' "$2" >"$1"
}

# dry_end: the closing line and what to try next, the setup wizard's own
# dry run (the real one opens by itself on the first login after a reboot).
dry_end() {
  [[ "$DRY_RUN" == 1 ]] || return 0
  local cmd="" b
  if has_cmd "$APP_ID"; then
    cmd="$APP_ID"
  else
    for b in "$BIN_DIR/$APP_ID" "$SRC_DIR/$APP_ID"; do
      [[ -x "$b" ]] && cmd="$(tilde "$b")" && break
    done
  fi
  echo >&2
  ui_box_top "Next: the setup wizard"
  ui_box_row ""
  if [[ -n "$cmd" ]]; then
    ui_box_row "${C_DIM}Walk the first-login wizard the same way, changing nothing:$C_OFF"
  else
    ui_box_row "${C_DIM}$APP_ID is not installed here yet; once it is, walk the wizard the same way:$C_OFF"
  fi
  ui_box_row "  $C_PINK${cmd:-$APP_ID} onboarding --dry-run$C_OFF"
  ui_box_row ""
  ui_box_row "${C_DIM}After a real install and a reboot, the wizard opens by itself on the first login.$C_OFF"
  ui_box_row ""
  ui_box_bottom
  dry_banner "nothing was installed, written or changed"
  echo >&2
}

# run LABEL HINT CMD...: runs CMD with its output in the log, a spinner on a
# terminal, and on failure the log tail plus HINT. RUN_SOFT=1 turns the
# failure into a warning and a non-zero status instead of the end.
run() {
  local label="$1" hint="$2" rc=0 start
  shift 2
  start=$SECONDS
  if [[ "$DRY_RUN" == 1 ]]; then
    done_line "$label" "would run"
    dry_line "$@"
    return 0
  fi
  log "" "### $label: $*"
  # Where this step's output starts: a failure shows its own lines, not an
  # earlier step's error.
  local from
  from=$(($(wc -l <"$LOG_FILE" 2>/dev/null || echo 0) + 1))
  if [[ "$VERBOSE" == 1 ]]; then
    printf '  %s%s%s %s\n' "$C_ROSE" "$G_STEP" "$C_OFF" "$label" >&2
    "$@" 2>&1 | tee -a "$LOG_FILE" || rc=$?
  elif [[ "$SPINNER" == 1 ]]; then
    "$@" >>"$LOG_FILE" 2>&1 </dev/null &
    local pid=$! i=0
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s  %s%ss%s\033[K' "$C_PINK" "${G_SPIN:i++%10:1}" "$C_OFF" "$label" "$C_DIM" "$((SECONDS - start))" "$C_OFF" >&2
      sleep 0.1
    done
    wait "$pid" || rc=$?
    printf '\r\033[K' >&2
  else
    printf '  %s %s\n' "$G_LEAD" "$label" >&2
    "$@" >>"$LOG_FILE" 2>&1 </dev/null || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    printf '  %s%s%s %s\n' "$C_RED" "$G_FAIL" "$C_OFF" "$label" >&2
    printf '%s' "$C_DIM" >&2
    # The error lines when there are any (download progress is noise).
    { tail -n "+$from" "$LOG_FILE" | grep -iE 'error|fail|conflict|not found|denied|cannot|unable' | tail -n 12 ||
      tail -n "+$from" "$LOG_FILE" | tail -n 15; } | sed "s/^/    $G_PIPE /" >&2
    printf '%s' "$C_OFF" >&2
    if [[ "${RUN_SOFT:-0}" == 1 ]]; then
      warn "$label failed (exit $rc); continuing.${hint:+ $hint}"
      return "$rc"
    fi
    die "$label failed (exit $rc)." "Full log: $LOG_FILE" ${hint:+"$hint"}
  fi
  done_line "$label" "$((SECONDS - start))s"
}

# run_optional NAME LABEL HINT CMD...: run, but a failure is only noted for
# the summary at the end (NAME: failed) and the install goes on.
run_optional() {
  local name="$1"
  shift
  RUN_SOFT=1 run "$@" || FAILED+=("$name")
  return 0
}

# run_attended LABEL HINT CMD...: CMD in the foreground on the terminal, for
# a command that asks its own questions (pacman without --noconfirm).
run_attended() {
  local label="$1" hint="$2" rc=0 start=$SECONDS
  shift 2
  [[ "$DRY_RUN" == 1 ]] && {
    run "$label" "$hint" "$@"
    return
  }
  log "" "### $label: $*"
  printf '  %s%s%s %s\n' "$C_ROSE" "$G_STEP" "$C_OFF" "$label" >&2
  "$@" <"$TTY" >&2 || rc=$?
  log "(attended, exit $rc)"
  [[ "$rc" -eq 0 ]] || die "$label failed (exit $rc)." "Full log: $LOG_FILE" ${hint:+"$hint"}
  done_line "$label" "$((SECONDS - start))s"
}

# retry CMD...: one more try after a pause (mirrors and COPR time out).
retry() {
  "$@" && return 0
  echo "--- failed, retrying in 10s ---"
  sleep 10
  "$@"
}

usage() {
  cat <<EOF
$DISPLAY_NAME installer

Usage: install.sh [options]
       curl -fsSL https://raw.githubusercontent.com/23iq/$APP_ID/main/install.sh | bash -s -- [options]

Installs the core: the shell, your compositor and a login screen on Arch
(and derivatives), Fedora, openSUSE and Debian/Ubuntu; what a distribution
does not package (Quickshell, matugen) is built from source. Asks which
compositor (Hyprland, niri or Mango), shows the plan (packages, services,
files) and asks once; at the end it offers a reboot into the setup wizard.
Without a terminal it proceeds with the defaults (Hyprland, no reboot).

Compositor:
  --compositor NAME hyprland (default), niri or mango (Mango: Arch only)
  --exclusive       Hyprland: let $DISPLAY_NAME manage the whole Hyprland config
  --no-compositor-config
                    leave the compositor's config files alone

Optional features (or later, from the setup wizard):
  --with-voice      local speech-to-text (builds whisper.cpp, ~1 GB)
  --with-depth      depth clock behind the wallpaper subject (uv venv, ~0.7 GB)
  --with-sddm       SDDM login screen + the $DISPLAY_NAME theme. Default when
                    there is no login manager, or SDDM is installed but not
                    enabled. Another login manager installed but not enabled
                    gets a menu (enable it, SDDM instead, leave it); with
                    --with-sddm SDDM takes its place, and --yes never
                    enables it. One already enabled is left alone.
  --no-voice, --no-depth, --no-sddm

Install:
  -y, --yes         do not ask; go with the plan
  --dry-run         walk the whole install (questions, plan, every step)
                    showing what would run; nothing is changed, no sudo
  --no-deps         skip packages and services (sources + binaries only)
  --minimal         core, terminal and compositor only (no default SDDM)
  --with-tools      install OCR, Gradia, recorder, audio tools, khal and tmux separately
  --no-fish         do not install fish, Starship and fastfetch, and leave the
                    terminal as it is. By default a first install opens fish
                    in kitty with a themed prompt and a greeting; the login
                    shell is not changed (a login shell other than bash or sh
                    stays in kitty too)
  --no-aur          Arch: skip the AUR helper for Extras
  --force           fix what blocks the packages: upgrade the whole system
                    first, replace conflicting packages (pulseaudio, jack2,
                    tlp ... by what the plan installs; the plan lists them),
                    clear a stale package-manager lock and rebuild the
                    source-built dependencies (Quickshell after a Qt upgrade)
  --reboot          reboot at the end without asking (needs a terminal)
  --no-reboot       do not offer the reboot at the end
  --update          update an existing install: pull, rebuild, reinstall the
                    binaries (what '$APP_ID update' runs)
  --verbose         show command output instead of spinners
  --dir PATH        source checkout       (default ~/.local/src/$APP_ID, env YOZAKURA_SRC)
  --bin-dir PATH    where binaries go     (default ~/.local/bin, env YOZAKURA_BIN_DIR)
  --branch NAME     git branch            (env YOZAKURA_BRANCH; implies --channel git)
  --channel NAME    update channel: stable (X.Y.Z releases), beta (X.Y.Z-beta.N
                    pre-releases and newer stable releases) or git (every
                    commit on main). An install saves it as the setting
                    system.updateChannel; an update uses that setting
                    (default stable). Only releases newer than $LAST_RELEASE_WITHOUT_CHANNELS
                    (the last one without channels) count; until one
                    exists stable and beta build main. A checkout
                    already at or past the channel's newest release is
                    kept as it is.
                    Without --channel a first install builds main and is
                    then on the default stable channel: updates keep it
                    where it is until a newer release is tagged, then move
                    it to that release. To keep following main, pass
                    --channel git (later: '$APP_ID update channel git').
  --ref TAG         stable/beta: check out this release tag (what
                    '$APP_ID update' passes after deciding the target)
  --allow-downgrade stable/beta: move to the release even when the checkout
                    is ahead of it or has commits that are on no branch of
                    origin (they stay on their branch, no longer built)
  -h, --help        this help

Environment: YOZAKURA_REPO_URL (git remote or path), YOZAKURA_RAW_BASE (where
the package list is fetched from), YOZAKURA_FLAKE (NixOS), YOZAKURA_GPU
(NVIDIA, AMD or Intel: overrides the graphics detection), YOZAKURA_OS_RELEASE
(an os-release file to read instead of /etc/os-release), YOZAKURA_SYS_BIN
(where the binaries are linked when needed, default /usr/local/bin).

Exit status: 0 installed (an optional feature that failed is listed under
NEEDS ATTENTION), 1 the install stopped, 2 installed but needs attention (a
required component is missing, or the login screen could not be set up).
Log: $LOG_FILE
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --with-voice) WITH_VOICE=1 ;;
    --with-depth) WITH_DEPTH=1 ;;
    --with-sddm) WITH_SDDM=1 ;;
    --no-voice) WITH_VOICE=0 ;;
    --no-depth) WITH_DEPTH=0 ;;
    --no-sddm) WITH_SDDM=0 ;;
    --no-deps) INSTALL_DEPS=0 ;;
    --minimal) MINIMAL=1 ;;
    --with-tools) WITH_TOOLS=1 ;;
    --no-aur) USE_AUR=0 ;;
    --no-fish) WITH_FISH=0 ;;
    --force | --replace-conflicts) FORCE=1 ;;
    --no-compositor-config | --no-hyprland) COMP_CONFIG=0 ;;
    --exclusive) EXCLUSIVE=1 ;;
    --reboot) REBOOT=1 ;;
    --no-reboot) REBOOT=0 ;;
    --dry-run) DRY_RUN=1 ;;
    --verbose) VERBOSE=1 ;;
    --update) UPDATE_ONLY=1 INSTALL_DEPS=0 ASSUME_YES=1 COMP_CONFIG=0 REBOOT=0 ;;
    --allow-downgrade) ALLOW_DOWNGRADE=1 ;;
    -y | --yes) ASSUME_YES=1 ;;
    --dir | --bin-dir | --branch | --compositor | --channel | --ref)
      [[ $# -ge 2 ]] || die "$1 needs a value"
      case "$1" in
      --compositor)
        COMPOSITOR="${2,,}"
        [[ " ${COMPOSITORS[*]} " == *" $COMPOSITOR "* ]] || die "Unknown compositor: $2" "Choose one of: ${COMPOSITORS[*]}"
        ;;
      --dir) SRC_DIR="$2" ;;
      --channel)
        valid_channel "$2" || die "Unknown update channel: $2" "Choose one of: stable beta git"
        CHANNEL="$2" CHANNEL_SET=1
        ;;
      --ref) REF="$2" ;;
      --bin-dir) BIN_DIR="$2" ;;
      --branch)
        BRANCH="$2"
        [[ -n "${YOZAKURA_RAW_BASE:-}" ]] || RAW_BASE="https://raw.githubusercontent.com/23iq/yozakura/$BRANCH"
        ;;
      esac
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "Unknown option: $1" "See: install.sh --help" ;;
    esac
    shift
  done
  [[ "$MINIMAL" == 0 ]] || WITH_SDDM="${WITH_SDDM:-0}"
  if [[ "$UPDATE_ONLY" == 1 ]]; then WITH_VOICE=0 WITH_DEPTH=0 WITH_SDDM=0; fi
  if [[ -n "$BRANCH" && ("$CHANNEL" == stable || "$CHANNEL" == beta) ]]; then
    die "--branch follows a branch; it goes with --channel git, not $CHANNEL."
  fi
  [[ -z "$BRANCH" ]] || CHANNEL=git
  if [[ -n "$REF" && "$CHANNEL" != stable && "$CHANNEL" != beta ]]; then
    die "--ref needs --channel stable or beta."
  fi
  if [[ -n "$REF" ]] && ! has_channels "$REF"; then
    die "--ref $REF is not a release with update channels." \
      "Releases up to $LAST_RELEASE_WITHOUT_CHANNELS predate them; name a newer X.Y.Z or X.Y.Z-beta.N tag."
  fi
}

# === Terminal and prompts ===
# The script is usually piped into bash (stdin is the script), so answers
# come from /dev/tty. Without a terminal every question takes its default.
detect_tty() {
  if (exec </dev/tty) 2>/dev/null && (exec >/dev/tty) 2>/dev/null; then TTY=/dev/tty; fi
}

# ask "question" y|n -> status 0 for yes
ask() {
  local question="$1" default="$2" hint reply
  if [[ -z "$TTY" || "$ASSUME_YES" == 1 ]]; then
    [[ "$default" == y ]]
    return
  fi
  [[ "$default" == y ]] && hint="Y/n" || hint="y/N"
  printf '  %s%s%s %s [%s] ' "$C_PINK" "$G_ASK" "$C_OFF" "$question" "$hint" >"$TTY"
  read -r reply <"$TTY" || reply=""
  [[ "${reply:-$default}" =~ ^[Yy] ]]
}

# === sudo ===
# sudo_setup_lines [user]: the commands (shown, never run) that give this
# distribution a user with sudo rights, for a system where only root exists
# yet or sudo is missing. Arch: a full upgrade with it (no partial upgrades).
sudo_setup_lines() {
  local who="${1:-yourname}" wheel
  wheel="$(wheel_line)"
  case "$DISTRO" in
  arch) printf '%s\n' "pacman -Syu sudo" "useradd -m -G wheel $who" "passwd $who" "$wheel" ;;
  fedora) printf '%s\n' "dnf install sudo" "useradd -m -G wheel $who" "passwd $who" ;;
  suse) printf '%s\n' "zypper install sudo" "useradd -m -G wheel $who" "passwd $who" "$wheel" ;;
  debian) printf '%s\n' "apt install sudo" "adduser $who" "usermod -aG sudo $who" ;;
  # Users and sudo are declared in the system configuration; wheel may use
  # sudo out of the box.
  nixos) printf '%s\n' "# in /etc/nixos/configuration.nix:" \
    "users.users.$who = { isNormalUser = true; extraGroups = [ \"wheel\" ]; };" \
    "nixos-rebuild switch" "passwd $who" ;;
  *) printf '%s\n' "install sudo with the package manager" "useradd -m -G wheel $who" "passwd $who" "$wheel" ;;
  esac
}

# wheel_line: the command that lets the wheel group use sudo: a new
# sudoers.d file, mode 0440 like the rest, never replacing one already there.
wheel_line() {
  printf '%s' "[ -e /etc/sudoers.d/10-wheel ] || echo '%wheel ALL=(ALL:ALL) ALL' | install -m 0440 /dev/stdin /etc/sudoers.d/10-wheel"
}

# admin_group: the group whose members may use sudo here.
admin_group() { if [[ "$DISTRO" == debian ]]; then echo sudo; else echo wheel; fi; }

# sudo_grant_lines USER: the commands (as root) that let USER use sudo.
sudo_grant_lines() {
  case "$DISTRO" in
  debian | fedora) printf '%s\n' "usermod -aG $(admin_group) $1" ;;
  nixos) printf '%s\n' "users.users.$1.extraGroups = [ \"wheel\" ];" "nixos-rebuild switch" ;;
  *) printf '%s\n' "usermod -aG wheel $1" "$(wheel_line)" ;;
  esac
}

# die_without_user TITLE: TITLE, then (as root) how to create a user with
# sudo rights, or for the user running this how to get sudo, and run the
# installer again.
die_without_user() {
  local lines=() l me
  if [[ "$EUID" -eq 0 ]]; then
    while IFS= read -r l; do lines+=("  $l"); done < <(sudo_setup_lines)
    [[ "$DISTRO" != arch ]] || lines+=("  Or run bash scripts/prepare-arch.sh from a local checkout.")
    die "$1" "The installer runs as your user and uses sudo for the system steps." \
      "No user with sudo rights yet? As root on ${DISTRO_NAME:-this system} (replace yourname):" \
      "${lines[@]}" "Then log in as that user (or: su - yourname) and run the installer again."
  fi
  me="$(id -un)"
  while IFS= read -r l; do lines+=("  $l"); done < <(sudo_setup_lines "$me" | head -n1 && sudo_grant_lines "$me")
  die "$1" "As root (su -) on ${DISTRO_NAME:-this system}:" "${lines[@]}" "Then log in again as $me and run the installer again."
}

need_sudo() {
  [[ "$SUDO_OK" == 1 ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then
    try_sudo
    return 0
  fi
  has_cmd sudo || die_without_user "sudo is not installed."
  [[ -n "$TTY" ]] || sudo -n true 2>/dev/null || die "sudo needs a password but there is no terminal." "Run 'sudo -v' first."
  SUDO_FAILED=0
  if ! try_sudo; then
    local lines=() l me group
    me="$(id -un)" group="$(admin_group)"
    # Debian and Fedora let the admin group use sudo out of the box: a
    # member was refused for the password.
    if [[ "$DISTRO" == debian || "$DISTRO" == fedora ]] && [[ " $(id -nG "$me" 2>/dev/null) " == *" $group "* ]]; then
      die "sudo authentication failed: the password was not accepted." "$me is in the $group group; run the installer again and retype it."
    fi
    while IFS= read -r l; do lines+=("  $l"); done < <(sudo_grant_lines "$me")
    die "sudo authentication failed." "If the password was right, $me may not use sudo yet. To allow it, as root:" \
      "${lines[@]}" "Then log in again and re-run the installer."
  fi
}

# try_sudo: need_sudo that reports instead of ending the install; a refused
# password is not asked for again.
try_sudo() {
  [[ "$SUDO_OK" == 1 ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then
    has_cmd sudo || warn "sudo is not installed; the real install needs it here."
    info "sudo would ask for your password here (a dry run never asks)."
    SUDO_OK=1
    return 0
  fi
  [[ "$SUDO_FAILED" == 0 ]] && has_cmd sudo || return 1
  if ! sudo -n true 2>/dev/null; then
    if [[ -z "$TTY" ]]; then
      SUDO_FAILED=1
      return 1
    fi
    info "sudo may ask for your password."
    if ! sudo -v; then
      SUDO_FAILED=1
      return 1
    fi
  fi
  SUDO_OK=1
  # Keep the timestamp fresh for long package and build steps (the tests'
  # sandbox turns it off: its sudo is a stub).
  [[ -n "${YOZAKURA_NO_SUDO_KEEPALIVE:-}" ]] && return 0
  (while kill -0 "$$" 2>/dev/null; do
    sudo -n true 2>/dev/null
    sleep 50
  done) &
  KEEPALIVE_PID=$!
  trap '[[ -n "$KEEPALIVE_PID" ]] && kill "$KEEPALIVE_PID" 2>/dev/null' EXIT
}

# === System detection ===
detect_system() {
  local id="" name="" like=""
  if [[ -r "$OS_RELEASE" ]]; then
    # shellcheck disable=SC1090
    id="$(. "$OS_RELEASE" && echo "${ID:-}")" like="$(. "$OS_RELEASE" && echo "${ID_LIKE:-}")" name="$(. "$OS_RELEASE" && echo "${PRETTY_NAME:-}")"
  fi
  DISTRO_NAME="${name:-unknown}"
  # The family: os-release first (a stray pacman on Ubuntu does not make it
  # Arch), then whichever package manager is there.
  local ids=" $id $like "
  if [[ -f /etc/NIXOS || "$id" == nixos ]]; then
    DISTRO=nixos
  elif [[ "$ids" == *" arch "* || "$ids" == *" archlinux "* ]]; then
    DISTRO=arch
  elif [[ "$ids" == *" fedora "* ]]; then
    DISTRO=fedora
  elif [[ "$ids" =~ \ (suse|opensuse|opensuse-tumbleweed|opensuse-leap|sles)\  ]]; then
    DISTRO=suse
  elif [[ "$ids" == *" debian "* || "$ids" == *" ubuntu "* ]]; then
    DISTRO=debian
  elif has_cmd pacman; then
    DISTRO=arch
  elif has_cmd dnf; then
    DISTRO=fedora
  elif has_cmd zypper; then
    DISTRO=suse
  elif has_cmd apt-get; then
    DISTRO=debian
  else
    DISTRO=other
  fi

  local v vendors=()
  for v in /sys/class/drm/card*/device/vendor; do
    [[ -r "$v" ]] || continue
    case "$(cat "$v")" in
    0x10de) vendors+=(NVIDIA) ;;
    0x1002) vendors+=(AMD) ;;
    0x8086) vendors+=(Intel) ;;
    esac
  done
  GPU="$(printf '%s\n' "${vendors[@]:-}" | sort -u | paste -sd/ -)"
  GPU="${YOZAKURA_GPU:-${GPU:-unknown}}"

  detect_login
  return 0
}

has_systemd() { [[ -d "$SYSROOT/run/systemd/system" ]]; }

# The login managers looked for, in this order.
LOGIN_MANAGERS=(sddm gdm gdm3 lightdm greetd ly lxdm)

# dm_unit_file NAME: NAME's systemd unit file (ly: the ly@ template of 1.1+).
dm_unit_file() {
  local d u
  for d in "$SYSROOT/usr/lib/systemd/system" "$SYSROOT/lib/systemd/system" "$SYSROOT/etc/systemd/system"; do
    for u in "$1.service" "$1@.service"; do
      [[ -f "$d/$u" ]] && printf '%s\n' "$d/$u" && return 0
    done
  done
  return 1
}

# dm_installed NAME: its unit file or its command is there (gdm may live
# in an sbin directory outside the user's PATH).
dm_installed() { dm_unit_file "$1" >/dev/null || has_cmd "$1"; }

# dm_unit NAME: the unit `systemctl enable` takes. ly 1.1+ runs as
# ly@ttyN on the second console; older ly has a plain ly.service.
dm_unit() {
  if [[ "$1" == ly && "$(dm_unit_file ly)" == *@.service ]]; then echo "ly@tty2.service"; else echo "$1.service"; fi
}

# dm_enable UNIT: the systemctl command that enables login manager UNIT.
# Over a dangling display-manager.service link (DM_STALE_LINK) systemd
# refuses a plain enable ("already exists and is a symlink to gdm.service");
# --force replaces that link, which points nowhere anyway.
dm_enable() {
  if [[ "$DM_STALE_LINK" == 1 ]]; then echo "systemctl enable --force $1"; else echo "systemctl enable $1"; fi
}

# detect_login: DM = the login manager found, DM_STATE = enabled (it starts
# at boot), disabled (installed, nothing starts it), managed (the
# distribution's own display-manager.service unit picks it) or unknown (no
# systemd: whether an init script starts it is not guessed). systemd starts
# every one of them through the display-manager.service link but ly, whose
# ly@ttyN (or ly.service) is wanted by a target directly.
detect_login() {
  local link="$SYSROOT/etc/systemd/system/display-manager.service" v w u
  DM="" DM_STATE="" DM_STALE_LINK=0
  if has_systemd; then
    # A dangling link (its login manager removed) enables nothing, but
    # systemd still refuses a plain enable of another one over it.
    if [[ -L "$link" && -e "$link" ]]; then
      DM="$(basename "$(readlink -f "$link")" .service)" DM_STATE=enabled
      return 0
    fi
    [[ -L "$link" ]] && DM_STALE_LINK=1
    # openSUSE: display-manager.service is a unit file of its own that
    # starts the login manager update-alternatives selects; left to it.
    for u in "$SYSROOT"/{usr/lib,lib,etc}/systemd/system/display-manager.service; do
      if [[ -f "$u" && ! -L "$u" ]]; then
        DM="$(dm_alternative)" DM_STATE=managed
        return 0
      fi
    done
    for w in "$SYSROOT"/etc/systemd/system/*.wants/ly.service "$SYSROOT"/etc/systemd/system/*.wants/ly@*.service; do
      [[ -e "$w" ]] && DM=ly DM_STATE=enabled && return 0
    done
    for v in "${LOGIN_MANAGERS[@]}"; do
      dm_installed "$v" && DM="$v" DM_STATE=disabled && return 0
    done
    return 0
  fi
  for v in "${LOGIN_MANAGERS[@]}"; do
    has_cmd "$v" && DM="$v" DM_STATE=unknown && return 0
  done
  return 0
}

# dm_alternative: the login manager update-alternatives selects
# (default-displaymanager), else "display-manager".
dm_alternative() {
  local alt="$SYSROOT/etc/alternatives/default-displaymanager"
  if [[ -e "$alt" ]]; then basename "$(readlink -f "$alt")"; else echo display-manager; fi
}

# login_ready: a login screen comes up at boot after this install.
login_ready() {
  [[ "$DM_STATE" == enabled ]] && return 0
  [[ -n "$DM_ENABLE" && " ${SERVICES[*]} " == *" $DM_ENABLE "* ]] && ! failed "$DM_ENABLE" && return 0
  [[ " ${SERVICES[*]} " == *" sddm "* ]] && ! failed sddm
}

# === Compositor ===
comp_name() {
  case "$1" in
  hyprland) echo Hyprland ;;
  mango) echo Mango ;;
  *) echo "$1" ;;
  esac
}

comp_about() {
  case "$1" in
  hyprland) echo "dynamic tiling with rich animations; the most tested with $DISPLAY_NAME" ;;
  niri) echo "scrollable tiling: windows open on an endless horizontal strip" ;;
  mango) echo "light, fast dwl-style tiling with many layouts" ;;
  esac
}

# comp_bin NAME: the compositor's executable (to tell whether it is there).
comp_bin() {
  case "$1" in
  hyprland) echo Hyprland ;;
  *) echo "$1" ;;
  esac
}

# comp_pkg NAME: its package (to tell whether this distribution has it).
comp_pkg() {
  case "$1" in
  mango) echo mangowm ;;
  *) echo "$1" ;;
  esac
}

# upgrade_cmd: the full-upgrade command --force runs first.
upgrade_cmd() {
  case "$DISTRO" in
  arch) echo "pacman -Syu" ;;
  fedora) echo "dnf upgrade --refresh" ;;
  suse) grep -qs tumbleweed "$OS_RELEASE" && echo "zypper dup" || echo "zypper update" ;;
  debian) echo "apt full-upgrade" ;;
  esac
}

# comp_supported NAME: whether this distribution packages it (Mango: Arch
# only; elsewhere only when it is installed already).
comp_supported() { [[ "$1" != mango || "$DISTRO" == arch || "$DISTRO" == other ]] || has_cmd mango; }

# comp_config NAME: the user config file '$APP_ID install NAME' adds its block to.
comp_config() {
  case "$1" in
  hyprland) echo "${XDG_CONFIG_HOME:-$HOME/.config}/hypr/$(hypr_entry)" ;;
  niri) echo "${XDG_CONFIG_HOME:-$HOME/.config}/niri/config.kdl" ;;
  mango) echo "${XDG_CONFIG_HOME:-$HOME/.config}/mango/config.conf" ;;
  esac
}

# choose_compositor: COMPOSITOR = --compositor, else the configured one (a
# re-run never asks again), else the answer to a menu of the ones this
# distribution has (Hyprland without a terminal or with --yes).
choose_compositor() {
  local saved="$DATA_DIR/compositor" c="" opts=() i reply
  [[ -e "$saved" || -e "$DATA_DIR/shell_repo" ]] && PREV_INSTALL=1
  if [[ -n "$COMPOSITOR" ]]; then
    comp_supported "$COMPOSITOR" && return 0
    warn "$(comp_name "$COMPOSITOR") is not packaged for $DISTRO_NAME (Arch only)."
  elif [[ -r "$saved" ]]; then
    read -r c <"$saved" || true
    c="${c,,}"
    if [[ " ${COMPOSITORS[*]} " == *" $c "* ]] && comp_supported "$c"; then
      COMPOSITOR="$c"
      return 0
    fi
  fi
  for c in "${COMPOSITORS[@]}"; do comp_supported "$c" && opts+=("$c"); done
  if [[ -z "$TTY" || "$ASSUME_YES" == 1 || ${#opts[@]} -eq 1 ]]; then
    [[ -n "$COMPOSITOR" ]] && info "Using $(comp_name "${opts[0]}") instead."
    COMPOSITOR="${opts[0]}"
    return 0
  fi
  compositor_menu "${opts[@]}"
  while true; do
    printf '  %s%s%s Compositor [1-%d, Enter = 1] ' "$C_PINK" "$G_ASK" "$C_OFF" "${#opts[@]}" >"$TTY"
    read -r reply <"$TTY" || reply=""
    reply="${reply:-1}"
    if [[ "$reply" =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= ${#opts[@]})); then
      COMPOSITOR="${opts[reply - 1]}"
      break
    fi
    for i in "${!opts[@]}"; do
      [[ "${reply,,}" == "${opts[i]}" ]] && COMPOSITOR="${opts[i]}" && break 2
    done
  done
  ok "Compositor: $(comp_name "$COMPOSITOR")"
}

# compositor_menu NAME...: the numbered choices, a name and a line about each.
compositor_menu() {
  local i c tag about
  echo >&2
  ui_box_top "Choose your compositor"
  for ((i = 1; i <= $#; i++)); do
    c="${!i}" tag="" about="$(comp_about "$c")"
    ((i == 1)) && tag+="  ${C_PINK}recommended$C_OFF"
    has_cmd "$(comp_bin "$c")" && tag+="  ${C_GREEN}$G_OK installed$C_OFF"
    [[ "$c" == niri && "$DISTRO" == fedora ]] && about+=" (may need: sudo dnf copr enable yalter/niri)"
    ui_box_row ""
    ui_box_row "$(printf '%s%d%s  %s%s%s%s' "$C_PINK$C_BOLD" "$i" "$C_OFF" "$C_BOLD" "$(comp_name "$c")" "$C_OFF" "$tag")"
    ui_box_row "   $C_DIM$about$C_OFF"
  done
  comp_supported mango || { ui_box_row "" && ui_box_row "${C_DIM}Mango is not listed: it is packaged for Arch only.$C_OFF"; }
  ui_box_row ""
  ui_box_bottom
  echo >&2
}

# choose_login: what shows the login screen. SDDM is offered only where no
# login manager starts at boot. One that is installed but not enabled is
# reported: SDDM's own question, or for another one a choice between
# enabling it, SDDM instead, or leaving it (then the console). --yes and a
# run without a terminal never enable somebody else's login manager.
choose_login() {
  local explicit="$WITH_SDDM"
  WITH_SDDM="${WITH_SDDM:-0}"
  if [[ "$DM_STATE" == enabled && "$DM" != sddm && "$WITH_SDDM" == 1 ]]; then
    warn "Keeping the enabled $DM login manager. Skipping SDDM."
    WITH_SDDM=0
  fi
  if [[ "$DM_STATE" == unknown ]]; then
    info "Login manager: $DM found; without systemd whether it starts at boot is not checked."
    return 0
  fi
  if [[ "$DM_STATE" == managed ]]; then
    info "Login manager: $DM, managed by ${DISTRO_NAME:-the distribution} (display-manager.service); left as it is."
    [[ "$WITH_SDDM" == 1 ]] && warn "--with-sddm skipped: the distribution manages the login manager."
    WITH_SDDM=0
    return 0
  fi
  [[ "$INSTALL_DEPS" == 1 ]] && has_systemd || return 0
  [[ "$DM_STATE" == enabled ]] && return 0
  if [[ -z "$DM" ]]; then
    [[ -n "$explicit" ]] && return 0
    ask "No login screen found. Set up SDDM with the $DISPLAY_NAME theme?" y && WITH_SDDM=1
    return 0
  fi
  if [[ "$DM" == sddm ]]; then
    [[ -n "$explicit" ]] && return 0
    ask "SDDM is installed but not enabled (no login screen at boot). Enable it with the $DISPLAY_NAME theme?" y && WITH_SDDM=1
    return 0
  fi
  if [[ "$explicit" == 1 ]]; then
    info "$DM is installed but not enabled; SDDM takes its place (--with-sddm), $DM stays as it is."
    return 0
  fi
  if [[ -z "$TTY" || "$ASSUME_YES" == 1 ]]; then
    warn "$DM is installed but not enabled: no login screen comes up at boot."
    info "Left as it is (another login manager is only enabled when you choose it). Start the session from a console, or enable it: sudo $(dm_enable "$(dm_unit "$DM")")"
    return 0
  fi
  local opts=(enable) reply
  [[ "$explicit" == 0 ]] || opts+=(sddm)
  opts+=(leave)
  login_menu "${opts[@]}"
  while true; do
    printf '  %s%s%s Login screen [1-%d, Enter = 1] ' "$C_PINK" "$G_ASK" "$C_OFF" "${#opts[@]}" >"$TTY"
    read -r reply <"$TTY" || reply=""
    reply="${reply:-1}"
    [[ "$reply" =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= ${#opts[@]})) && break
  done
  case "${opts[reply - 1]}" in
  enable)
    DM_ENABLE="$(dm_unit "$DM")"
    ok "Login screen: $DM (enabled from the next boot)"
    ;;
  sddm)
    WITH_SDDM=1
    ok "Login screen: SDDM with the $DISPLAY_NAME theme"
    ;;
  *) info "Login screen: none; the closing steps say how to start from a console." ;;
  esac
}

# login_menu CHOICE...: the choices for an installed login manager that is
# not enabled.
login_menu() {
  local i=0 c
  echo >&2
  ui_box_top "Login screen"
  ui_box_row ""
  ui_box_row "$DM is installed but not enabled: nothing shows a login screen at boot."
  for c in "$@"; do
    i=$((i + 1))
    ui_box_row ""
    case "$c" in
    enable) ui_box_row "$(printf '%s%d%s  %sEnable %s%s  %s(sudo %s)%s' "$C_PINK$C_BOLD" "$i" "$C_OFF" "$C_BOLD" "$DM" "$C_OFF" "$C_DIM" "$(dm_enable "$(dm_unit "$DM")")" "$C_OFF")" ;;
    sddm) ui_box_row "$(printf '%s%d%s  %sInstall SDDM with the %s theme instead%s  %s(%s stays installed, not enabled)%s' "$C_PINK$C_BOLD" "$i" "$C_OFF" "$C_BOLD" "$DISPLAY_NAME" "$C_OFF" "$C_DIM" "$DM" "$C_OFF")" ;;
    leave) ui_box_row "$(printf '%s%d%s  %sLeave it%s  %s(log in on a console and start %s there)%s' "$C_PINK$C_BOLD" "$i" "$C_OFF" "$C_BOLD" "$C_OFF" "$C_DIM" "$(comp_name "${COMPOSITOR:-hyprland}")" "$C_OFF")" ;;
    esac
  done
  ui_box_row ""
  ui_box_bottom
  echo >&2
}

# === Package list (backend/pkg/deps/packages.tsv) ===
load_deps() {
  local local_tsv="$SRC_DIR/$DEPS_PATH"
  if DEPS_TSV="$(curl -fsSL --connect-timeout 10 --max-time 45 --retry 2 "$RAW_BASE/$DEPS_PATH" 2>/dev/null)" && [[ -n "$DEPS_TSV" ]]; then
    return
  fi
  if [[ -r "$local_tsv" ]]; then
    DEPS_TSV="$(cat "$local_tsv")"
    return
  fi
  die "Could not fetch the package list from $RAW_BASE/$DEPS_PATH." "Check your connection, or set YOZAKURA_RAW_BASE."
}

# deps_column: the packages.tsv column of this distribution family.
deps_column() {
  case "$DISTRO" in
  arch) echo 4 ;;
  fedora) echo 5 ;;
  suse) echo 6 ;;
  debian) echo 7 ;;
  *) echo 0 ;;
  esac
}

# deps_for COLUMN: package names of every row whose need is wanted. Plain
# bash: a minimal system may not have awk yet.
deps_for() {
  local col="$1" wanted="|build|required|${COMPOSITOR:-hyprland}|" line f p
  [[ "$MINIMAL" == 1 ]] || wanted+="standard|"
  [[ "$WITH_VOICE" == 1 ]] && wanted+="voice|"
  [[ "$WITH_DEPTH" == 1 ]] && wanted+="depth|"
  [[ "$WITH_SDDM" == 1 ]] && wanted+="sddm|"
  [[ ${2:-} == tools ]] && wanted="|tools|"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == "#"* ]] && continue
    IFS=$'\t' read -ra f <<<"$line"
    ((${#f[@]} >= 6 && col >= 1 && col <= ${#f[@]})) || continue
    [[ "${f[col - 1]}" != "-" ]] || continue
    [[ "$WITH_FISH" == 1 || " fish starship fastfetch " != *" ${f[0]} "* ]] || continue
    [[ "$wanted" == *"|${f[1]}|"* || ( ${2:-} != tools && " kitty fontconfig jq xdg-utils wl-clipboard portal-gtk " == *" ${f[0]} "* ) ]] || continue
    for p in ${f[col - 1]}; do printf '%s\n' "$p"; done
  done < <(printf '%s\n' "$DEPS_TSV")
}

# The source builders (scripts/deps/<name>.sh) by package name: a package a
# distribution release does not carry is built instead.
SRC_FOR_PKG=" quickshell matugen starship "

# plan_src NAME: build NAME from source, unless it is there (and no --force).
plan_src() {
  local bin="$1"
  [[ "$1" == quickshell ]] && bin=qs
  [[ " ${SRC_BUILDS[*]} " == *" $1 "* ]] && return 0
  has_cmd "$bin" && [[ "$FORCE" == 0 ]] && return 0
  SRC_BUILDS+=("$1")
}

# plan_flatpak ID: a Flathub app (per user).
plan_flatpak() {
  [[ " ${FLATPAKS[*]} " == *" $1 "* ]] && return 0
  [[ -d "/var/lib/flatpak/app/$1" || -d "$HOME/.local/share/flatpak/app/$1" ]] && return 0
  FLATPAKS+=("$1")
}

# Packages that clash with common alternatives. Without --force the planned
# one is skipped when its rival is installed, so the package manager never
# stops at a "remove X?" question; with --force it is installed and the
# rival replaced (REPLACES, shown in the plan).
clash_rivals() {
  local -x LC_ALL=C
  case "$DISTRO:$1" in
  arch:power-profiles-daemon) pacman -Qq tlp tuned tuned-ppd auto-cpufreq 2>/dev/null ;;
  arch:pipewire-pulse) pacman -Qq pulseaudio 2>/dev/null ;;
  arch:pipewire-jack) pacman -Qq jack2 2>/dev/null ;;
  fedora:power-profiles-daemon | suse:power-profiles-daemon) rpm -q --qf '%{NAME}\n' tlp tuned-ppd 2>/dev/null | grep -v ' ' ;;
  debian:power-profiles-daemon) dpkg_installed tlp tuned ;;
  debian:pipewire-pulse) dpkg_installed pulseaudio ;;
  esac
  return 0
}

# keep_pkg NAME: whether NAME goes into the plan (status 1 = skipped).
keep_pkg() {
  local rivals r
  # A working alternative build (quickshell-git, hyprland-git ...) stays.
  case "$1" in
  quickshell) has_cmd qs && return 1 ;;
  hyprland) has_cmd Hyprland && return 1 ;;
  niri) has_cmd niri && return 1 ;;
  mangowm) has_cmd mango && return 1 ;;
  matugen) has_cmd matugen && return 1 ;;
  starship) has_cmd starship && return 1 ;;
  esac
  rivals="$(clash_rivals "$1")"
  [[ -z "$rivals" ]] && return 0
  [[ "$FORCE" == 1 ]] || return 1
  for r in $rivals; do REPLACES+=("$r>$1"); done
  return 0
}

# dpkg_installed NAME...: the installed ones among NAMEs.
dpkg_installed() {
  local -x LC_ALL=C
  local name status
  while read -r name status; do
    [[ "$status" == ii* ]] && printf '%s\n' "$name"
  done < <(dpkg-query -W -f='${Package} ${db:Status-Abbrev}\n' "$@" 2>/dev/null || true)
  return 0
}

# not_installed NAME...: the NAMEs this system does not have yet.
not_installed() {
  local -x LC_ALL=C
  (($# > 0)) || return 0
  case "$DISTRO" in
  arch) pacman -T "$@" 2>/dev/null || true ;;
  fedora | suse)
    # whatprovides: names like python3 are capabilities on openSUSE.
    local line re='^(package (.+) is not installed|no package provides (.+))$'
    while IFS= read -r line; do
      [[ "$line" =~ $re ]] && printf '%s\n' "${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
    done < <(rpm -q --whatprovides "$@" 2>/dev/null || true)
    ;;
  debian)
    local have p
    have=" $(dpkg_installed "$@" | tr '\n' ' ') "
    for p in "$@"; do [[ "$have" == *" $p "* ]] || printf '%s\n' "$p"; done
    ;;
  esac
}

# available NAME...: the NAMEs the configured repositories carry. Prints
# every NAME when that cannot be told (no package index yet): the install
# step asks again after refreshing it.
available() {
  local -x LC_ALL=C
  (($# > 0)) || return 0
  local known="" p line name
  case "$DISTRO" in
  arch) known=" $(pacman -Slq 2>/dev/null | tr '\n' ' ') " ;;
  suse)
    while IFS='|' read -r _ name _; do
      name="${name// /}"
      [[ -n "$name" && "$name" != Name ]] && known+=" $name"
    done < <(zypper --no-refresh -q search -x -t package "$@" 2>/dev/null || true)
    [[ -n "$known" ]] && known+=" "
    # Capabilities (python3) are no package names.
    for p in "$@"; do
      [[ -n "$known" && "$known" != *" $p "* ]] &&
        zypper --no-refresh -q search -x --provides "$p" >/dev/null 2>&1 && known+="$p "
    done
    ;;
  debian)
    while IFS= read -r line; do
      if [[ "$line" =~ ^([^[:space:]]+):$ ]]; then
        name="${BASH_REMATCH[1]}"
      elif [[ "$line" =~ ^[[:space:]]+Candidate:\ (.+)$ && "${BASH_REMATCH[1]}" != "(none)" ]]; then
        known+=" $name"
      fi
    done < <(apt-cache policy "$@" 2>/dev/null || true)
    [[ -n "$known" ]] && known+=" "
    ;;
  esac
  if [[ "${known// /}" == "" ]]; then
    printf '%s\n' "$@"
    return 0
  fi
  for p in "$@"; do [[ "$known" == *" $p "* ]] && printf '%s\n' "$p"; done
  return 0
}

# Only use packages from configured repositories. A stale package index
# must never turn a system package into an unreviewed AUR build.
split_available() {
  local p have
  PKGS=()
  (($# > 0)) || return 0
  have=" $(available "$@" | tr '\n' ' ') "
  for p in "$@"; do
    if [[ "$have" == *" $p "* ]]; then
      PKGS+=("$p")
    elif [[ "$SRC_FOR_PKG" == *" $p "* ]]; then
      plan_src "$p"
    else
      UNAVAILABLE+=("$p")
    fi
  done
}

plan_packages() {
  local p all=() repo=()
  mapfile -t all < <(deps_for "$(deps_column)")
  for p in "${all[@]}"; do
    case "$p" in
    aur:*) continue ;; # older catalogs
    src:*) plan_src "${p#src:}" ;;
    flatpak:*) plan_flatpak "${p#flatpak:}" ;;
    *) keep_pkg "$p" && repo+=("$p") ;;
    esac
  done
  if [[ "$DISTRO" == arch ]]; then
    # Without a JACK provider pacman would pick jack2; PipeWire's fits.
    if [[ -n "$(pacman -T jack 2>/dev/null)" ]] || { [[ "$FORCE" == 1 ]] && keep_pkg pipewire-jack; }; then
      repo+=(pipewire-jack)
    fi
  fi
  if [[ "$WITH_TOOLS" == 1 ]]; then
    while read -r p; do
      case "$p" in
      flatpak:*) plan_flatpak "${p#flatpak:}" ;;
      *) TOOL_PKGS+=("$p") ;;
      esac
    done < <(deps_for "$(deps_column)" tools)
    [[ ${#FLATPAKS[@]} -gt 0 ]] && ! has_cmd flatpak && TOOL_PKGS+=(flatpak)
    mapfile -t TOOL_PKGS < <(not_installed "${TOOL_PKGS[@]}" | sort -u)
  fi
  if [[ "$DISTRO" == arch && "$USE_AUR" == 1 ]]; then
    if has_cmd paru && paru --version >/dev/null 2>&1; then AUR_HELPER=paru
    elif has_cmd yay && yay --version >/dev/null 2>&1; then AUR_HELPER=yay
    else AUR_HELPER="yay (bootstrapped from the AUR)"
    fi
    repo+=(base-devel git)
  fi
  mapfile -t repo < <(not_installed "${repo[@]}" | sort -u)
  # Fedora: the COPR is enabled at install time, so its packages cannot be
  # looked up yet; dnf skips the unavailable ones (see verify_core).
  if [[ "$DISTRO" == fedora ]]; then PKGS=("${repo[@]}"); else split_available "${repo[@]}"; fi
}

plan_services() {
  SERVICES=()
  has_systemd || return 0
  local other=""
  if [[ "$MINIMAL" == 0 ]]; then
    for other in iwd systemd-networkd connman; do
      systemctl is-active --quiet "$other" 2>/dev/null && break
      other=""
    done
    [[ -z "$other" ]] && ! systemctl is-enabled --quiet NetworkManager 2>/dev/null && SERVICES+=(NetworkManager)
    systemctl is-enabled --quiet bluetooth 2>/dev/null || SERVICES+=(bluetooth)
  fi
  [[ "$WITH_SDDM" == 1 && "$DM_STATE" != enabled ]] && SERVICES+=(sddm)
  [[ -n "$DM_ENABLE" ]] && SERVICES+=("$DM_ENABLE")
  return 0
}

on_path() { case ":$PATH:" in *":$BIN_DIR:"* | *":${BIN_DIR%/}:"*) return 0 ;; esac; return 1; }

make_plan() {
  PKGS=() TOOL_PKGS=() AUR_HELPER="" UNAVAILABLE=() SRC_BUILDS=() REPLACES=() FLATPAKS=()
  if [[ "$INSTALL_DEPS" == 1 ]]; then
    case "$DISTRO" in
    arch | fedora | suse | debian) plan_packages ;;
    esac
    plan_services
    ADD_INPUT_GROUP=0
    # The group database, not this process: a fresh membership counts.
    [[ " $(id -nG "$(id -un)" 2>/dev/null) " == *" input "* ]] || ADD_INPUT_GROUP=1
  fi
  LINK_BINS=0
  if [[ "$INSTALL_DEPS" == 1 && "$BIN_DIR" != "$SYS_BIN" ]] && { ! on_path || [[ -e "$SYS_BIN/$APP_ID" ]]; }; then LINK_BINS=1; fi
  if [[ -d "$SRC_DIR/.git" || -f "$SRC_DIR/.git" ]]; then REPO_ACTION="update"; else REPO_ACTION="clone"; fi
}

# login_plan: the Login row of the plan, what is there and what happens.
login_plan() {
  local unit
  case "$DM_STATE" in
  enabled) echo "$DM" ;;
  unknown) echo "$DM found (no systemd: whether it starts at boot is not checked)" ;;
  managed) echo "$DM (display-manager.service of the distribution: left as it is)" ;;
  disabled)
    unit="$(dm_unit "$DM")"
    if [[ " ${SERVICES[*]} " == *" ${DM_ENABLE:-none} "* || ("$DM" == sddm && " ${SERVICES[*]} " == *" sddm "*) ]]; then
      echo "$DM is installed but not enabled: enable it (from the next boot)"
    elif [[ " ${SERVICES[*]} " == *" sddm "* ]]; then
      echo "$DM is installed but not enabled: SDDM with the theme instead ($DM stays as it is)"
    else
      echo "$DM is installed but not enabled: left as it is, start from a console (or: sudo $(dm_enable "$unit"))"
    fi
    ;;
  *)
    if [[ " ${SERVICES[*]} " == *" sddm "* ]]; then echo "none: SDDM with the theme (from the next boot)"; else echo "none (console)"; fi
    ;;
  esac
}

feature_box() { [[ "$1" == 1 ]] && printf '%s%s%s' "$C_PINK" "$G_ON" "$C_OFF" || printf '%s%s%s' "$C_DIM" "$G_OFF" "$C_OFF"; }

# tilde PATH: PATH with $HOME shown as ~.
tilde() { [[ "$1" == "$HOME"* ]] && printf '~%s' "${1#"$HOME"}" || printf '%s' "$1"; }

# indented_list TEXT: TEXT folded, dim, under the value column of a box.
indented_list() {
  local line
  ui_box_width
  while IFS= read -r line; do
    ui_box_row "$(printf '%-12s %s%s%s' "" "$C_DIM" "$line" "$C_OFF")"
  done < <(fold -s -w $((UI_OUT - 4 - 13)) <<<"$1")
}

show_plan() {
  local s=" $G_SEP " old
  echo >&2
  ui_box_top "The plan"
  ui_box_head "THIS MACHINE"
  ui_box_kv "System" "$DISTRO_NAME$s$(uname -m)"
  ui_box_kv "Graphics" "$GPU"
  ui_box_kv "Login" "$(login_plan)"
  ui_box_head "INSTALL"
  ui_box_kv "Compositor" "$C_BOLD$(comp_name "$COMPOSITOR")$C_OFF"
  ui_box_kv "Sources" "$REPO_ACTION $(tilde "$SRC_DIR")"
  ui_box_row "$(printf '%-12s %s%s%s' "" "$C_DIM" "$REPO_URL${BRANCH:+ @ $BRANCH}${CHANNEL:+ ($CHANNEL channel)}" "$C_OFF")"
  ui_box_kv "Binaries" "$(tilde "$BIN_DIR")/{$APP_ID,$DAEMON_ID}$([[ "$LINK_BINS" == 1 ]] && echo " + links in $SYS_BIN (sudo)")"
  old="$(old_daemon_paths | paste -sd' ' -)"
  ui_box_kv "Helper" "$SYS_HELPER (root-owned, sudo): the system helper for installing apps from the setup wizard"
  [[ -n "$old" ]] && ui_box_kv "Cleanup" "remove the old $OLD_DAEMON ($old) once $DAEMON_ID is installed"
  if [[ "$INSTALL_DEPS" == 1 ]]; then
    case "$DISTRO" in
    arch | fedora | suse | debian)
      local via="pacman -Syu" r
      [[ "$DISTRO" == arch && "$ASSUME_YES" == 0 && -n "$TTY" ]] && via+=", which asks to confirm"
      [[ "$DISTRO" == fedora ]] && via="dnf, COPR $FEDORA_COPR"
      [[ "$DISTRO" == suse ]] && via="zypper"
      [[ "$DISTRO" == debian ]] && via="apt"
      [[ "$FORCE" == 1 ]] && ui_box_kv "Upgrade" "the whole system first ($(upgrade_cmd)), conflicts resolved (--force)" "$C_YELLOW"
      if [[ ${#PKGS[@]} -eq 0 ]]; then
        ui_box_kv "Packages" "all installed"
      else
        ui_box_kv "Packages" "$C_BOLD${#PKGS[@]}$C_OFF to install with $via (sudo)"
        indented_list "${PKGS[*]}"
      fi
      [[ -n "$AUR_HELPER" ]] && ui_box_kv "AUR" "$AUR_HELPER for Extras"
      [[ ${#TOOL_PKGS[@]} -gt 0 ]] && ui_box_kv "Tools" "${TOOL_PKGS[*]} (optional)"
      [[ ${#FLATPAKS[@]} -gt 0 ]] && ui_box_kv "Flathub" "${FLATPAKS[*]} (per user)"
      [[ ${#SRC_BUILDS[@]} -gt 0 ]] && ui_box_kv "From source" "${SRC_BUILDS[*]} (not packaged here; built after the sources are fetched)"
      for r in "${REPLACES[@]}"; do ui_box_kv "Replaces" "${r%%>*} by ${r#*>} (--force)" "$C_YELLOW"; done
      [[ ${#UNAVAILABLE[@]} -gt 0 ]] &&
        ui_box_kv "Unavailable" "not packaged for $DISTRO_NAME, left out: ${UNAVAILABLE[*]} ('$APP_ID doctor' names what each one does)" "$C_YELLOW"
      [[ " ${UNAVAILABLE[*]} " == *" $(comp_pkg "$COMPOSITOR") "* ]] && ! has_cmd "$(comp_bin "$COMPOSITOR")" &&
        ui_box_kv "Note" "$(comp_name "$COMPOSITOR") itself is not packaged here: install it yourself first, or pick another compositor" "$C_RED"
      [[ "$DISTRO" == fedora && "$COMPOSITOR" == niri ]] &&
        ui_box_kv "Note" "if dnf cannot find niri or xwayland-satellite: sudo dnf copr enable yalter/niri, then re-run" "$C_YELLOW"
      ;;
    *) ui_box_kv "Packages" "no package list for this distribution; '$APP_ID doctor' lists what to install" "$C_YELLOW" ;;
    esac
    [[ ${#SERVICES[@]} -gt 0 ]] && ui_box_kv "Services" "enable ${SERVICES[*]}"
    [[ "$ADD_INPUT_GROUP" == 1 ]] && ui_box_kv "Groups" "add $(id -un) to 'input' (Super-alone binds)"
  fi
  if [[ "$COMP_CONFIG" == 1 ]]; then
    if [[ "$COMPOSITOR" == hyprland ]] && legacy_hypr_block; then
      ui_box_kv "Config" "your ${LEGACY_ID^} block in ~/.config/hypr is switched over on the first start"
    else
      ui_box_kv "Config" "add the $DISPLAY_NAME block to $(tilde "$(comp_config "$COMPOSITOR")")$([[ "$COMPOSITOR" == hyprland ]] && echo " (+ '$APP_ID $POLKIT_FALLBACK': the fallback polkit agent)")"
    fi
  fi
  [[ "$FRESH_TERMINAL" == 1 ]] && ui_box_kv "Terminal" "fish with a themed prompt and fastfetch in kitty; the login shell stays (--no-fish: leave it alone)"
  if [[ "$EXCLUSIVE" == 1 ]]; then
    if [[ "$COMPOSITOR" == hyprland ]]; then
      ui_box_kv "Exclusive" "$DISPLAY_NAME manages the whole Hyprland config ('$APP_ID install hyprland --exclusive')"
    else
      ui_box_kv "Exclusive" "only for Hyprland; ignored for $(comp_name "$COMPOSITOR")" "$C_YELLOW"
    fi
  fi
  ui_box_head "OPTIONAL"
  ui_box_kv "Features" "$(feature_box "$WITH_VOICE") voice   $(feature_box "$WITH_DEPTH") depth clock   $(feature_box "$WITH_SDDM") SDDM theme"
  [[ "$WITH_VOICE" == 1 ]] && ui_box_kv "Voice" "whisper.cpp, $(voice_backend) build"
  ui_box_kv "Later" "apps, fonts and the rest from the setup wizard on the first login"
  [[ "$GPU" == *NVIDIA* ]] && ui_box_kv "Note" "NVIDIA: Wayland compositors need the proprietary driver set up (nvidia-open + kernel modeset)" "$C_YELLOW"
  ui_box_row ""
  if [[ "$DRY_RUN" == 1 ]]; then
    ui_box_kv "Dry run" "every step is shown, nothing runs; no log is written" "$C_YELLOW"
  else
    ui_box_kv "Log" "$C_DIM$(tilde "$LOG_FILE")$C_OFF"
  fi
  ui_box_bottom
  echo >&2
}

confirm_plan() {
  [[ "$ASSUME_YES" == 1 || -z "$TTY" ]] && return 0
  local reply
  printf '  %s%s%s Proceed? [Y/n] ' "$C_PINK" "$G_ASK" "$C_OFF" >"$TTY"
  read -r reply <"$TTY" || reply=n
  [[ "${reply:-y}" =~ ^[Yy] ]] && return 0
  info "Nothing was changed."
  exit 0
}

# === Steps ===
CONFLICT_HINT="or re-run with --force to replace conflicting packages and upgrade the system first."

# wait_pacman_lock: another pacman (an update notifier, a second terminal)
# holds the database; wait for it. A lock nobody holds is left by a crashed
# pacman: --force removes it.
wait_pacman_lock() {
  local lock=/var/lib/pacman/db.lck i
  [[ -e "$lock" ]] || return 0
  if has_cmd pgrep && pgrep -x pacman >/dev/null 2>&1; then
    info "Another pacman is running; waiting for it (up to 5 minutes)."
    for ((i = 0; i < 60; i++)); do
      [[ -e "$lock" ]] || return 0
      sleep 5
    done
    die "pacman is still busy ($lock)." "Let it finish, then re-run the installer."
  fi
  [[ -e "$lock" ]] || return 0
  if [[ "$FORCE" == 1 ]]; then
    would sudo rm -f "$lock"
    done_or_would "Removed the stale pacman lock" "remove the stale pacman lock $lock"
  else
    die "pacman's database is locked ($lock) but no pacman is running." "Remove the stale lock: sudo rm $lock, or re-run with --force."
  fi
}

# Old installs fail the upgrade on new signing keys: the keyring goes first
# (the one partial upgrade Arch recommends).
refresh_keyring() {
  local k keys=()
  for k in archlinux-keyring manjaro-keyring cachyos-keyring endeavouros-keyring; do
    pacman -Q "$k" >/dev/null 2>&1 && keys+=("$k")
  done
  [[ ${#keys[@]} -gt 0 ]] || return 0
  RUN_SOFT=1 run "Refreshing the signing keys (${keys[*]})" "" retry sudo pacman -Sy --needed --noconfirm "${keys[@]}" || true
}

# Read major.minor only. Packages may include epochs and revision suffixes.
candidate_version() {
  local -x LC_ALL=C
  case "$DISTRO" in
  arch) pacman -Si "$1" | sed -nE 's/^Version[[:space:]]*:[[:space:]]*//p' ;;
  debian) apt-cache policy "$1" | sed -nE 's/^[[:space:]]*Candidate: //p' ;;
  suse) zypper --no-refresh -q info "$1" | sed -nE 's/^Version[[:space:]]*:[[:space:]]*//p' ;;
  fedora) dnf -q repoquery --available --latest-limit=1 --queryformat '%{version}' "$1" ;;
  esac
}

preflight_versions() {
  [[ "$DRY_RUN" == 0 ]] || return 0
  local id min pkg bin v major minor
  while read -r _ id min; do
    case "$id" in
    "$COMPOSITOR") bin="$(comp_bin "$id")" pkg="$(comp_pkg "$id")" ;;
    matugen) bin=matugen pkg=matugen ;;
    quickshell) bin=qs pkg=quickshell ;;
    qt6-base)
      bin=""
      case "$DISTRO" in
      debian) pkg=libqt6core6t64 ;;
      fedora) pkg=qt6-qtbase ;;
      suse) pkg=libQt6Core6 ;;
      *) pkg=qt6-base ;;
      esac ;;
    *) continue ;;
    esac
    if [[ -n "$bin" ]] && has_cmd "$bin"; then
      v="$("$bin" --version 2>/dev/null || true)"
    elif [[ " ${SRC_BUILDS[*]} " == *" $id "* ]]; then
      continue
    else
      v="$(candidate_version "$pkg" 2>/dev/null || true)"
      if [[ "$id" == "$COMPOSITOR" && ( " ${UNAVAILABLE[*]} " == *" $pkg "* || -z "$v" || "$v" == "(none)" ) ]]; then
        die "$pkg is unavailable on $DISTRO_NAME." "Install $id >= $min first or select another supported compositor."
      fi
    fi
    if [[ "$v" =~ ([0-9]+)\.([0-9]+) ]]; then
      major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
      if ((10#$major < 10#${min%.*} || (10#$major == 10#${min%.*} && 10#$minor < 10#${min#*.}))); then
        die "$id $major.$minor is too old for $DISPLAY_NAME (requires >= $min)." "Upgrade $id first or choose another compatible setup."
      fi
    fi
  done < <(printf '%s\n' "$DEPS_TSV" | grep '^#min ')
}

check_resources() {
  local path free
  if has_cmd df; then
    for path in / "$HOME"; do
      free="$(df -Pk "$path" 2>/dev/null | tail -1 | tr -s ' ' | cut -d' ' -f4 || true)"
      if [[ "$free" =~ ^[0-9]+$ ]] && (( free < 6*1024*1024 )); then
        warn "$path has less than 6 GiB free. Check space for packages, downloads and the Go build."
      fi
    done
  fi
  if [[ -r /proc/meminfo ]]; then
    read -r _ free _ < /proc/meminfo
    ((free >= 4*1024*1024)) || warn "Less than 4 GiB RAM. Check swap before building from source."
  fi
  if has_systemd && [[ ! -e /dev/dri/card0 && ! -e /dev/dri/card1 ]]; then
    warn "No DRM card detected. Check the kernel graphics driver and firmware before rebooting."
  fi
  return 0
}

install_packages() {
  local hint
  case "$DISTRO" in
  arch)
    wait_pacman_lock
    if [[ ${#PKGS[@]} -gt 0 || ${#TOOL_PKGS[@]} -gt 0 || ${#UNAVAILABLE[@]} -gt 0 || "$FORCE" == 1 ]]; then
      refresh_keyring
    fi
    recheck_available
    hint="Fix the pacman error above, $CONFLICT_HINT"
    local force=()
    # --ask=4 answers "yes" to pacman's "X conflicts with Y. Remove Y?".
    [[ "$FORCE" == 1 ]] && force=(--ask=4)
    # A full upgrade is confirmed by the person unless they said --yes;
    # without a terminal nobody could answer, so that run is a --yes one.
    if [[ ${#PKGS[@]} -gt 0 && "$ASSUME_YES" == 0 && -n "$TTY" ]]; then
      run_attended "Installing ${#PKGS[@]} packages (pacman)" "$hint" \
        sudo pacman -Syu --needed "${force[@]}" "${PKGS[@]}"
    elif [[ ${#PKGS[@]} -gt 0 ]]; then
      run "Installing ${#PKGS[@]} packages (pacman)" "$hint" \
        retry sudo pacman -Syu --needed --noconfirm "${force[@]}" "${PKGS[@]}"
    elif [[ "$FORCE" == 1 || ${#TOOL_PKGS[@]} -gt 0 ]]; then
      run "Upgrading the system (pacman)" "$hint" retry sudo pacman -Syu --noconfirm "${force[@]}"
    fi
    install_aur
    ;;
  fedora)
    hint="Fix the dnf error above, $CONFLICT_HINT"
    # dnf copr is a plugin a minimal install may not have.
    [[ "$DRY_RUN" == 1 ]] || dnf copr --help >/dev/null 2>&1 ||
      run "Installing the dnf COPR plugin" "" retry sudo dnf install -y 'dnf-command(copr)'
    run "Enabling COPR $FEDORA_COPR" "" retry sudo dnf copr enable -y "$FEDORA_COPR"
    preflight_versions
    [[ "$FORCE" == 1 ]] && run "Upgrading the system (dnf)" "$hint" retry sudo dnf upgrade --refresh -y --allowerasing
    if [[ ${#PKGS[@]} -gt 0 ]]; then
      local skip=--skip-unavailable force=()
      [[ "$(dnf --version 2>/dev/null)" == dnf5* ]] || skip=--setopt=strict=0
      [[ "$FORCE" == 1 ]] && force=(--allowerasing)
      run "Installing ${#PKGS[@]} packages (dnf)" "$hint" \
        retry sudo dnf install -y "$skip" "${force[@]}" --setopt=install_weak_deps=False "${PKGS[@]}"
    fi
    ;;
  suse)
    hint="Fix the zypper error above, $CONFLICT_HINT"
    local zyp=(sudo env ZYPP_LOCK_TIMEOUT=300 zypper --non-interactive)
    run "Refreshing the repositories (zypper)" "Check your connection." retry "${zyp[@]}" refresh
    recheck_available
    if [[ "$FORCE" == 1 ]]; then
      # Tumbleweed upgrades with dup; Leap with update.
      local up=update
      grep -qs tumbleweed "$OS_RELEASE" && up=dup
      run "Upgrading the system (zypper $up)" "$hint" retry "${zyp[@]}" "$up" --auto-agree-with-licenses
    fi
    if [[ ${#PKGS[@]} -gt 0 ]]; then
      local force=()
      [[ "$FORCE" == 1 ]] && force=(--force-resolution)
      run "Installing ${#PKGS[@]} packages (zypper)" "$hint" \
        retry "${zyp[@]}" install --auto-agree-with-licenses "${force[@]}" "${PKGS[@]}"
    fi
    ;;
  debian)
    hint="Fix the apt error above, $CONFLICT_HINT"
    local apt=(sudo env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 -y)
    run "Refreshing the package lists (apt)" "Check your connection." retry "${apt[@]}" update
    recheck_available
    if [[ "$FORCE" == 1 ]]; then
      run "Repairing broken packages (apt)" "$hint" "${apt[@]}" --fix-broken install
      run "Upgrading the system (apt)" "$hint" retry "${apt[@]}" full-upgrade
    fi
    if [[ ${#PKGS[@]} -gt 0 ]]; then
      run "Installing ${#PKGS[@]} packages (apt)" "$hint" retry "${apt[@]}" install "${PKGS[@]}"
    fi
    ;;
  esac
  verify_core
  install_tools
}

# Rebuild from the complete catalog after refresh, including previously
# unavailable packages and packages queued for a source build.
recheck_available() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  make_plan
  [[ ${#UNAVAILABLE[@]} == 0 ]] || warn "Not packaged for $DISTRO_NAME: ${UNAVAILABLE[*]}"
  preflight_versions
}

# verify_core: what the shell cannot start without, after the packages. A
# missing Quickshell or matugen is built from source.
verify_core() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  has_cmd qs || plan_src quickshell
  has_cmd matugen || plan_src matugen
}

# build_sources: the scripts/deps/<name>.sh builders, from the checkout.
build_sources() {
  local name script args
  for name in "${SRC_BUILDS[@]}"; do
    script="$SRC_DIR/scripts/deps/$name.sh" args=()
    [[ "$name" == quickshell ]] && args=("$DISTRO")
    [[ "$FORCE" == 1 ]] && args+=(--force)
    if [[ "$DRY_RUN" == 0 && ! -f "$script" ]]; then
      warn "This checkout has no $name builder; install $name yourself."
      FAILED+=("$name")
      continue
    fi
    run_optional "$name" "Building $name from source" "Retry later: bash $script ${args[*]}" bash "$script" "${args[@]}"
  done
}

# install_flatpaks: Flathub apps for what a distribution does not package
# (per user: no sudo, no system remote).
install_flatpaks() {
  [[ ${#FLATPAKS[@]} -gt 0 ]] || return 0
  if [[ "$DRY_RUN" == 0 ]] && ! has_cmd flatpak; then
    warn "flatpak is not installed; skipped: ${FLATPAKS[*]}"
    FAILED+=("flatpak apps")
    return 0
  fi
  run_optional "flathub" "Adding Flathub (per user)" "" \
    flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  run_optional "flatpak apps" "Installing from Flathub: ${FLATPAKS[*]}" "Retry later: flatpak install --user flathub ${FLATPAKS[*]}" \
    retry flatpak install --user -y --noninteractive flathub "${FLATPAKS[@]}"
}

# The helper belongs to Extras. Its setup never depends on missing fonts.
install_aur() {
  [[ "$USE_AUR" == 1 ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then
    [[ "$AUR_HELPER" == yay\ * ]] || return 0
  elif paru --version >/dev/null 2>&1 || yay --version >/dev/null 2>&1; then
    return 0
  fi
  run_optional "AUR helper (yay)" "Bootstrapping yay (AUR helper)" \
    "AUR apps will be unavailable. Re-run the installer to retry." retry bootstrap_yay
}

# makepkg -i uses sudo -k even with --noconfirm. Never let a background
# spinner hide a password prompt. Only pacman needs elevated privileges.
bootstrap_yay() (
  local dir packages=()
  dir="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$dir"' EXIT
  GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=100 -c http.lowSpeedTime=45 clone --depth 1 https://aur.archlinux.org/yay-bin.git "$dir" || return 1
  cd "$dir" || return 1
  PKGDEST="$dir" makepkg --noconfirm || return 1
  shopt -s nullglob
  local file
  for file in "$dir"/yay-bin-[0-9]*.pkg.tar*; do
    [[ "$file" == *.sig ]] || packages+=("$file")
  done
  [[ ${#packages[@]} == 1 ]] || { echo "Expected one yay-bin package"; return 1; }
  sudo -n pacman -U --needed --noconfirm -- "${packages[0]}" && yay --version
)

install_tools() {
  [[ ${#TOOL_PKGS[@]} -gt 0 ]] || return 0
  local cmd=() pkg
  case "$DISTRO" in
  arch) cmd=(pacman -S --needed --noconfirm) ;;
  debian) cmd=(env DEBIAN_FRONTEND=noninteractive apt-get -y install) ;;
  fedora) cmd=(dnf install -y) ;;
  suse) cmd=(zypper --non-interactive install --auto-agree-with-licenses) ;;
  esac
  for pkg in "${TOOL_PKGS[@]}"; do
    run_optional "$pkg" "Installing optional $pkg" "" sudo "${cmd[@]}" "$pkg"
  done
}

configure_system() {
  local svc cmd
  # One service that cannot start (no adapter, a unit renamed upstream)
  # must not keep the others, the login screen among them, disabled.
  for svc in "${SERVICES[@]}"; do
    if [[ "$svc" == sddm || "$svc" == "$DM_ENABLE" ]]; then
      # Starting a display manager now would take over the screen mid-install.
      read -ra cmd <<<"$(dm_enable "$svc")"
      run_optional "$svc" "Enabling ${svc%.service} (from the next boot)" "Enable it later: sudo ${cmd[*]}" sudo "${cmd[@]}"
    else
      run_optional "$svc" "Enabling $svc" "Enable it later: sudo systemctl enable --now $svc" sudo systemctl enable --now "$svc"
    fi
  done
  if [[ "$ADD_INPUT_GROUP" == 1 ]]; then
    run "Adding $(id -un) to the 'input' group" "" add_input_group
  fi
  if [[ ${#SERVICES[@]} -eq 0 ]] && ! has_systemd; then
    info "systemd is not running here; services were left alone."
  fi
}

add_input_group() {
  getent group input >/dev/null || sudo groupadd --system input
  sudo usermod -aG input "$(id -un)"
}

# Publish a complete checkout only. A signal leaves the destination free
# for a retry, and we never delete a directory that appeared meanwhile.
clone_repo() (
  local staging
  staging="$(mktemp -d "$SRC_DIR.clone.XXXXXXXX")" || return 1
  trap 'rm -rf -- "$staging"' EXIT
  git clone ${BRANCH:+--branch "$BRANCH"} -- "$REPO_URL" "$staging" &&
    mv -Tn -- "$staging" "$SRC_DIR" && [[ ! -e "$staging" ]]
)

# === Update channels ===
# stable follows the X.Y.Z release tags, beta the X.Y.Z-beta.N tags and any
# newer stable one, git the branch (main). `yozakura update` decides the tag
# (backend/pkg/updatechannel) and passes --ref; pick_tag is the same rule
# for a run without it. Both are tested against the shared cases of
# tests/fixtures/update-channels.json.
valid_channel() { [[ "$1" == stable || "$1" == beta || "$1" == git ]]; }

# config_channel: the saved system.updateChannel, if any.
config_channel() {
  local file="${XDG_CONFIG_HOME:-$HOME/.config}/$APP_ID/config/system.json" text re
  [[ -r "$file" ]] || return 0
  text="$(<"$file")"
  re='"updateChannel"[[:space:]]*:[[:space:]]*"([a-z]+)"'
  [[ "$text" =~ $re ]] && valid_channel "${BASH_REMATCH[1]}" && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

# resolve_channel: --channel, else the setting of an existing install
# (default stable); a first install without either follows main as before.
resolve_channel() {
  [[ -n "$CHANNEL" ]] && return 0
  CHANNEL="$(config_channel)"
  [[ -z "$CHANNEL" && -e "$SRC_DIR" ]] && CHANNEL=stable
  return 0
}

# The last release without update channels: its install.sh and binary know
# nothing about channels or a detached checkout, so only newer releases are a
# channel's target (backend LastWithoutChannels, UpdateVersions.js
# LAST_WITHOUT_CHANNELS, all checked against the shared fixture).
LAST_RELEASE_WITHOUT_CHANNELS=0.3.1

# version_key TAG: a key that orders versions as a string comparison
# (equal-length digit strings; a release above its own betas); fails for a
# tag that is not X.Y.Z or X.Y.Z-beta.N (optional leading v; each number 0 or
# up to nine digits without a leading zero, as the other implementations).
version_key() {
  local n='(0|[1-9][0-9]{0,8})' re
  re="^v?$n\.$n\.$n(-beta\.$n)?\$"
  [[ "$1" =~ $re ]] || return 1
  printf '%012d%012d%012d%d%012d\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" \
    "$([[ -n "${BASH_REMATCH[5]}" ]] && echo 0 || echo 1)" "${BASH_REMATCH[5]:-0}"
}

# has_channels TAG: TAG is a version newer than LAST_RELEASE_WITHOUT_CHANNELS.
has_channels() {
  local key floor
  key="$(version_key "$1")" || return 1
  floor="$(version_key "$LAST_RELEASE_WITHOUT_CHANNELS")"
  [[ "$key" > "$floor" ]]
}

# pick_tag CHANNEL: the channel's newest tag among the names on stdin (one
# per line; "" when none). Releases up to LAST_RELEASE_WITHOUT_CHANNELS never
# count; of two spellings of one version the one without v wins.
pick_tag() {
  local ch="$1" t key best="" tag="" floor
  floor="$(version_key "$LAST_RELEASE_WITHOUT_CHANNELS")"
  if [[ "$ch" == stable || "$ch" == beta ]]; then
    while IFS= read -r t; do
      key="$(version_key "$t")" || continue
      [[ "$key" > "$floor" ]] || continue
      [[ "$t" == *-beta.* && "$ch" != beta ]] && continue
      if [[ -z "$best" || "$key" > "$best" || ("$key" == "$best" && "$tag" == v* && "$t" != v*) ]]; then
        best="$key" tag="$t"
      fi
    done
  fi
  printf '%s\n' "$tag"
}

# remote_tags: "<commit> <tag>" for each tag of origin, annotated tags read
# as their commit (what `yozakura update` resolves too).
remote_tags() {
  local out sha ref name
  local -A commit=() peeled=()
  out="$(git -C "$SRC_DIR" ls-remote --tags origin)" || return 1
  while IFS=$'\t' read -r sha ref; do
    name="${ref#refs/tags/}"
    [[ "$name" != "$ref" ]] || continue
    if [[ "$name" == *'^{}' ]]; then
      name="${name%'^{}'}" commit[$name]="$sha" peeled[$name]=1
    elif [[ -z "${peeled[$name]:-}" ]]; then
      commit[$name]="$sha"
    fi
  done <<<"$out"
  for name in "${!commit[@]}"; do printf '%s %s\n' "${commit[$name]}" "$name"; done
}

# local_commits TAG_COMMITS...: how many commits of HEAD are on no branch of
# origin and behind none of the given commits (origin's tags): work that
# only exists in this checkout.
local_commits() {
  local c keep=()
  for c in "$@"; do git -C "$SRC_DIR" cat-file -e "$c^{commit}" 2>/dev/null && keep+=("$c"); done
  git -C "$SRC_DIR" rev-list --count HEAD --not --remotes "${keep[@]}" 2>/dev/null || echo 0
}

# checkout_release [fresh]: on the stable/beta channel, move the checkout to
# --ref or the channel's newest tag on origin (a detached HEAD), at the
# commit origin has for it. On its own it only moves forward: a checkout at
# or past the tag (installs that followed main) or on another line stays; a
# fresh clone always moves. Local changes are kept, as on the git channel,
# and so are commits that are on no branch of origin (unless
# --allow-downgrade).
checkout_release() {
  [[ "$CHANNEL" == stable || "$CHANNEL" == beta ]] || return 0
  local tag="$REF" head target src tags n where line
  local -a commits=()
  printf -v src '%q' "$SRC_DIR"
  if [[ "$DRY_RUN" == 1 ]]; then
    dry_note run "git -C $src checkout -q --detach ${tag:-<the newest $CHANNEL release tag>} (kept as it is with local changes or commits, when already at or past it, or while no release has update channels)"
    return 0
  fi
  if ! tags="$(remote_tags)"; then
    warn "Could not read the release tags of origin; building the checkout as it is."
    return 0
  fi
  while IFS= read -r line; do [[ -n "$line" ]] && commits+=("${line%% *}"); done <<<"$tags"
  [[ -n "$tag" ]] || tag="$(while IFS= read -r line; do printf '%s\n' "${line#* }"; done <<<"$tags" | pick_tag "$CHANNEL")"
  if [[ -z "$tag" ]]; then
    where="$(git -C "$SRC_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null)" || where="the checkout"
    warn "No $CHANNEL release with update channels yet (releases up to $LAST_RELEASE_WITHOUT_CHANNELS predate them); building $where as it is."
    info "The $CHANNEL channel is kept: the first release with update channels is installed by '$APP_ID update'."
    return 0
  fi
  target=""
  while IFS= read -r line; do [[ "${line#* }" == "$tag" ]] && target="${line%% *}"; done <<<"$tags"
  [[ -n "$target" ]] || die "Release $tag is not on origin." "See the releases: git -C $src ls-remote --tags origin"
  git -C "$SRC_DIR" cat-file -e "$target^{commit}" 2>/dev/null ||
    die "Release $tag ($target) is not in $SRC_DIR." "Fetch it: git -C $src fetch --tags --force origin"
  head="$(git -C "$SRC_DIR" rev-parse HEAD)"
  if [[ "$head" == "$target" ]]; then
    RELEASE_TAG="$tag"
    ok "Sources at $tag ($CHANNEL channel)"
    return 0
  fi
  if [[ -n "$(git -C "$SRC_DIR" status --porcelain --untracked-files=no)" ]]; then
    warn "$SRC_DIR has local changes; they are kept and built as they are."
    info "To take $tag: commit or stash them, then run '$APP_ID update' again."
    return 0
  fi
  if [[ "${1:-}" != fresh && -z "$REF" && "$ALLOW_DOWNGRADE" == 0 ]] && ! git -C "$SRC_DIR" merge-base --is-ancestor "$head" "$target"; then
    if git -C "$SRC_DIR" merge-base --is-ancestor "$target" "$head"; then
      ok "Sources at $(git -C "$SRC_DIR" rev-parse --short HEAD), at or past $tag (the newest $CHANNEL release)"
    else
      warn "$SRC_DIR is not on the line of $tag; kept as it is."
      info "To move to it anyway: $APP_ID update --channel $CHANNEL --allow-downgrade"
    fi
    return 0
  fi
  if [[ "$ALLOW_DOWNGRADE" == 0 ]] && ! git -C "$SRC_DIR" merge-base --is-ancestor "$head" "$target"; then
    n="$(local_commits "${commits[@]}")"
    if [[ "$n" != 0 ]]; then
      warn "$SRC_DIR has $n commit(s) on no branch of origin that $tag does not contain; kept and built as it is."
      info "To build $tag anyway (the commits stay on their branch): $APP_ID update --channel $CHANNEL --allow-downgrade"
      return 0
    fi
  fi
  if git -C "$SRC_DIR" checkout -q --detach "$target" 2>>"$LOG_FILE"; then
    RELEASE_TAG="$tag"
    ok "Sources at $tag ($CHANNEL channel)"
  else
    warn "Could not check out $tag; building the current tree."
  fi
}

# save_channel: an install given --channel keeps it as the setting (an
# update's --channel is for that run only).
save_channel() {
  [[ "$CHANNEL_SET" == 1 && "$UPDATE_ONLY" == 0 ]] || return 0
  logged "$BIN_DIR/$APP_ID" config set system.updateChannel "$CHANNEL" ||
    warn "Could not save the update channel; set it with: $APP_ID update channel $CHANNEL"
  return 0
}

sync_repo() {
  if [[ ! -e "$SRC_DIR" ]]; then
    would mkdir -p "$(dirname "$SRC_DIR")"
    run "Cloning the sources" "Check the URL and your connection." retry clone_repo
    checkout_release fresh
    return
  fi
  [[ -d "$SRC_DIR/.git" || -f "$SRC_DIR/.git" ]] || die "$SRC_DIR exists but is not a git checkout." "Move it away or pass --dir."
  if [[ "$CHANNEL" == stable || "$CHANNEL" == beta ]]; then
    # forced: a release tag moved on origin replaces the local one instead of
    # failing every later fetch ("would clobber existing tag")
    run "Fetching updates" "Check your connection." git -C "$SRC_DIR" fetch --quiet --tags --force origin
    checkout_release
    return
  fi
  run "Fetching updates" "Check your connection." git -C "$SRC_DIR" fetch --quiet origin ${BRANCH:+"$BRANCH"}
  # git channel: a checkout left on a release tag (detached) goes back to main
  local want="$BRANCH"
  if [[ -z "$want" && "$CHANNEL" == git && "$(git -C "$SRC_DIR" rev-parse --abbrev-ref HEAD)" == HEAD ]]; then
    want=main
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    [[ -n "$want" ]] && dry_line git -C "$SRC_DIR" checkout -q "$want"
    dry_note run "git -C $(printf '%q' "$SRC_DIR") merge --ff-only origin/<branch> (kept as it is with local changes)"
    return
  fi
  if [[ -n "$want" && "$(git -C "$SRC_DIR" rev-parse --abbrev-ref HEAD)" != "$want" ]]; then
    git -C "$SRC_DIR" checkout -q "$want" 2>/dev/null || git -C "$SRC_DIR" checkout -q -b "$want" --track "origin/$want" ||
      die "Could not switch $SRC_DIR to $want." "Local changes in the way? Commit or stash them first."
  fi
  local branch upstream
  branch="$(git -C "$SRC_DIR" rev-parse --abbrev-ref HEAD)"
  upstream="origin/$branch"
  if [[ "$branch" == HEAD ]] || ! git -C "$SRC_DIR" rev-parse --verify --quiet "$upstream" >/dev/null; then
    warn "$SRC_DIR is not on a tracking branch; building it as it is."
    return
  fi
  if [[ -n "$(git -C "$SRC_DIR" status --porcelain --untracked-files=no)" ]] ||
    [[ -n "$(git -C "$SRC_DIR" log --oneline "$upstream..HEAD")" ]]; then
    warn "$SRC_DIR has local changes; they are kept and built as they are."
    info "To take the upstream version: git -C $SRC_DIR reset --hard $upstream"
    return
  fi
  if git -C "$SRC_DIR" merge --ff-only --quiet "$upstream" 2>>"$LOG_FILE"; then
    ok "Sources at $(git -C "$SRC_DIR" rev-parse --short HEAD) ($upstream)"
  else
    warn "Could not fast-forward to $upstream; building the current tree."
  fi
}

# go_switches: whether this go can fetch the toolchain go.mod asks for
# (Go 1.21+); Debian and Ubuntu ship older ones than the backend needs.
go_switches() {
  local v
  v="$(go version 2>/dev/null)" v="${v#*go version go}" v="${v%% *}"
  if [[ "$v" =~ ^1\.([0-9]+) ]]; then ((BASH_REMATCH[1] >= 21)); else [[ "$v" =~ ^[2-9]\. ]]; fi
}

build_backend() {
  if ! has_cmd go || ! has_cmd make || ! go_switches; then
    # Prebuilt binaries are the fallback: they match the sources only when
    # the checkout is at the release they were built from.
    warn "Go 1.21+ or make is missing; trying the prebuilt release binaries instead."
    run "Downloading release binaries" "Install go and make (or drop --no-deps) to build from source." download_release
    return
  fi
  local ver
  ver="$(go version)" ver="${ver#go version }" ver="${ver%% *}"
  # Distributions pin GOTOOLCHAIN=local in their go.env; auto lets an older
  # go download the version go.mod names (an explicit setting wins).
  if ! GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" RUN_SOFT=1 run "Building $APP_ID and $DAEMON_ID ($ver)" "" make -C "$SRC_DIR" build; then
    run "Downloading release binaries instead" "Report the build error above as an issue." download_release
    return
  fi
  if [[ "$DRY_RUN" == 0 && -d "$SRC_DIR/backend/cmd/$DAEMON_ID" && ! -x "$SRC_DIR/$DAEMON_ID" ]]; then
    run "Building $DAEMON_ID" "" go build -C "$SRC_DIR/backend" -o "../$DAEMON_ID" "./cmd/$DAEMON_ID"
  fi
}

# Matching release assets <bin>-linux-<arch>, checked against SHA256SUMS, into
# the checkout (where a build would have put them).
download_release() {
  local arch base b
  case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *)
    echo "no prebuilt binaries for $(uname -m)"
    return 1
    ;;
  esac
  # Never mix a branch checkout with another release's daemon.
  local tag="$RELEASE_TAG"
  if [[ -z "$tag" ]]; then
    tag="$(git -C "$SRC_DIR" describe --tags --exact-match HEAD 2>/dev/null)" || tag=""
  fi
  local commit status
  if ! version_key "$tag" >/dev/null ||
    ! commit="$(git -C "$SRC_DIR" rev-parse --verify "refs/tags/$tag^{commit}")" ||
    [[ "$commit" != "$(git -C "$SRC_DIR" rev-parse HEAD)" ]] ||
    ! status="$(git -C "$SRC_DIR" status --porcelain --untracked-files=no)" || [[ -n "$status" ]]; then
    echo "No matching clean release checkout. Install Go and make to build these sources."
    return 1
  fi
  base="${REPO_URL%.git}/releases/download/$tag"
  if ! curl -fsSL "$base/SHA256SUMS" -o "$SRC_DIR/.SHA256SUMS"; then
    echo "release $tag has no prebuilt binaries; build it from source (Go 1.21+ and make)"
    return 1
  fi
  for b in "$APP_ID" "$DAEMON_ID"; do
    curl -fsSL "$base/$b-linux-$arch" -o "$SRC_DIR/$b-linux-$arch" || return 1
  done
  for b in "$APP_ID" "$DAEMON_ID"; do
    (cd "$SRC_DIR" && grep -E "^[[:xdigit:]]{64}  $b-linux-$arch\$" .SHA256SUMS | sha256sum --check --strict) || return 1
  done
  for b in "$APP_ID" "$DAEMON_ID"; do
    mv -f "$SRC_DIR/$b-linux-$arch" "$SRC_DIR/$b" && chmod 755 "$SRC_DIR/$b" || return 1
  done
  rm -f "$SRC_DIR/.SHA256SUMS"
}

installed_bins() {
  local b
  for b in "$APP_ID" "$DAEMON_ID"; do [[ -x "$SRC_DIR/$b" ]] && echo "$b"; done
  return 0
}

install_binaries() {
  local b built target bins=("$APP_ID" "$DAEMON_ID")
  # A dry run built nothing: it shows the steps for both binaries.
  [[ "$DRY_RUN" == 1 ]] || mapfile -t bins < <(installed_bins)
  [[ ${#bins[@]} == 2 ]] || die "The build must produce both $APP_ID and $DAEMON_ID in $SRC_DIR."
  if [[ "$DRY_RUN" == 0 ]]; then
    mkdir -p "$BIN_DIR" 2>/dev/null || true
  elif [[ ! -d "$BIN_DIR" ]]; then
    dry_line mkdir -p "$BIN_DIR"
  fi
  for b in "${bins[@]}"; do
    built="$SRC_DIR/$b" target="$BIN_DIR/$b"
    if [[ -e "$target" && "$(readlink -f "$target")" == "$(readlink -f "$built")" ]]; then
      continue
    elif [[ -w "$BIN_DIR" || ("$DRY_RUN" == 1 && ! -e "$BIN_DIR") ]]; then
      would install -m 755 "$built" "$target.new" && would mv -f "$target.new" "$target"
    else
      need_sudo
      would sudo install -D -m 755 "$built" "$target"
    fi
  done
  done_or_would "Installed ${bins[*]} to $BIN_DIR" "install ${bins[*]} to $BIN_DIR"
  # Tell the binary where its QML sources are (see backend/pkg/paths).
  write_file "$DATA_DIR/shell_repo" "$SRC_DIR"$'\n'
  if [[ "$LINK_BINS" == 1 ]]; then
    need_sudo
    for b in "${bins[@]}"; do would sudo ln -sf "$BIN_DIR/$b" "$SYS_BIN/$b"; done
    done_or_would "Linked them into $SYS_BIN (the compositor's autostart uses the session PATH)" \
      "link them into $SYS_BIN (the compositor's autostart uses the session PATH)"
  fi
  logged "$BIN_DIR/$APP_ID" version || die "The installed $APP_ID does not run." "See $LOG_FILE"
}

# The setup wizard installs apps through pkexec and $SYS_HELPER: a
# root-owned copy, so code running as the user cannot swap what runs as root.
# helper_stale: the helper is missing or differs from the installed binary
# (asked before the build too, so sudo is requested up front).
helper_stale() { [[ ! -x "$SYS_HELPER" ]] || ! same_file "$BIN_DIR/$APP_ID" "$SYS_HELPER"; }

# same_file A B: equal contents (cmp is in diffutils, which a minimal system
# may not have; sha256sum is coreutils).
same_file() {
  if has_cmd cmp; then
    cmp -s "$1" "$2"
  else
    local a b
    a="$(sha256sum <"$1" 2>/dev/null)" && b="$(sha256sum <"$2" 2>/dev/null)" && [[ "$a" == "$b" ]]
  fi
}

# helper_sudo: sudo up front for the helper, with the other gates, so no
# password prompt waits after the build. A refusal is only a warning.
helper_sudo() {
  helper_stale || return 0
  try_sudo || warn "Without sudo the system helper for the setup wizard's app installs is skipped."
  return 0
}

install_sys_helper() {
  local bin="$BIN_DIR/$APP_ID" fix
  [[ -x "$bin" || "$DRY_RUN" == 1 ]] || return 0
  helper_stale || return 0
  fix="sudo install -D -o root -g root -m 0755 $bin $SYS_HELPER"
  if ! try_sudo; then
    warn "sudo cannot run here; the setup wizard cannot install apps until: $fix"
    FAILED+=("system helper")
    return 0
  fi
  run_optional "system helper" "System helper for installing apps from the setup wizard (root-owned copy)" "Retry later: $fix" \
    sudo install -D -o root -g root -m 0755 "$bin" "$SYS_HELPER"
}

# Previous Ambxst installs left Axenide's axctl next to it; yozd replaces it.
# Removed only once yozd is installed, and only a binary that identifies
# itself as axctl (its --version, or the Go build info).
OLD_DAEMON="axctl"
old_daemon_paths() {
  local p v
  for p in "$SYS_BIN/$OLD_DAEMON" "$HOME/.local/bin/$OLD_DAEMON"; do
    [[ -f "$p" ]] || continue
    # A dry run runs nothing foreign: only the Go build info is read.
    v="$(go version -m "$p" 2>/dev/null || true)"
    [[ "$DRY_RUN" == 1 ]] || v+=" $("$p" --version 2>&1 || true)"
    [[ "${v,,}" == *"$OLD_DAEMON"* ]] && echo "$p"
  done
  return 0
}

remove_old_daemon() {
  [[ -x "$BIN_DIR/$DAEMON_ID" || "$DRY_RUN" == 1 ]] || return 0
  local p
  while read -r p; do
    [[ -n "$p" ]] || continue
    if [[ -w "$(dirname "$p")" ]]; then
      would rm -f "$p"
    else
      need_sudo
      would sudo rm -f "$p"
    fi
    done_or_would "Removed the old $OLD_DAEMON ($p); $DAEMON_ID replaces it" "remove the old $OLD_DAEMON ($p); $DAEMON_ID replaces it"
  done < <(old_daemon_paths)
}

# === Compositor setup ===
legacy_hypr_block() {
  grep -qs "/.local/share/$LEGACY_ID/" "$HOME/.config/hypr/hyprland.lua" "$HOME/.config/hypr/hyprland.conf"
}

# The choice is recorded for '$APP_ID doctor' and the shell, then the
# compositor's config gets the $DISPLAY_NAME block.
compositor_setup() {
  local name
  name="$(comp_name "$COMPOSITOR")"
  if [[ "$COMP_CONFIG" == 0 ]]; then write_file "$DATA_DIR/compositor" "$COMPOSITOR"$'\n'; return; fi
  # A config that still loads the legacy shell is switched by the binary's
  # first start, once the new generated config exists (backend/pkg/migrate).
  if [[ "$COMPOSITOR" == hyprland ]] && legacy_hypr_block; then
    info "Your Hyprland config loads ${LEGACY_ID^}; the first start of '$APP_ID' switches it over (.pre-$APP_ID backups)."
    write_file "$DATA_DIR/compositor" "$COMPOSITOR"$'\n'
    LEGACY_PENDING=1
    return 0
  fi
  logged "$BIN_DIR/$APP_ID" install "$COMPOSITOR" || die "'$APP_ID install $COMPOSITOR' failed." "See $LOG_FILE"
  write_file "$DATA_DIR/compositor" "$COMPOSITOR"$'\n'
  if [[ "$COMPOSITOR" == hyprland ]]; then
    # Releases predating the CLI bootstrap need startup files on first login.
    if [[ -n "$RELEASE_TAG" && ! -e "$DATA_DIR/hyprland.lua" && ! -e "$DATA_DIR/hyprland.conf" ]]; then
      local bin="$BIN_DIR/$APP_ID" text
      [[ "$bin" =~ ^/[A-Za-z0-9_@%+=:,./-]+$ ]] || die "This release needs a simple absolute --bin-dir."
      printf -v text 'hl.on("hyprland.start", function() hl.exec_cmd("%s") end)\n' "$bin"
      write_file "$DATA_DIR/hyprland.lua" "$text"
      write_file "$DATA_DIR/hyprland.conf" "exec-once = $bin"$'\n'
    fi
    run_optional "polkit fallback" "Fallback polkit agent line" "Add 'exec-once = $BIN_DIR/$APP_ID $POLKIT_FALLBACK' to your Hyprland config yourself." polkit_autostart
  fi
  done_or_would "$name config: $(tilde "$(comp_config "$COMPOSITOR")")" "add the $DISPLAY_NAME block to the $name config: $(tilde "$(comp_config "$COMPOSITOR")")"
}

# fresh_terminal: whether this run sets the terminal up. Only a first
# install: settings of an earlier one (or of ${LEGACY_ID^}, which the first
# start copies over) are the user's.
fresh_terminal() {
  local conf="${XDG_CONFIG_HOME:-$HOME/.config}"
  [[ "$WITH_FISH" == 1 && "$MINIMAL" == 0 && "$INSTALL_DEPS" == 1 && "$PREV_INSTALL" == 0 ]] &&
    [[ ! -e "$conf/$APP_ID/config/general.json" && ! -e "$conf/$APP_ID/config/terminal.json" && ! -e "$conf/$LEGACY_ID" ]]
}

# login_shell_name: the base name of the user's login shell.
login_shell_name() {
  local entry
  entry="$(getent passwd "$(id -un)" 2>/dev/null || true)"
  entry="${entry##*:}"
  echo "${entry##*/}"
}

# kitty opens fish with the themed prompt and the fastfetch greeting. Only
# our own settings are written: the login shell and the rc files stay (the
# greeting runs in fish alone until it is switched on in Settings).
terminal_setup() {
  [[ "$FRESH_TERMINAL" == 1 ]] || return 0
  if [[ "$DRY_RUN" == 0 ]] && ! has_cmd fish; then
    warn "fish is not installed; the terminal keeps your login shell."
    return 0
  fi
  local look=sakura set=() kv
  compgen -G "${XDG_CONFIG_HOME:-$HOME/.config}/fastfetch/config.*" >/dev/null && look=own
  # A shell the user chose (zsh ...) stays in kitty as well.
  case "$(login_shell_name)" in bash | sh | "") set+=("shell fish") ;; esac
  set+=("fastfetchPreset $look" "greeting fastfetch" "enabled true")
  for kv in "${set[@]}"; do
    logged "$BIN_DIR/$APP_ID" config set "terminal.${kv% *}" "${kv#* }" || {
      warn "Could not set up the terminal; pick a prompt later in Settings > Terminal."
      return 0
    }
  done
  done_or_would "Terminal: fish prompt and greeting in kitty" "set up the fish prompt and greeting in kitty"
}

# --exclusive: $DISPLAY_NAME takes over the whole Hyprland config. Older
# (prebuilt release) binaries do not know the flag; then it is skipped with
# a note. The probe `install --exclusive --help` only prints help on a
# binary that knows it and is an unknown target (no side effect) on one
# that does not. -y: the user already confirmed the plan here, and the
# command runs without a terminal to answer on.
exclusive_setup() {
  [[ "$EXCLUSIVE" == 1 && "$COMP_CONFIG" == 1 ]] || return 0
  if [[ "$LEGACY_PENDING" == 1 ]]; then
    warn "--exclusive skipped: the ${LEGACY_ID^} block is switched over first; re-run '$APP_ID install hyprland --exclusive' after the first start."
    return 0
  fi
  if [[ "$COMPOSITOR" != hyprland ]]; then
    warn "--exclusive is for Hyprland only; skipped for $(comp_name "$COMPOSITOR")."
    return 0
  fi
  local help="install hyprland --exclusive"
  # A dry run has no new binary to ask; the one it would build knows it.
  [[ "$DRY_RUN" == 1 ]] || help="$("$BIN_DIR/$APP_ID" install --exclusive --help 2>/dev/null || true)"
  if [[ "$help" != *"install hyprland --exclusive"* ]]; then
    warn "This $APP_ID build cannot manage the whole Hyprland config yet; --exclusive skipped."
    return 0
  fi
  run_optional "exclusive" "Handing the Hyprland config to $DISPLAY_NAME" "Retry later: $APP_ID install hyprland --exclusive" \
    "$BIN_DIR/$APP_ID" install hyprland --exclusive -y
}

hypr_entry() {
  local dir="${XDG_CONFIG_HOME:-$HOME/.config}/hypr"
  if [[ -f "$dir/hyprland.lua" || ! -f "$dir/hyprland.conf" ]]; then echo hyprland.lua; else echo hyprland.conf; fi
}

# The shell registers its own polkit agent; whichever agent starts first
# wins, so the user's config starts the external one (hyprpolkitagent, the
# fallback: plain Hyprland sessions never reach graphical-session.target)
# through '$APP_ID polkit-fallback', which starts it only while the shell's
# agent is off or unavailable. Absolute path, like the bootstrap: a fresh
# session's PATH may lack $BIN_DIR. Added once, only when no polkit agent is
# configured there yet; an older line of ours (systemctl --user start
# hyprpolkitagent) is rewritten by the binary ('$APP_ID install hyprland',
# run just before, and every start of the shell). The line ends in "<comment> $APP_ID: polkit" so
# '$APP_ID goodbye' removes exactly that line (backend/cmd/yozakura: the
# same text as polkitEntryLine).
# Written whether or not an external agent is installed: the verb looks for
# one at every login (compositor.PolkitCommand: more places than this
# script could check, the polkit-agent package may be skipped now and
# installed later) and, finding none, only logs a line and exits; it never
# starts anything next to the shell's registered agent.
polkit_autostart() {
  local entry cmd bin="$BIN_DIR/$APP_ID" q="'\\''" marker="$APP_ID: polkit"
  entry="${XDG_CONFIG_HOME:-$HOME/.config}/hypr/$(hypr_entry)"
  grep -qsi polkit "$entry" && return 0
  # One sh word for the launcher path, quoted only when sh would split or
  # expand it (the binary's compositor.ShellWord writes the same text).
  if [[ "$bin" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
    cmd="$bin $POLKIT_FALLBACK"
  else
    cmd="'${bin//\'/$q}' $POLKIT_FALLBACK"
  fi
  if [[ "$entry" == *.lua ]]; then
    # a Lua string: \ and " escaped
    cmd="${cmd//\\/\\\\}"
    cmd="${cmd//\"/\\\"}"
    printf '\nhl.on("hyprland.start", function() hl.exec_cmd("%s") end) -- %s\n' "$cmd" "$marker" >>"$entry"
  else
    # hyprlang: # starts a comment unless doubled
    printf '\nexec-once = %s # %s\n' "${cmd//#/##}" "$marker" >>"$entry"
  fi
}

legacy_notes() {
  local legacy_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/$LEGACY_ID"
  [[ -d "$legacy_cfg" ]] || has_cmd "$LEGACY_ID" || return 0
  info "${LEGACY_ID^} found: its settings, presets and data are copied (never moved) on the first start."
  if pgrep -x "$LEGACY_ID" >/dev/null 2>&1; then
    warn "${LEGACY_ID^} is running: quit it ('$LEGACY_ID quit') before starting $DISPLAY_NAME."
  fi
  return 0
}

# CUDA_PATH (set by the cuda package's profile) narrows the search to it.
has_nvcc() {
  local d
  has_cmd nvcc && return 0
  for d in ${CUDA_PATH:-/opt/cuda /usr/local/cuda}; do [[ -x "$d/bin/nvcc" ]] && return 0; done
  return 1
}

# voice_backend: the whisper.cpp build for this GPU. CUDA (the script's own
# default) needs NVIDIA plus the toolkit, Vulkan an AMD or Intel GPU and a
# voice_setup.sh that knows --vulkan; everything else builds for the CPU.
voice_backend() {
  local gpu="${GPU,,}"
  if [[ "$gpu" == *nvidia* ]] && has_nvcc; then
    echo cuda
  elif [[ "$gpu" == *amd* || "$gpu" == *intel* ]] && grep -qs -- '--vulkan)' "$SRC_DIR/scripts/voice_setup.sh"; then
    echo vulkan
  else
    echo cpu
  fi
}

optional_features() {
  local scripts="$SRC_DIR/scripts" voice=() depth=()
  if [[ "$WITH_DEPTH" == 1 ]]; then
    # NVIDIA: onnxruntime with pip-packaged CUDA (only the driver needed).
    [[ "${GPU,,}" == *nvidia* ]] && depth=(--gpu)
    run_optional "depth" "Depth clock (venv + model)" "Retry later: $scripts/depth_setup.sh ${depth[*]}" bash "$scripts/depth_setup.sh" "${depth[@]}"
  fi
  if [[ "$WITH_VOICE" == 1 ]]; then
    case "$(voice_backend)" in
    vulkan) voice=(--vulkan) ;;
    cpu) voice=(--cpu) ;;
    esac
    run_optional "voice" "Voice input (building whisper.cpp, downloading the model)" "Retry later: $scripts/voice_setup.sh ${voice[*]}" bash "$scripts/voice_setup.sh" "${voice[@]}"
  fi
  if [[ "$WITH_SDDM" == 1 ]]; then
    # A dry run installed no packages; the real one would have added sddm.
    if has_cmd sddm || [[ "$DRY_RUN" == 1 ]]; then
      need_sudo
      run_optional "sddm theme" "SDDM theme" "Retry later: sudo $scripts/install-sddm-theme.sh \$USER" sudo bash "$scripts/install-sddm-theme.sh" "$(id -un)"
    else
      warn "SDDM is not installed; skipped the login theme."
      FAILED+=("sddm theme")
    fi
  fi
  return 0
}

run_doctor() {
  step "Checking the result"
  local args=() features=()
  [[ "$WITH_TOOLS" == 1 ]] && features+=(tools)
  [[ "$WITH_VOICE" == 1 ]] && features+=(voice)
  [[ "$WITH_DEPTH" == 1 ]] && features+=(depth)
  [[ "$WITH_SDDM" == 1 ]] && features+=(sddm)
  [[ ${#features[@]} -gt 0 ]] && args=(--with "$(
    IFS=,
    echo "${features[*]}"
  )")
  if [[ -z "$RELEASE_TAG" || -f "$SRC_DIR/backend/cmd/$APP_ID/doctor_runtime.go" ]]; then
    [[ "$COMP_CONFIG" == 0 || "$LEGACY_PENDING" == 1 ]] && args+=(--no-config)
    [[ "$MINIMAL" == 1 ]] && args+=(--minimal)
    [[ "$USE_AUR" == 0 ]] && args+=(--no-aur)
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    dry_line "$BIN_DIR/$APP_ID" doctor "${args[@]}"
    return 0
  fi
  local out
  out="$("$BIN_DIR/$APP_ID" doctor "${args[@]}" 2>&1)" || DOCTOR_FAILED=1
  log "$out"
  [[ -z "$out" ]] || printf '%s\n' "$out" | sed 's/^/  /' >&2
}

# login_failed: the login screen this run set up (SDDM, or the one chosen
# in the menu) could not be enabled.
login_failed() {
  local s
  for s in sddm ${DM_ENABLE:+"$DM_ENABLE"}; do
    [[ " ${SERVICES[*]} " == *" $s "* ]] && failed "$s" && return 0
  done
  return 1
}

# needs_attention: a required component is missing or the login screen
# could not be set up; the install exits with status 2.
needs_attention() { [[ "$DOCTOR_FAILED" == 1 ]] || login_failed; }

# done_header: the blossom beside "Yozakura <version> is installed", or
# what is wrong when something failed (NEEDS ATTENTION lists it).
done_header() {
  local ver i rows flower right=() name line art=("${ART_FLOWER[@]}") tag="the blossoms are out"
  ver="$(head -n1 "$SRC_DIR/version" 2>/dev/null || true)"
  line="$DISPLAY_NAME ${ver:+$ver }is installed"
  if needs_attention; then
    line="$line, but needs attention" tag="see NEEDS ATTENTION below"
  elif [[ ${#FAILED[@]} -gt 0 ]]; then
    line="$line; an optional part failed" tag="see NEEDS ATTENTION below"
  fi
  [[ "$DRY_RUN" == 1 ]] && line="$DISPLAY_NAME ${ver:+$ver }would be installed"
  echo >&2
  if [[ "$UI_UTF8" == 0 ]]; then
    printf '  %s%s %s%s\n\n' "$C_PINK$C_BOLD" "$G_STEP" "$line" "$C_OFF" >&2
    return
  fi
  ((UI_COLS < 80)) && art=("${ART_FLOWER_SMALL[@]}")
  rows=${#art[@]}
  ui_paint "$DISPLAY_NAME" 0 0 "${#DISPLAY_NAME}" 1 && name="$C_BOLD$UI_OUT"
  right[rows / 2 - 2]="$name ${C_BOLD}${line#"$DISPLAY_NAME "}$C_OFF"
  art_brush "${#line}" "$((UI_COLS - ${#art[0]} - 5 - ${#line}))" && right[rows / 2 - 1]="$UI_OUT"
  ui_paint "$ART_KANJI" 0 0 4 1 && right[rows / 2 + 1]="$C_BOLD$UI_OUT  $C_DIM$tag$C_OFF"
  for ((i = 0; i < rows; i++)); do
    ui_paint "${art[i]}" 0 "$i" "${#art[0]}" "$rows" && flower="$UI_OUT"
    printf '  %s   %s\n' "$flower" "${right[i]:-}" >&2
  done
  echo >&2
}

# failed NAME: whether NAME is among this run's failures (FAILED).
failed() {
  local f
  for f in "${FAILED[@]}"; do [[ "$f" == "$1" ]] && return 0; done
  return 1
}

# numbered N TEXT: one line of the next steps.
numbered() { ui_box_row "$(printf '%s%s%s  %s' "$C_PINK$C_BOLD" "$1" "$C_OFF" "$2")" $((${#1} + 2)); }
command_row() { ui_box_row "$(printf '%s%-18s%s %s%s%s' "$C_PINK" "$1" "$C_OFF" "$C_DIM" "$2" "$C_OFF")"; }

# in_session: whether this terminal runs inside the chosen compositor.
in_session() {
  case "$COMPOSITOR" in
  hyprland) [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] ;;
  niri) [[ -n "${NIRI_SOCKET:-}" ]] ;;
  *)
    local desktop="${XDG_CURRENT_DESKTOP:-}"
    [[ "${desktop,,}" == *"$COMPOSITOR"* ]]
    ;;
  esac
}

# console_cmd: how to start the compositor from a text console.
console_cmd() {
  case "$COMPOSITOR" in
  hyprland) echo "start-hyprland" ;;
  niri) echo "niri-session" ;;
  *) echo "mango" ;;
  esac
}

next_steps() {
  local name f
  name="${C_PINK}$(comp_name "$COMPOSITOR")${C_OFF}"
  done_header
  ui_box_top "Next steps"
  ui_box_row ""
  if [[ "$DOCTOR_FAILED" == 1 ]]; then
    numbered 1 "Resolve the checks below before logging into $name."
  elif in_session; then
    numbered 1 "You are in $name already: run $C_PINK$APP_ID$C_OFF now."
    numbered 2 "From the next login on it starts with $name."
  elif [[ "$DM_STATE" != enabled ]] && login_ready; then
    numbered 1 "Reboot and pick $name on the new login screen."
    numbered 2 "The setup wizard greets you there. Super opens the launcher."
  elif [[ "$DM_STATE" == enabled ]]; then
    numbered 1 "Log out (or reboot) and pick $name on the login screen."
    numbered 2 "The setup wizard greets you there. Super opens the launcher."
  elif [[ "$DM_STATE" == unknown || "$DM_STATE" == managed ]]; then
    numbered 1 "Reboot; if $DM shows a login screen, pick $name there."
    numbered 2 "Otherwise log in on a console and run ${C_PINK}$(console_cmd)${C_OFF}."
    numbered 3 "The setup wizard greets you there. Super opens the launcher."
  else
    numbered 1 "Log in on a text console (after a reboot, or Ctrl+Alt+F2 now)."
    numbered 2 "Run ${C_PINK}$(console_cmd)${C_OFF} there to start $name."
    numbered 3 "The setup wizard greets you there. Super opens the launcher."
    [[ -n "$DM" ]] && numbered "$G_INFO" "$DM is installed but not enabled; for a login screen: sudo $(dm_enable "$(dm_unit "$DM")")"
  fi
  [[ "$ADD_INPUT_GROUP" == 1 ]] && numbered "$G_INFO" "Log in again for the input group (Super-alone binds)."
  if [[ ${#FAILED[@]} -gt 0 || "$DOCTOR_FAILED" == 1 ]]; then
    ui_box_head "NEEDS ATTENTION"
    [[ "$DOCTOR_FAILED" == 1 ]] && ui_box_row "$C_YELLOW$G_WARN$C_OFF required components are missing (the check above; $APP_ID doctor)"
    for f in "${FAILED[@]}"; do
      ui_box_row "$C_YELLOW$G_WARN$C_OFF $f: failed (see log)"
    done
  fi
  ui_box_head "COMMANDS"
  command_row "$APP_ID doctor" "check the install"
  command_row "$APP_ID update" "pull, rebuild and reinstall"
  command_row "$APP_ID goodbye" "uninstall"
  ui_box_head "LATER"
  command_row "apps, voice, more" "the setup wizard ($APP_ID onboarding)"
  [[ "$DRY_RUN" == 1 ]] || command_row "install log" "$(tilde "$LOG_FILE")"
  ui_box_row ""
  ui_box_bottom
  echo >&2
}

# offer_reboot: the first login after a reboot lands in the setup wizard.
# Asked only on a first install with a terminal; --yes means no (unless
# --reboot), and the default is yes when this run set up the login screen.
offer_reboot() {
  local default=n
  [[ "$REBOOT" == 0 || -z "$TTY" ]] && return 0
  if needs_attention; then warn "Resolve the required checks before rebooting."; return 0; fi
  if [[ "$REBOOT" != 1 ]]; then
    [[ "$PREV_INSTALL" == 1 || "$ASSUME_YES" == 1 ]] && return 0
    in_session && return 0
    [[ "$DM_STATE" != enabled ]] && login_ready && ! needs_attention && default=y
    ask "Reboot now to start $DISPLAY_NAME?" "$default" || return 0
  fi
  [[ "$DRY_RUN" == 1 ]] || info "Rebooting..."
  would systemctl reboot || warn "Could not reboot; reboot yourself to start $DISPLAY_NAME."
}

finish() {
  run_doctor
  next_steps
  offer_reboot
  dry_end
}

# === NixOS ===
nixos_flow() {
  show_nixos_plan() {
    echo >&2
    ui_box_top "The plan"
    ui_box_row ""
    ui_box_kv "NixOS" "add $FLAKE_URI to your nix profile (every dependency is in the flake package)"
    ui_box_head "SYSTEM-WIDE"
    ui_box_row "${C_DIM}For Hyprland itself, portals and the login session, use the NixOS module:$C_OFF"
    ui_box_row "  inputs.$APP_ID.url = \"$FLAKE_URI\";"
    ui_box_row "  ${C_DIM}# in your nixosSystem modules (enables Hyprland, portals, polkit, pipewire):$C_OFF"
    ui_box_row "  $APP_ID.nixosModules.default"
    ui_box_row ""
    ui_box_bottom
    echo >&2
  }
  show_nixos_plan
  confirm_plan
  local name
  # The entry name comes from the flake URL; find it by its store path.
  name="$(nix profile list 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' |
    awk -v id="$APP_ID-" '/^Name:/ {n = $2} /^Store paths:/ && tolower($0) ~ id {print n; exit}')"
  if [[ -n "$name" ]]; then
    run "Updating the nix profile entry '$name'" "" nix profile upgrade "$name" --refresh --impure
  else
    run "Adding $FLAKE_URI to your nix profile" "" bash -c "nix profile add '$FLAKE_URI' --impure || nix profile install '$FLAKE_URI' --impure"
  fi
  printf '\n  Next: %s install hyprland, then log into Hyprland (programs.hyprland.enable = true).\n\n' "$APP_ID" >&2
  dry_end
}

main() {
  parse_args "$@"
  if [[ "$EUID" -eq 0 ]]; then
    detect_system
    die_without_user "Run this as your user, not root."
  fi
  resolve_channel
  if [[ "$DRY_RUN" == 0 ]]; then
    mkdir -p "$LOG_DIR"
    [[ ! -f "$LOG_FILE" ]] || mv -f "$LOG_FILE" "$LOG_FILE.previous"
    printf '# %s installer, %s\n' "$DISPLAY_NAME" "$(date)" >"$LOG_FILE"
  fi
  detect_tty
  detect_system

  if [[ "$UPDATE_ONLY" == 1 ]]; then
    [[ "$DRY_RUN" == 1 ]] && dry_banner "an update walk-through: commands are shown, nothing runs"
    step "Updating $DISPLAY_NAME"
    LINK_BINS=0
    [[ "$BIN_DIR" != "$SYS_BIN" && -e "$SYS_BIN/$APP_ID" && "$(readlink -f "$SYS_BIN/$APP_ID")" != "$(readlink -f "$BIN_DIR/$APP_ID")" ]] && LINK_BINS=1
    helper_sudo
    sync_repo
    build_backend
    install_binaries
    install_sys_helper
    remove_old_daemon
    done_or_would "Updated. Run '$APP_ID reload' to restart the shell." "be updated; then '$APP_ID reload' restarts the shell"
    dry_end
    return
  fi

  banner
  [[ "$DRY_RUN" == 1 ]] && dry_banner "a walk-through: each step shows what it would run; nothing is changed"
  if [[ "$DISTRO" == nixos ]]; then
    nixos_flow
    return
  fi

  # The only questions before the plan: the compositor, and SDDM when
  # there is no login manager on a real (systemd) system.
  choose_compositor
  choose_login
  WITH_VOICE="${WITH_VOICE:-0}" WITH_DEPTH="${WITH_DEPTH:-0}"
  [[ "$INSTALL_DEPS" == 1 ]] && load_deps
  fresh_terminal && FRESH_TERMINAL=1
  make_plan
  show_plan
  confirm_plan

  if [[ -e "$SRC_DIR" && "$REPO_ACTION" == clone ]]; then
    die "$SRC_DIR exists but is not a git checkout." "Move it away or pass --dir."
  fi
  if [[ "$INSTALL_DEPS" == 1 ]]; then
    step "Packages"
    [[ ${#PKGS[@]} -gt 0 || ${#TOOL_PKGS[@]} -gt 0 || -n "$AUR_HELPER" || ${#UNAVAILABLE[@]} -gt 0 || ${#SRC_BUILDS[@]} -gt 0 || "$FORCE" == 1 ||
      " fedora suse debian " == *" $DISTRO "* ]] && need_sudo
    check_resources
    if [[ "$DRY_RUN" == 0 && ! -e "$SRC_DIR" ]] && has_cmd git && has_cmd timeout; then
      GIT_TERMINAL_PROMPT=0 timeout 25 git ls-remote --exit-code -- "$REPO_URL" HEAD >>"$LOG_FILE" 2>&1 ||
        die "Cannot reach the source repository." "Check the git URL and connection. See $LOG_FILE."
    fi
    install_packages
    install_flatpaks
  fi
  # A dry run installed nothing: git comes with the packages step.
  if ! has_cmd git; then
    if [[ "$DRY_RUN" == 0 ]]; then
      die "git is not installed." "Install git, or drop --no-deps."
    elif [[ "$INSTALL_DEPS" == 0 ]]; then
      warn "git is not installed; the real install stops here (install git, or drop --no-deps)."
    fi
  fi

  step "$DISPLAY_NAME"
  [[ "$LINK_BINS" == 1 ]] && need_sudo
  helper_sudo
  sync_repo
  if [[ ${#SRC_BUILDS[@]} -gt 0 ]]; then
    step "Building what $DISTRO_NAME does not package"
    build_sources
    step "$DISPLAY_NAME"
  fi
  build_backend
  install_binaries
  save_channel
  install_sys_helper
  remove_old_daemon
  legacy_notes
  compositor_setup
  terminal_setup
  exclusive_setup
  if [[ "$INSTALL_DEPS" == 1 && ( ${#SERVICES[@]} -gt 0 || "$ADD_INPUT_GROUP" == 1 ) ]]; then
    step "System"
    need_sudo
    configure_system
  fi
  if [[ "$WITH_VOICE$WITH_DEPTH$WITH_SDDM" == *1* ]]; then
    step "Optional features"
    optional_features
  fi
  finish
  # Exit status 2: installed, but a required component is missing or the
  # login screen could not be set up (needs_attention).
  if needs_attention; then exit 2; fi
}

main "$@"
