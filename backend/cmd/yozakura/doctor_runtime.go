package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"yozakura/backend/pkg/brand"
	"yozakura/backend/pkg/deps"
	"yozakura/backend/pkg/paths"
)

// Probe only a private, inert configuration. Never start the user's shell,
// acquire Wayland resources, or connect to a live display from doctor.
const smokeQML = `import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Mpris
import Quickshell.Services.Notifications
import Quickshell.Services.Pam
import Quickshell.Services.Pipewire
import Quickshell.Services.Polkit
import Quickshell.Services.SystemTray
import Quickshell.Services.UPower
import Quickshell.Wayland
import Quickshell.Widgets
import QtQml
import QtQml.Models
import QtQuick 6.8
import QtQuick.Window
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Effects
import QtQuick.Shapes
import QtQuick.Particles
import QtMultimedia
import Qt.labs.qmlmodels
import Qt.labs.folderlistmodel

ShellRoot {
    Component.onCompleted: Qt.callLater(Qt.quit)
}
`

func probeCommand(dir, bin string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, args...)
	if dir != "" {
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "XDG_RUNTIME_DIR="+dir, "XDG_CACHE_HOME="+dir, "XDG_CONFIG_HOME="+dir, "XDG_STATE_HOME="+dir, "QT_QPA_PLATFORM=offscreen", "WAYLAND_DISPLAY=", "DISPLAY=")
	}
	cmd.WaitDelay = time.Second
	out, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	return strings.TrimSpace(string(out)), err
}

func smokeRuntime(bin string) (string, error) {
	dir, err := os.MkdirTemp("", "qml-check-*")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "shell.qml")
	if err := os.WriteFile(path, []byte(smokeQML), 0600); err != nil {
		return "", err
	}
	return probeCommand(dir, bin, "--no-color", "-p", path)
}

func runtimeChecks(comp string, features map[string]bool) []doctorItem {
	var result []doctorItem
	qs := brand.Env("QS")
	if qs == "" {
		qs = "qs"
	}
	for _, id := range []string{comp, "matugen", "quickshell"} {
		bin := id
		switch id {
		case "hyprland":
			bin = "Hyprland"
		case "quickshell":
			bin = qs
		case "mango":
			continue // no version flag guaranteed
		}
		out, err := probeCommand("", bin, "--version")
		if err == nil {
			err = deps.CheckVersion(id, out)
		}
		item := doctorItem{name: id + " version", need: deps.NeedRequired, purpose: "requires >= " + deps.Minimum(id), ok: err == nil}
		if err != nil {
			item.purpose = err.Error()
			item.fix = "install a working " + id + " >= " + deps.Minimum(id)
		}
		result = append(result, item)
	}
	if result[len(result)-1].ok {
		out, err := smokeRuntime(qs)
		item := doctorItem{name: "Qt/QML runtime", need: deps.NeedRequired, purpose: "Quickshell loads the required Qt modules offscreen", ok: err == nil}
		if err != nil {
			item.purpose = fmt.Sprintf("Quickshell failed: %v. %s", err, out)
			item.fix = "check Qt modules and rebuild Quickshell after Qt upgrades"
		}
		result = append(result, item)
		if strings.Contains(out, "was built against Qt") {
			result = append(result, doctorItem{name: "Qt rebuild", need: deps.Standard, purpose: "Quickshell reports a Qt version mismatch", fix: "upgrade or rebuild Quickshell against the installed Qt"})
		}
	}
	if features["aur"] {
		usable := false
		for _, bin := range []string{"paru", "yay"} {
			if _, err := probeCommand("", bin, "--version"); err == nil {
				usable = true
				break
			}
		}
		result = append(result, doctorItem{name: "AUR helper", need: deps.Standard, ok: usable, purpose: "AUR apps in Extras", fix: "re-run install.sh without --no-aur to retry yay"})
	}
	return result
}

func regularFile(name string) bool {
	fi, err := os.Stat(name)
	return err == nil && fi.Mode().IsRegular() && fi.Size() > 0
}

