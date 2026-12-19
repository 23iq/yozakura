<p align="center">
  <img src="./assets/yozakura/yozakura-logo-color.svg" alt="Yozakura" width="460" />
</p>

<p align="center">
  <b>夜桜 · Night-sakura desktop shell for Hyprland</b><br>
  <sub>Quickshell UI · Go daemon · presets for everything</sub>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-d4709a?style=for-the-badge&labelColor=0b0a0c" alt="AGPL-3.0"></a>
  <img src="https://img.shields.io/badge/Hyprland-%E2%89%A50.56-f4a7c0?style=for-the-badge&labelColor=0b0a0c" alt="Hyprland">
  <img src="https://img.shields.io/badge/Quickshell-Qt%206-f4a7c0?style=for-the-badge&labelColor=0b0a0c" alt="Quickshell">
</p>

---

Yozakura is a Wayland desktop shell for Hyprland: bar, dynamic-island notch,
dock, launcher, dashboard, lockscreen, notifications and desktop widgets, all
driven by one reactive configuration and switchable as a whole through
**presets**. Everything is a setting: every feature can be turned off, every
look can be saved, mixed and shared as a preset, and nothing needs code to
change.

Under the hood a single `yozakura` binary is the daemon: it serves the UI over
IPC, supervises Quickshell and `yozd` (its own compositor daemon: one API over
Hyprland, niri and MangoWC) and writes the compositor config. The same
settings are reachable from the settings window, the CLI and an MCP server,
so AI agents can drive the desktop too.

> [!NOTE]
> Screenshots are coming soon. Until then, the best way to see it is to try it:
> [install](#install) it and flip through the presets with `yozakura preset -l`.

## Features

**Look and layout**
- Presets that switch the whole desktop at once: bar layout, theme, compositor
  appearance, wallpaper. Signature presets, each with its own layout and
  character: *Yozakura Night* (islands), *Neon Tokyo* (dense pro bar), *Sumi-e*
  (notch only), *Kōyō* (bottom taskbar), *Glacier* (menubar + dock), *Kaze*
  (vertical rail), *Shōji* (corner tabs), *Metro* (two bars), *CRT*
  (statusline) and *Yozakura Default*; and four without the island:
  *Kotoba* (the bar as one sentence, paper-strip notifications), *Hanami*
  (light, a sakura branch for workspaces, sun shadows and weather), *Emaki*
  (a panorama wallpaper that scrolls with the workspaces) and *Device*
  (a hardware instrument with a segment clock and a gauge OSD). Their fonts ship with the shell
  (`assets/fonts/ui`, OFL).
- Each built-in preset is a set of three parts (a layout, a style and a
  palette, in `assets/presets/`) that can be swapped one at a time.
- One visual language across every screen, chosen by the style: *ink*
  (hairlines), *glass* (frosted cards) or *tiles* (solid tiles), all drawn by a
  shared UI kit.
- Preset studio: save your own, mix parts of several (layout from one, colors
  from another), try one on before applying, import and export.
- Bar layouts with islands, a slide-out drawer and a compact mode; per-preset
  layouts.
- Dynamic island notch with a panel registry, live activities next to it
  (media, recording, timers, privacy), hover expansion and a cava audio
  visualizer.
- Desktop depth clock that sits *behind* the subject of the wallpaper, also on
  video wallpapers (per-frame mattes, optional GPU), with several clock styles
  and kanji/roman/arabic workspace numerals.
- Shader wallpaper transitions and a crossfaded palette change.
- Lossless compositor appearance: gradients, shadows and blur extras are
  applied exactly as configured on Hyprland.
- Black-glass lockscreen and a matching SDDM login theme, synced to the current
  wallpaper and palette.

**App theming from the wallpaper palette** (Material You via matugen)
- GTK, Qt (qt5ct/qt6ct), kitty, Neovim (base16 palette), starship/fastfetch via
  the terminal palette, Papirus folder colours.
- A fastfetch greeting in new terminals (fish, bash and zsh): a few looks, the
  distribution's logo, the sakura or one of your own (text, or a picture in
  kitty), coloured from the palette; Settings > Terminal or
  `yozakura term greeting`.
