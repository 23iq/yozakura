package mango

import (
	"strings"
	"testing"

	"yozakura/backend/pkg/yozd/ipc"
)

func intPtr(v int) *int       { return &v }
func strPtr(s string) *string { return &s }
func boolPtr(b bool) *bool    { return &b }

// Shell binds come in maps; the generated text must not depend on Go's
// map order, or every regeneration reloads MangoWC.
func TestGenerateKeybindsShellMapsAreStable(t *testing.T) {
	system := map[string]ipc.Keybind{}
	for _, k := range []string{"a", "b", "c", "d", "e", "f", "g", "h"} {
		system["bind_"+k] = ipc.Keybind{Modifiers: []string{"SUPER"}, Key: k, Dispatcher: "exec", Argument: "x", Enabled: true}
	}
	cfg := ipc.ConfigKeybinds{Shell: &ipc.ShellKeybinds{System: system, Binds: system}}
	first := NewGenerator().GenerateKeybinds(cfg)
	for i := 0; i < 20; i++ {
		if got := NewGenerator().GenerateKeybinds(cfg); got != first {
			t.Fatalf("keybinds differ between runs:\n%s\n---\n%s", first, got)
		}
	}
}

func TestGenerateAppearanceGapsAndBorder(t *testing.T) {
	g := &Generator{}
	out := g.GenerateAppearance(ipc.ConfigAppearance{
		Gaps:   &ipc.Gaps{Inner: intPtr(8), Outer: intPtr(4)},
		Border: &ipc.Border{Width: intPtr(3), ActiveColor: strPtr("#ff8800"), InactiveColor: strPtr("333333"), Rounding: intPtr(6)},
	})
	if !strings.Contains(out, "gap_inner_horizontal = 8") || !strings.Contains(out, "gap_inner_vertical = 8") {
		t.Fatalf("expected inner gaps, got: %s", out)
	}
	if !strings.Contains(out, "gap_outer_horizontal = 4") || !strings.Contains(out, "gap_outer_vertical = 4") {
		t.Fatalf("expected outer gaps, got: %s", out)
	}
	if !strings.Contains(out, "border_px = 3") {
		t.Fatalf("expected border_px, got: %s", out)
	}
	if !strings.Contains(out, "focus_color = 0xff8800ff") {
		t.Fatalf("expected focus_color 0xff8800ff, got: %s", out)
	}
	if !strings.Contains(out, "border_color = 0x333333ff") {
		t.Fatalf("expected border_color, got: %s", out)
	}
	if !strings.Contains(out, "border_radius = 6") {
		t.Fatalf("expected border_radius, got: %s", out)
	}
}

func TestGenerateAppearanceBlurAndShadow(t *testing.T) {
	g := &Generator{}
	out := g.GenerateAppearance(ipc.ConfigAppearance{
		Blur:   &ipc.Blur{Enabled: boolPtr(true), Size: intPtr(5), Passes: intPtr(2)},
		Shadow: &ipc.Shadow{Enabled: boolPtr(true)},
	})
	if !strings.Contains(out, "blur = 1") {
		t.Fatalf("expected blur enabled, got: %s", out)
	}
	if !strings.Contains(out, "blur_params_radius = 5") {
		t.Fatalf("expected blur radius, got: %s", out)
	}
	if !strings.Contains(out, "blur_params_num_passes = 2") {
		t.Fatalf("expected blur passes, got: %s", out)
	}
	if !strings.Contains(out, "shadows = 1") {
		t.Fatalf("expected shadows enabled, got: %s", out)
	}
}

func TestGenerateKeybindsMapsDispatchers(t *testing.T) {
	g := &Generator{}
	out := g.GenerateKeybinds(ipc.ConfigKeybinds{
		Custom: []ipc.Keybind{
			{Modifiers: []string{"SUPER"}, Key: "Q", Dispatcher: "exec", Argument: "kitty", Enabled: true},
			{Modifiers: []string{"SUPER"}, Key: "C", Dispatcher: "close", Enabled: true},
			{Modifiers: []string{"SUPER"}, Key: "F", Dispatcher: "fullscreen", Enabled: true},
			{Modifiers: []string{"SUPER"}, Key: "V", Dispatcher: "togglefloating", Enabled: true},
			{Modifiers: []string{"SUPER"}, Key: "R", Dispatcher: "reload", Enabled: true},
		},
	})
	if !strings.Contains(out, "SUPER,Q,spawn,kitty") {
		t.Fatalf("expected SUPER,Q,spawn,kitty, got: %s", out)
	}
	if !strings.Contains(out, "SUPER,C,killclient") {
		t.Fatalf("expected killclient, got: %s", out)
	}
	if !strings.Contains(out, "SUPER,F,togglefullscreen") {
		t.Fatalf("expected togglefullscreen, got: %s", out)
	}
	if !strings.Contains(out, "SUPER,V,togglefloating") {
		t.Fatalf("expected togglefloating, got: %s", out)
	}
	if !strings.Contains(out, "SUPER,R,reload_config") {
		t.Fatalf("expected reload_config, got: %s", out)
	}
}

