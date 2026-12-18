package deps

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

var releaseNumber = regexp.MustCompile(`([0-9]+)\.([0-9]+)`)

// Minimum reads the same support floor the installer checks in repo metadata.
func Minimum(id string) string {
	for line := range strings.SplitSeq(table, "\n") {
		if v, ok := strings.CutPrefix(line, "#min "+id+" "); ok {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func CheckVersion(id, output string) error {
	min := Minimum(id)
	if min == "" {
		return nil
	}
	got := releaseNumber.FindStringSubmatch(output)
	want := releaseNumber.FindStringSubmatch(min)
	if got == nil || want == nil {
		return fmt.Errorf("cannot determine %s version (requires >= %s)", id, min)
	}
	for i := 1; i <= 2; i++ {
		a, _ := strconv.Atoi(got[i])
		b, _ := strconv.Atoi(want[i])
		if a < b {
			return fmt.Errorf("%s %s requires an upgrade to >= %s", id, got[0], min)
		}
		if a > b {
			return nil
		}
	}
	return nil
}
