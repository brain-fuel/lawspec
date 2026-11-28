package effects

import "testing"

// On Windows, native paths (drive letters, backslashes, UNC shares) become
// the core's `/C:/...` form, and core paths convert back to forward-slash
// native paths. Long-path prefixes and relative paths are handled too.
// ref:REQ-go-host ref:DEC-host-effect-abi
func TestCorePathAndNativePathOnWindows(t *testing.T) {
	cases := []struct{ native, core string }{
		{`C:\Users\me\project`, "/C:/Users/me/project"},
		{`c:\Users`, "/C:/Users"},
		{`C:/Users/me`, "/C:/Users/me"},
		{`C:\`, "/C:/"},
		{`C:`, "/C:/"},
		{`\\server\share\dir`, "//server/share/dir"},
	}
	for _, c := range cases {
		if got := CorePath("windows", c.native); got != c.core {
			t.Errorf("CorePath(%q) = %q, want %q", c.native, got, c.core)
		}
	}
	natives := map[string]string{
		"/C:/Users/me": "C:/Users/me",
		"/c:/":         "C:/",
		"/C:":          "C:/",
		`C:\a\b`:       "C:/a/b",
		"C:/a":         "C:/a",
		"//server/s/d": "//server/s/d",
		`\\?\C:\long`:  "C:/long",
		"relative/x":   "relative/x",
	}
	for in, want := range natives {
		if got := NativePath("windows", in); got != want {
			t.Errorf("NativePath(%q) = %q, want %q", in, got, want)
		}
	}
}

// On Linux, macOS and FreeBSD both conversions return the path unchanged,
// even when it looks like a Windows path.
// ref:REQ-go-host ref:DEC-host-effect-abi
func TestPathsAreUntouchedElsewhere(t *testing.T) {
	for _, goos := range []string{"linux", "darwin", "freebsd"} {
		for _, file := range []string{"/a/b", `/C:/x`, `C:\x`} {
			if CorePath(goos, file) != file || NativePath(goos, file) != file {
				t.Errorf("%s changed %q", goos, file)
			}
		}
	}
}

// Path normalisation collapses `..`, `.` and repeated or trailing
// separators, and refuses relative and drive-relative paths. It follows the
// Windows rules on Windows and the POSIX rules elsewhere.
// ref:REQ-go-host ref:DEC-host-effect-abi
func TestNormalPath(t *testing.T) {
	cases := []struct {
		goos, in, want string
		ok             bool
	}{
		{"linux", "/a/../b//c/", "/b/c", true},
		{"linux", "rel", "", false},
		{"linux", `C:\x`, "", false},
		{"windows", "/C:/a/../b", "C:/b", true},
		{"windows", `C:\a\.\b\`, "C:/a/b", true},
		{"windows", "C:/", "C:/", true},
		{"windows", "/C:/..", "/", true},
		{"windows", "//server/share/x/../y", "//server/share/y", true},
		{"windows", `C:rel`, "", false},
		{"windows", "rel", "", false},
	}
	for _, c := range cases {
		got, ok := normalPath(c.goos, c.in)
		if got != c.want || ok != c.ok {
			t.Errorf("normalPath(%s, %q) = %q, %v; want %q, %v", c.goos, c.in, got, ok, c.want, c.ok)
		}
	}
}

// Windows error codes map to the core's error kinds (not found, already
// exists, permission denied, not a directory, directory not empty), and an
// unknown code maps to no kind.
// ref:REQ-go-host ref:DEC-host-effect-abi
func TestWindowsKind(t *testing.T) {
	cases := map[uintptr]string{
		2: kindNotFound, 3: kindNotFound, 183: kindAlreadyExists, 80: kindAlreadyExists,
		10048: kindAlreadyExists, 5: kindPermissionDenied, 267: kindNotADirectory,
		145: kindDirectoryNotEmpty, 9999: "",
	}
	for code, want := range cases {
		if got := windowsKind(code); got != want {
			t.Errorf("windowsKind(%d) = %q, want %q", code, got, want)
		}
	}
}