- Discord clients (Vesktop, Equibop, Equicord, Vencord), Spotify (spicetify),
  Telegram, Firefox (userChrome/userContent).

**Tools**
- Launcher with apps, clipboard history (encrypted), emoji, notes, tmux
  sessions and wallpapers.
- AI center: chat with several providers, quick-ask in the notch, selection
  and screen-region actions, CLI agent sessions (Claude Code, Codex,
  OpenCode), and a built-in MCP server (`yozakura mcp`) that lets agents drive
  the desktop.
- Local voice input: push-to-talk dictation and voice-to-AI with whisper.cpp.
- Transfers (downloads, copies, updates), screenshots, screen recording,
  colour picker, OCR, QR/barcode scanner, mirror, weather, calendar, system
  monitor, power profiles, game mode, night light, caffeine.
- Special workspaces (scratchpads) with their own keys, icons and apps: opening
  one starts its apps if they are not running yet ([docs](docs/special-workspaces.md)).
- Schema-driven settings window with search, a first-run wizard, a keybind
  editor with conflict detection and a cheatsheet (`Super + /`), multi-monitor,
  mods with native settings integration ([docs/mods](docs/mods/README.md)).

**Default keys** (all editable in Settings > Input & Keybinds)

| Key | Action | Key | Action |
| --- | --- | --- | --- |
| `Super` | Launcher | `Super + Q` | Close window |
| `Super + T` | Terminal | `Super + D` | Dashboard |
| `Super + A` | AI assistant | `Super + Tab` | Overview |
| `Super + V` | Clipboard | `Super + /` | Keybind cheatsheet |
| `Super + Shift + S` | Screenshot | `Super + L` | Lock |
| `Super + M` (hold) | Talk to AI | `Super + Shift + M` (hold) | Dictation |
| `Super + 1…0` | Workspaces | `Super + Shift + C` | Settings |

## Install

Start from a booted system with working networking, graphics drivers, Bash,
curl and a regular account with sudo access. Run this as that user.

```bash
curl -fsSL https://raw.githubusercontent.com/23iq/yozakura/main/install.sh | bash
```

On a **root-only Arch install**, boot into the installed system first.
An optional [account preparation script](scripts/prepare-arch.sh) is available.
Download it as a file, inspect it, then run `bash prepare-arch.sh` as root
on a terminal. It confirms the account by name, upgrades Arch, installs
sudo and curl, and grants that account full sudo access with a password.
Log in as that user before running the installer above.

The default install includes the shell, one compositor and desktop services.
It asks which compositor you want (Hyprland, niri or Mango; `--compositor
NAME` skips the question), shows the whole plan (distro, GPU, login manager,
packages, services, files it touches) and asks once. Then it installs the
packages (Quickshell, matugen, the PipeWire stack, portals, a polkit agent,
NetworkManager, BlueZ, fonts), clones the sources to `~/.local/src/yozakura`,
builds `yozakura` and its compositor daemon `yozd` there (`make build`),
installs both to `~/.local/bin`, adds the Yozakura block to your compositor
config and ends with `yozakura doctor`; it offers a reboot. On the first
login the setup wizard opens by itself: apps, AI, voice, terminal prompt and
the rest are chosen there. Everything the installer runs is logged to
`~/.cache/yozakura/install.log`. If interrupted, rerun the same command.
The previous log is kept as `install.log.previous`. A partial clone stays
outside the destination, and the installer checks installed packages again.
If the destination already contains a non-Git directory, inspect it and
use `--dir` to choose another location.

```bash
curl -fsSL https://raw.githubusercontent.com/23iq/yozakura/main/install.sh | bash -s -- --dry-run   # walk the whole flow, change nothing
curl -fsSL https://raw.githubusercontent.com/23iq/yozakura/main/install.sh | bash -s -- --yes --with-voice
```