func TestGenerateKeybindsFullscreenModes(t *testing.T) {
	g := &Generator{}
	out := g.GenerateKeybinds(ipc.ConfigKeybinds{
		Custom: []ipc.Keybind{
			{Modifiers: []string{"SUPER"}, Key: "F", Dispatcher: "fullscreen", Argument: "1", Enabled: true},
			{Modifiers: []string{"SUPER", "ALT"}, Key: "F", Dispatcher: "fullscreen", Argument: "0", Enabled: true},
		},
	})
	if !strings.Contains(out, "SUPER,F,togglemaximizescreen\n") && !strings.Contains(out, "SUPER,F,togglemaximizescreen ") {
		t.Fatalf("expected maximize on SUPER+F, got: %s", out)
	}
	if strings.Contains(out, "togglefullscreen,0") || !strings.Contains(out, ",F,togglefullscreen") {
		t.Fatalf("expected argless togglefullscreen, got: %s", out)
	}
}

func TestGenerateKeybindsSkipsDisabled(t *testing.T) {
	g := &Generator{}
	out := g.GenerateKeybinds(ipc.ConfigKeybinds{
		Custom: []ipc.Keybind{{Key: "X", Dispatcher: "exec", Argument: "true", Enabled: false}},
	})
	if strings.Contains(out, "X,exec") {
		t.Fatalf("expected disabled bind to be omitted, got: %s", out)
	}
}

func TestGenerateWindowRules(t *testing.T) {
	g := &Generator{}
	out := g.GenerateWindowRules([]ipc.WindowRule{
		{Match: "class:firefox", Float: boolPtr(true), Pin: boolPtr(true)},
		{Match: "title:Settings", Fullscreen: boolPtr(true)},
	})
	if !strings.Contains(out, "windowrule = ") {
		t.Fatalf("expected windowrule entries, got: %s", out)
	}
	if !strings.Contains(out, "appid:firefox") {
		t.Fatalf("expected appid match, got: %s", out)
	}
	if !strings.Contains(out, "isfloating:1") {
		t.Fatalf("expected isfloating:1, got: %s", out)
	}
	if !strings.Contains(out, "isglobal:1") {
		t.Fatalf("expected isglobal:1, got: %s", out)
	}
	if !strings.Contains(out, "isfullscreen:1") {
		t.Fatalf("expected isfullscreen:1, got: %s", out)
	}
}

func TestGenerateLayerRulesIsNoOp(t *testing.T) {
	g := &Generator{}
	out := g.GenerateLayerRules([]ipc.LayerRule{{Namespace: "foo"}})
	if !strings.Contains(out, "not supported") {
		t.Fatalf("expected unsupported comment, got: %s", out)
	}
}

func TestGenerateStartupExecOnce(t *testing.T) {
	g := &Generator{}
	out := g.GenerateStartup([]string{"waybar"}, []string{"wl-paste --watch cliphist store"})
	if !strings.Contains(out, "exec_once = wl-paste --watch cliphist store") {
		t.Fatalf("expected exec_once, got: %s", out)
	}
	if !strings.Contains(out, "exec = waybar") {
		t.Fatalf("expected exec, got: %s", out)
	}
}

func TestGenerateKeybindsModifierSelfUsesReleaseBind(t *testing.T) {
	g := &Generator{}
	out := g.GenerateKeybinds(ipc.ConfigKeybinds{
		Custom: []ipc.Keybind{
			{Modifiers: []string{"SUPER"}, Key: "Super_L", Dispatcher: "exec", Argument: "yozakura run launcher", Enabled: true},
			{Modifiers: []string{"SUPER"}, Key: "Q", Dispatcher: "exec", Argument: "kitty", Enabled: true},
		},
	})
	if !strings.Contains(out, "bindr = SUPER,SUPER_L,spawn,yozakura run launcher") {
		t.Fatalf("modifier-self bind should be a release bind, got: %s", out)
	}
	if strings.Contains(out, "bind = SUPER,SUPER_L") {
		t.Fatalf("modifier-self bind must not be a plain press bind, got: %s", out)
	}
	if !strings.Contains(out, "bind = SUPER,Q,spawn,kitty") {
		t.Fatalf("ordinary bind should be kept, got: %s", out)
	}
	if strings.Contains(out, "keymon") {
		t.Fatalf("modifier-self binds are compositor-native now, got: %s", out)
	}
}

func TestMangoPairedBindings(t *testing.T) {
	out := NewGenerator().GenerateKeybinds(ipc.ConfigKeybinds{Custom: []ipc.Keybind{
		{Key: "M", Dispatcher: "exec", Argument: "start", Enabled: true},
		{Key: "M", Flags: "r", Dispatcher: "exec", Argument: "stop", Enabled: true},
		{Key: "switch:Lid Switch", Dispatcher: "exec", Argument: "lock", Enabled: true},
		{Key: "switch:on:Lid Switch", Dispatcher: "exec", Argument: "screen-off", Enabled: true},
	}})
	for _, want := range []string{"bindc = NONE,M,spawn,start", "bindrc = NONE,M,spawn,stop", "switchbind = lid_on,spawn,lock", "# skipped duplicate switchbind = lid_on,spawn,screen-off"} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %s in %s", want, out)
		}
	}
}
