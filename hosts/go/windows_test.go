package lawspec

import (
	"path/filepath"
	"reflect"
	"testing"
)

func TestExecutableName(t *testing.T) {
	cases := []struct{ goos, name, want string }{
		{"windows", "canon", "canon.exe"},
		{"windows", "canon.exe", "canon.exe"},
		{"windows", "CANON.EXE", "CANON.EXE"},
		{"linux", "canon", "canon"},
		{"darwin", "canon", "canon"},
	}
	for _, c := range cases {
		if got := executableName(c.goos, c.name); got != c.want {
			t.Errorf("executableName(%s, %q) = %q, want %q", c.goos, c.name, got, c.want)
		}
	}
}

func TestCanonBundleCommandHasTheExecutableSuffix(t *testing.T) {
	bundle := t.TempDir()
	for goos, name := range map[string]string{"windows": "canon.exe", "linux": "canon"} {
		canon, err := canonTool(bundle, goos, "amd64", nil)
		if err != nil {
			t.Fatal(err)
		}
		if got := canon["command"].([]string)[0]; got != filepath.Join(bundle, name) {
			t.Errorf("%s: command %q", goos, got)
		}
	}
}

func TestCanonForCoreConvertsPathsOnWindowsOnly(t *testing.T) {
	canon := map[string]any{
		"command":  []string{`C:\canon\canon.exe`},
		"presets":  `C:\canon\presets`,
		"download": map[string]string{"platform": "win32-x64", "cache": `C:\Users\me\AppData\Local\lawspec`},
	}
	got := canonForCore(canon, "windows")
	want := map[string]any{
		"command":  []string{"/C:/canon/canon.exe"},
		"presets":  "/C:/canon/presets",
		"download": map[string]string{"platform": "win32-x64", "cache": "/C:/Users/me/AppData/Local/lawspec"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v", got)
	}
	if !reflect.DeepEqual(canonForCore(canon, "linux"), canon) {
		t.Errorf("linux changed the paths")
	}
}
