package mango

import (
	"strconv"
	"strings"

	"yozakura/backend/pkg/yozd/ipc"
)

// bindLine converts the shared bind catalog into Mango's native directives.
// An unsupported Hyprland action must not invalidate the entire session.
func bindLine(kb ipc.Keybind) string {
	key := strings.ToUpper(kb.Key)
	mods := formatMangoModifiers(kb.Modifiers)
	if mods == "" {
		mods = "NONE"
	}
	action := mangoMapDispatcher(kb.Dispatcher)
	arg := ipc.ResolveBindArgument(kb)
	flags := strings.ToLower(kb.Flags)
	kind := "bind"
	switch {
	case ipc.ModifierSelfGroup(kb) != "" || strings.Contains(flags, "r"):
		kind = "bindr"
	case strings.Contains(flags, "l"):
		kind = "bindl"
	}
	prefix := mods + "," + key
	switch key {
	case "MOUSE:272", "MOUSE:273":
		if action == "movewindow" {
			return "mousebind = " + mods + ",btn_left,moveresize,curmove"
		}
		if action == "resizewindow" {
			return "mousebind = " + mods + ",btn_right,moveresize,curresize"
		}
		return ""
	case "MOUSE_UP", "MOUSE_DOWN":
		kind = "axisbind"
		prefix = mods + "," + strings.TrimPrefix(key, "MOUSE_")
	case "SWITCH:LID SWITCH", "SWITCH:ON:LID SWITCH":
		kind, prefix = "switchbind", "lid_on"
	case "SWITCH:OFF:LID SWITCH":
		kind, prefix = "switchbind", "lid_off"
	}
	switch action {
	case "killactive":
		action = "killclient"
	case "togglefullscreen":
		if strings.TrimSpace(arg) == "1" {
			action = "togglemaximizescreen"
		}
		arg = ""
	case "movefocus", "movewindow":
		if action == "movefocus" {
			action = "focusdir"
		} else {
			action = "move_client"
		}
		arg = map[string]string{"l": "left", "r": "right", "u": "up", "d": "down"}[arg]
		if arg == "" {
			return ""
		}
	case "resizeactive":
		dims := strings.Fields(arg)
		if len(dims) != 2 {
			return ""
		}
		for i, v := range dims {
			if _, err := strconv.Atoi(v); err != nil {
				return ""
			}
			if !strings.HasPrefix(v, "-") && !strings.HasPrefix(v, "+") {
				dims[i] = "+" + v
			}
		}
		action, arg = "resizewin", strings.Join(dims, ",")
	case "togglespecialworkspace":
		action, arg = "toggle_special_tag", ""
	case "workspace", "movetoworkspace", "movetoworkspacesilent":
		action, arg = tagAction(action, arg)
		if action == "" {
			return ""
		}
	case "layoutmsg":
		return ""
	default:
		if cmd, param, ok := strings.Cut(action, " "); ok && arg == "" {
			action, arg = cmd, param
		}
	}
	line := kind + " = " + prefix + "," + action
	if strings.TrimSpace(arg) != "" {
		line += "," + arg
	}
	return line
}

func tagAction(action, arg string) (string, string) {
	if arg == "special" {
		return map[string]string{"workspace": "toggle_special_tag", "movetoworkspace": "tag_special_tag", "movetoworkspacesilent": "tag_special_silent"}[action], ""
	}
	if action == "workspace" {
		switch arg {
		case "-1":
			return "viewtoleft", "0"
		case "+1":
			return "viewtoright", "0"
		case "e-1":
			return "viewtoleft_have_client", "0"
		case "e+1":
			return "viewtoright_have_client", "0"
		}
	}
	tag, err := strconv.Atoi(arg)
	if err != nil || tag < 1 || tag > 31 {
		return "", ""
	}
	return map[string]string{"workspace": "view", "movetoworkspace": "tag", "movetoworkspacesilent": "tagsilent"}[action], arg + ",0"
}

// Mango treats a press and a release on the same chord as conflicting
// unless both are marked with c. Switches have one slot per state. Keep
// the first action (by default locking the session on lid close).
func writeBinds(out *strings.Builder, lines []string) {
	presses := map[string]int{}
	releases := map[string]int{}
	switches := map[string]bool{}
	for i, line := range lines {
		kind, body, ok := strings.Cut(line, " = ")
		if !ok {
			continue
		}
		mods, rest, _ := strings.Cut(body, ",")
		key, _, _ := strings.Cut(rest, ",")
		chord := mods + "," + key
		switch kind {
		case "bind", "bindl":
			presses[chord] = i
		case "bindr":
			releases[chord] = i
		case "switchbind":
			if switches[mods] {
				lines[i] = "# skipped duplicate " + line
			}
			switches[mods] = true
		}
	}
	for chord, release := range releases {
		if press, ok := presses[chord]; ok {
			for _, i := range []int{press, release} {
				lines[i] = strings.Replace(lines[i], " = ", "c = ", 1)
			}
		}
	}
	for _, line := range lines {
		out.WriteString(line + "\n")
	}
}