| Flag | What it does |
| --- | --- |
| `--with-voice` | Local speech-to-text: builds whisper.cpp (CUDA when available) and downloads the model, ~1 GB (`scripts/voice_setup.sh`) |
| `--with-depth` | Depth clock behind the wallpaper subject: uv venv with rembg plus a model, ~0.7 GB (`scripts/depth_setup.sh`) |
| `--with-sddm` | SDDM with the Yozakura login theme, enabled for the next boot. On by default when no login manager is installed or SDDM is installed but not enabled. Another login manager that is installed but not enabled gets a menu (enable it, SDDM instead, leave it); `--with-sddm` puts SDDM in its place, and `--yes` never enables it. An enabled login manager is left alone |
| `--no-voice` / `--no-depth` / `--no-sddm` | Turn a feature off |
| `-y`, `--yes` | Do not ask; go with the plan (unattended installs) |
| `--dry-run` | Walk the whole install (questions, plan, every step) showing what would run; changes nothing, no sudo |
| `--minimal` | Core runtime, build tools, compositor, terminal and clipboard. No automatic SDDM, NetworkManager or Bluetooth setup |
| `--with-tools` | Install OCR, Gradia, recording, audio tools, khal and tmux separately. An unavailable tool does not block the desktop |
| `--no-deps` | Skip packages and services. The installer still sets up compositor files and tries to install the system helper for Extras |
| `--no-fish` | Skip fish, Starship and fastfetch. By default a first install opens fish in kitty with a themed prompt and a fastfetch greeting; your login shell is not changed, and one other than bash or sh stays in kitty too |
| `--no-aur` | Skip AUR helper setup on Arch. The shell and login screen use bundled Phosphor fonts |
| `--compositor NAME` | `hyprland` (default), `niri` or `mango` (Arch only) |
| `--exclusive` | Hyprland: Yozakura manages the whole Hyprland config (backup first; `yozakura install --restore` undoes it) |
| `--no-compositor-config` (`--no-hyprland`) | Leave the compositor's config files alone |
| `--reboot` / `--no-reboot` | Reboot at the end without asking / do not offer it |
| `--verbose` | Show command output instead of spinners |
| `--dir PATH` / `--bin-dir PATH` / `--branch NAME` | Source checkout, binary location, git branch |

Piped without a terminal (CI, containers) it never waits for input: it goes
with the plan and its defaults. It exits with 0 when everything is in place
(a failed optional feature is listed under NEEDS ATTENTION), 1 when the
install stopped, and 2 when it installed but needs attention: a required
component is missing (`yozakura doctor`) or the login screen could not be
set up. `YOZAKURA_REPO_URL` points it at another git
remote (a fork or a local path). Optional features can also be set up later
with their scripts in `~/.local/src/yozakura/scripts/`.

### Per distribution

The installer checks the selected compositor before installing the desktop.
Use Hyprland 0.56+ (Lua), niri 25.11+ (includes), or MangoWC on Arch.
The runtime checks cover Quickshell 0.3+, Qt 6.8+ and matugen 4+.
Check `backend/pkg/deps/packages.tsv` for the package names and version floors.
The MangoWC generator targets the syntax tested with 0.19.17. It skips
Hyprland-only layout commands. When several bindings handle the same lid
event, the first one wins. The default locks the session on lid close.

- **Arch** uses official repositories and a full pacman upgrade when
  installing packages. Extras uses a working `paru` or `yay`. If both are
  missing, the installer builds the AUR package `yay-bin` as your user
  and installs it with pacman. If the AUR is down, the desktop can still
  start. Rerun the installer to retry, or use `--no-aur`. A missing
  official package never triggers an automatic AUR build.
- **Fedora** uses dnf and enables the third-party
  `lionheartp/Hyprland` COPR for the desktop stack.