func installedConfig(comp string) bool {
	dir := paths.New().DataDir
	if comp == "hyprland" {
		for _, file := range []string{"hyprland.lua", "hyprland.conf"} {
			data, err := os.ReadFile(filepath.Join(paths.HyprDir(), file))
			if err != nil {
				continue
			}
			line := luaLoadLine()
			if file == "hyprland.conf" {
				line = brand.HyprConfSourceLineFor(brand.UserHome(), dir)
			}
			return containsLine(string(data), line) && regularFile(filepath.Join(dir, file))
		}
		return false
	}
	target := niriConfig
	if comp == "mango" {
		target = mangoConfig
	}
	data, err := os.ReadFile(target.entry())
	return err == nil && containsLine(string(data), target.include(dir)) && regularFile(filepath.Join(dir, target.generated))
}

func sessionChecks(comp, distro string, features map[string]bool) []doctorItem {
	var items []doctorItem
	if features["config"] {
		need := deps.NeedRequired
		if distro == "nixos" {
			need = deps.Standard
		} // Home Manager can use a custom startup entry.
		items = append(items, doctorItem{name: comp + " config", need: need, ok: installedConfig(comp), purpose: "startup include and generated file", fix: brand.AppID + " install " + comp})
	}
	if distro != "nixos" {
		files, _ := filepath.Glob("/usr/share/wayland-sessions/" + comp + "*.desktop")
		need := deps.Standard
		if features["sddm"] {
			need = deps.NeedRequired
		}
		items = append(items, doctorItem{name: comp + " session", need: need, ok: len(files) > 0, purpose: "session entry for the login screen", fix: "check the " + comp + " session package"})
	}
	if !fileExists("/run/systemd/system") {
		return items
	}
	if features["sddm"] {
		target, err := probeCommand("", "systemctl", "get-default")
		_, enableErr := probeCommand("", "systemctl", "is-enabled", "--quiet", "sddm")
		items = append(items, doctorItem{name: "SDDM boot", need: deps.NeedRequired, ok: err == nil && target == "graphical.target" && enableErr == nil, purpose: "SDDM enabled and graphical.target selected", fix: "check systemctl is-enabled sddm and systemctl get-default. For graphical boot use sudo systemctl set-default graphical.target"})
	}
	if features["desktop"] {
		_, err := probeCommand("", "systemctl", "is-active", "--quiet", "NetworkManager")
		items = append(items, doctorItem{name: "NetworkManager", need: deps.Standard, ok: err == nil, purpose: "the Wi-Fi panel requires a running NetworkManager", fix: "check your network provider before switching to NetworkManager"})
	}
	cards, _ := filepath.Glob("/dev/dri/card[0-9]*")
	usable := false
	for _, card := range cards {
		if fileExists(filepath.Join("/sys/class/drm", filepath.Base(card), "device/driver")) {
			usable = true
		}
	}
	items = append(items, doctorItem{name: "DRM driver", need: deps.Standard, ok: usable, purpose: "no DRM card with a bound driver found", fix: "check graphics drivers, kernel and firmware before rebooting"})
	if version, err := os.ReadFile("/proc/sys/kernel/osrelease"); err == nil {
		items = append(items, doctorItem{name: "kernel modules", need: deps.Standard, ok: fileExists(filepath.Join("/lib/modules", strings.TrimSpace(string(version)))), purpose: "module directory for the running kernel", fix: "after a kernel upgrade verify the boot partition and graphics modules for the next boot"})
	}
	if fileExists("/sys/module/nvidia") {
		modeset, _ := os.ReadFile("/sys/module/nvidia_drm/parameters/modeset")
		enabled := strings.TrimSpace(string(modeset))
		items = append(items, doctorItem{name: "NVIDIA KMS", need: deps.Standard, ok: enabled == "Y" || enabled == "1", purpose: "cannot confirm nvidia_drm modesetting", fix: "verify that nvidia_drm is loaded with modeset enabled"})
	}
	return items
}
