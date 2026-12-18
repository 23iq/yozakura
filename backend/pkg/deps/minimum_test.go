package deps

import "testing"

func TestMinimum(t *testing.T) {
	for _, c := range []struct {
		id, v string
		ok    bool
	}{
		{"hyprland", "Hyprland 0.53.3+ds-4", false}, {"hyprland", "Hyprland 0.56.0", true},
		{"qt6-base", "6.10.2", true}, {"qt6-base", "6.7", false}, {"niri", "niri 25.05", false},
		{"niri", "26.04", true}, {"quickshell", "library missing", false}, {"matugen", "3.1", false},
	} {
		if err := CheckVersion(c.id, c.v); (err == nil) != c.ok {
			t.Errorf("%v: %v", c, err)
		}
	}
}