- **openSUSE** uses zypper with Tumbleweed package names.
- **Debian and Ubuntu** use apt. The default Debian 13 repositories tested
  had neither compositor. Ubuntu 26.04 offered Hyprland 0.53 and lacked
  niri. On these releases, install a compatible compositor first.
- Starship has no Fedora package: the release binary goes to `/usr/local/bin`.
- Quickshell and matugen can be built or fetched separately where needed.
  For a Quickshell source build, set `CMAKE_BUILD_PARALLEL_LEVEL=1` on
  machines with little memory. Some Extras apps use native apt or zypper
  packages, and others need Flatpak.
- **NixOS**: use the flake. Its NixOS module installs the package and sets
  up the compositor (Hyprland with UWSM; niri and MangoWC as options),
  portals, polkit and its agent, PipeWire, Bluetooth, NetworkManager, UPower,
  groups, DDC/CI, the fonts and, optionally, dictation, the depth clock and
  the SDDM theme:

  ```nix
  # flake.nix
  inputs.yozakura.url = "github:23iq/yozakura";
  # in your nixosSystem modules:
  yozakura.nixosModules.default
  { programs.yozakura.users = [ "you" ]; }
  ```

  Then run `yozakura install hyprland` once. [docs/nixos.md](docs/nixos.md)
  covers every option, updates and Home Manager.
- **Others**: the script builds and installs Yozakura and leaves the packages
  to you; `yozakura doctor` lists what is missing.

The binaries go to `~/.local/bin`; when that is not on your `PATH` the
installer links them into `/usr/local/bin` so Hyprland's `exec-once` finds them.

### Requirements

The complete list, with the package for each distribution, is
[`backend/pkg/deps/packages.tsv`](backend/pkg/deps/packages.tsv); the
installer installs from it and `yozakura doctor` checks it.

