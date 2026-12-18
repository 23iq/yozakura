package mango

import (
	"testing"

	"yozakura/backend/pkg/yozd/ipc"
)

func TestSessionBinds(t *testing.T) {
	for _, tc := range []struct{ key, flags, action, arg, want string }{
		{"XF86AudioMute", "le", "exec", "mute", "bindl = NONE,XF86AUDIOMUTE,spawn,mute"},
		{"Left", "", "movefocus", "l", "bind = NONE,LEFT,focusdir,left"},
		{"K", "", "movewindow", "u", "bind = NONE,K,move_client,up"},
		{"J", "", "resizeactive", "0 50", "bind = NONE,J,resizewin,+0,+50"},
		{"switch:off:Lid Switch", "l", "exec", "wake", "switchbind = lid_off,spawn,wake"},
		{"mouse:272", "m", "movewindow", "", "mousebind = NONE,btn_left,moveresize,curmove"},
		{"mouse_up", "", "workspace", "e+1", "axisbind = NONE,UP,viewtoright_have_client,0"},
		{"2", "", "movetoworkspacesilent", "2", "bind = NONE,2,tagsilent,2,0"},
		{"V", "", "movetoworkspace", "special", "bind = NONE,V,tag_special_tag"},
		{"Z", "", "layoutmsg", "promote", ""},
	} {
		if got := bindLine(ipc.Keybind{Key: tc.key, Flags: tc.flags, Dispatcher: tc.action, Argument: tc.arg}); got != tc.want {
			t.Errorf("%s: got %q want %q", tc.key, got, tc.want)
		}
	}
}
