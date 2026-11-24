package lawspec

import (
	"errors"
	"path/filepath"
	"reflect"
	"testing"
)

func cache() (string, error) { return "/home/u/.cache", nil }

func noNode() (string, string) { return "", "" }

func nodeAt(version string) func() (string, string) {
	return func() (string, string) { return "/opt/node/bin/node", version }
}

func found(t *testing.T, got map[string]any, err error) map[string]any {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
	inner, ok := got["found"].(map[string]any)
	if !ok {
		t.Fatalf("no found report in %v", got)
	}
	return inner
}

// A Canon bundle the caller names is reported as the explicit bundle, with
// no probe for node; the core runs it as given (canon.exe on Windows).
// Hosts must run the Canon the caller supplied, not fetch another.
// ref:REQ-go-host ref:DEC-native-canon
func TestCanonToolReportsTheBundle(t *testing.T) {
	bundle := t.TempDir()
	probed := false
	probe := func() (string, string) { probed = true; return "", "" }
	got, err := canonTool(bundle, "windows", "amd64", cache, probe)
	report := found(t, got, err)
	if report["explicit"] != bundle || report["os"] != "windows" {
		t.Errorf("got %v", report)
	}
	if _, ok := report["node"]; ok || probed {
		t.Errorf("a named bundle probed for node: %v", report)
	}
}

// Each supported platform names its npm package platform and the user cache
// directory for the core to download into. The host only names them, so the
// core's digest-checked download stays the one source of native Canon, and
// node is not probed.
// ref:REQ-go-host ref:DEC-native-canon
func TestCanonToolDownloadsNativeWhereOnePublished(t *testing.T) {
	cases := map[string]string{
		"darwin/arm64": "darwin-arm64",
		"darwin/amd64": "darwin-x64",
		"linux/arm64":  "linux-arm64",
		"linux/amd64":  "linux-x64",
	}
	for system, platform := range cases {
		goos, goarch := filepath.Split(system)
		got, err := canonTool("", filepath.Clean(goos), goarch, cache, func() (string, string) {
			t.Errorf("%s probed for node", system)
			return "", ""
		})
		report := found(t, got, err)
		want := map[string]any{
			"os":     filepath.Clean(goos),
			"native": map[string]any{"download": map[string]string{"platform": platform, "cache": "/home/u/.cache/lawspec"}},
		}
		if !reflect.DeepEqual(report, want) {
			t.Errorf("%s: got %v, want %v", system, report, want)
		}
	}
}

// Windows has no native package: the host reports the node on PATH with its
// version, and offers the cache for the core to download ricestax into, so
// the core can choose its node-hosted provider.
// ref:REQ-go-host ref:DEC-native-canon
func TestCanonToolReportsNodeOnWindows(t *testing.T) {
	got, err := canonTool("", "windows", "amd64", cache, nodeAt("v22.1.0"))
	report := found(t, got, err)
	want := map[string]any{
		"os":       "windows",
		"node":     map[string]string{"path": "/opt/node/bin/node", "version": "v22.1.0"},
		"ricestax": map[string]any{"download": map[string]string{"cache": "/home/u/.cache/lawspec"}},
	}
	if !reflect.DeepEqual(report, want) {
		t.Errorf("got %v, want %v", report, want)
	}
}

// With no node and no bundle the report names only the platform, so the
// core says Canon on Windows needs Node 22+ (or WSL); with no cache
// directory nothing is offered to download.
// ref:REQ-go-host ref:DEC-native-canon
func TestCanonToolReportsNothingElsewhere(t *testing.T) {
	got, err := canonTool("", "windows", "amd64", cache, noNode)
	if report := found(t, got, err); !reflect.DeepEqual(report, map[string]any{"os": "windows"}) {
		t.Errorf("windows without node: got %v", report)
	}
	noCache := func() (string, error) { return "", errors.New("no home") }
	got, err = canonTool("", "linux", "amd64", noCache, noNode)
	if report := found(t, got, err); !reflect.DeepEqual(report, map[string]any{"os": "linux"}) {
		t.Errorf("no cache directory: got %v", report)
	}
	got, err = canonTool("", "windows", "amd64", noCache, nodeAt("v24.0.0"))
	if _, ok := found(t, got, err)["ricestax"]; ok {
		t.Error("ricestax offered with no cache directory")
	}
}