| What | Arch packages | Needed for |
| --- | --- | --- |
| Compositor and UI | `hyprland` (≥ 0.56), `quickshell`, Qt 6 (`qt6-base`, `qt6-wayland`, `qt6-declarative`, `qt6-svg`, `qt6-multimedia`, `qt6-imageformats`), `yozd` (built from this repo) | everything |
| Build | `go` (≥ 1.26), `make`, `git` | the binaries |
| Theming | `matugen`, `adw-gtk-theme`, Phosphor icons, Noto (CJK, emoji), bundled fonts in `assets/fonts` | colors, icons, text |
| Desktop integration | `xdg-desktop-portal-hyprland`, `xdg-desktop-portal-gtk`, `hyprpolkitagent`, `xdg-utils` | screen sharing, file pickers, password prompts (`hyprpolkitagent` is the fallback when the shell's own polkit agent is off) |
| Audio and media | `pipewire`, `pipewire-pulse`, `wireplumber`, `playerctl`, `cava`, `ffmpeg`, GStreamer plugins, `gpu-screen-recorder` | media, visualizer, video wallpapers, recording |
| System panels | `networkmanager`, `bluez`, `brightnessctl`, `ddcutil`, `upower`, `power-profiles-daemon` | network, bluetooth, brightness, battery, power |
| Tools | `wl-clipboard`, `wtype`, `grim`, `slurp`, `jq`, `python`, `glib2`, `libnotify`, `tesseract`, `fd`, `plocate`, `zenity`, `imagemagick`, `kitty`, `fish`, `starship`, `fastfetch`, `tmux` | clipboard, typing, screenshots, OCR, search, dialogs, terminal |
| Optional | `cmake` (voice), `uv` (depth clock), `sddm` (login theme) | opt-in features |

### Update, check and uninstall

```bash
yozakura update     # update on your channel, rebuild and reinstall both binaries (runs install.sh --update)
yozakura update --check            # installed version, channel and its target; changes nothing
yozakura update channel [beta]     # show / save the update channel: stable, beta or git
yozakura reload     # restart the shell on the new version
yozakura doctor     # check the desktop, configuration, QML runtime and session
yozakura doctor --minimal --no-aur   # check a minimal setup without the AUR helper
yozakura doctor --with sddm,tools    # include graphical boot and optional tools
yozakura goodbye    # remove the binaries and the compositor blocks; asks about source and config
```

Re-running the one-liner also updates. Local changes in the checkout are kept
(and built); the installer prints how to reset to upstream. `yozakura update`
stops on uncommitted changes instead (commit or stash them first), except on
a branch of your own, which it rebuilds as it is.

**Update channels** (`system.updateChannel`, also in Settings > Updates and
at the end of the setup wizard): `stable` (default) follows the `X.Y.Z`
releases, `beta` the `X.Y.Z-beta.N` pre-releases and any newer stable
release, `git` every commit on `main`. Only releases newer than 0.3.1 (the
last one without update channels) count: until one is tagged, `stable` and
`beta` leave the install where it is ("no release with update channels
yet"). A checkout already at or past the channel's newest release is left as
it is, and so is one with commits of its own that are on no branch of the
remote (nothing is rewound or left out unless you pass `--allow-downgrade`);
`yozakura update --channel git` updates on another channel once, and
`install.sh --channel beta` installs on that channel. The one-liner without
`--channel` builds `main` and is then on the default `stable` channel:
updates keep it where it is until a newer release is tagged, then move it to
that release. To keep following `main`, run `yozakura update channel git`
(or install with `--channel git`). Release tags are `X.Y.Z` /
`X.Y.Z-beta.N` without a leading `v`: only those get release binaries (a
`v` tag is still followed and built from source). A failed build can use
prebuilt binaries only when the checkout is clean and its exact tag has
matching release assets and checksums. Nix installs update through their flake.

`yozakura install hyprland` adds one block to `~/.config/hypr/hyprland.lua`:

```lua
-- Yozakura
loadfile(os.getenv("HOME") .. "/.local/share/yozakura/hyprland.lua")()

-- OVERRIDES
-- Down here you can write or source anything that you want to override from Yozakura's settings.
```

The generated file is rewritten on every theme, gaps or binds change; put your
own settings below the block. Nothing else in your config is touched.

Useful commands: `yozakura preset -l`, `yozakura preset "Yozakura Night"`,
`yozakura wallpaper <file>`, `yozakura run launcher`, `yozakura reload`,
`yozakura help`. Settings live in `~/.config/yozakura`.

### Manual install

```bash
git clone https://github.com/23iq/yozakura ~/.local/src/yozakura
cd ~/.local/src/yozakura
make build                                  # ./yozakura and ./yozd (Go >= 1.26)
install -Dm755 -t ~/.local/bin yozakura yozd
yozakura install hyprland
yozakura                                    # first start
```

### Migrating an existing setup

Settings from an Ambxst install are picked up automatically: stop it first
(`ambxst quit`), then install as above. The first start copies settings,
presets and data (the originals are never modified) and switches the Hyprland
config over, keeping `.pre-yozakura` backups.

## Development

```bash
make check     # parse, lint, format, audit and tests (QML tests run headless)
make run       # build and start from the checkout
tools/render/kit_render.py   # draw the UI kit offscreen (private Xvfb), one PNG per visual language
```

See [AGENTS.md](AGENTS.md) for the architecture and the definition of done.

## Credits

Built on [Quickshell](https://quickshell.org/) by
[outfoxxed](https://outfoxxed.me/) and [matugen](https://github.com/InioX/matugen).
Parts of Yozakura, including `yozd`, derive from
[Ambxst](https://github.com/Axenide/Ambxst) and
[axctl](https://github.com/Axenide/axctl) by Axenide (AGPL-3.0); see
[NOTICE](NOTICE).

## License

[AGPL-3.0](LICENSE). If you run a modified version for others, you must offer
them its source. Bundled fonts and assets keep their own licenses (see the files next to them).
