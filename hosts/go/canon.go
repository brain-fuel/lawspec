package lawspec

import (
	"os/exec"
	"path/filepath"
	"strings"
)

// canonTool is the invocation's tools.canon: what this host found for the
// core to choose a Canon provider from (the core's CanonProvider: a native
// bundle, or the ricestax package through Node 22+, else unavailable with a
// reason). The host only reports. It names the operating system, the
// bundle WithCanon names (the core runs canon.exe from it on Windows), the
// platform and cache directory the core downloads this release's native
// package into where one is published, and, where there is no native
// package or bundle, the node on PATH with its version and the cache
// directory the core downloads the ricestax package into. The downloads,
// their digest checks and the choice are the core's.
func canonTool(bundle, goos, goarch string, userCacheDir func() (string, error), node func() (string, string)) (map[string]any, error) {
	found := map[string]any{"os": goos}
	if bundle != "" {
		explicit, err := filepath.Abs(bundle)
		if err != nil {
			return nil, err
		}
		found["explicit"] = explicit
	}
	cache := ""
	if base, err := userCacheDir(); err == nil {
		if absolute, err := filepath.Abs(filepath.Join(base, "lawspec")); err == nil {
			cache = absolute
		}
	}
	platform, native := canonPlatforms[goos+"/"+goarch]
	if native && cache != "" {
		found["native"] = map[string]any{"download": map[string]string{"platform": platform, "cache": cache}}
	}
	// Node is only needed where nothing native can run, so a platform with a
	// native package does not pay for starting node.
	if bundle == "" && !native {
		if program, version := node(); program != "" {
			found["node"] = map[string]string{"path": program, "version": version}
			if cache != "" {
				found["ricestax"] = map[string]any{"download": map[string]string{"cache": cache}}
			}
		}
	}
	return map[string]any{"found": found}, nil
}

// canonPlatforms are the platforms a native Canon package is published
// for, by Go's names for them.
var canonPlatforms = map[string]string{
	"darwin/arm64": "darwin-arm64",
	"darwin/amd64": "darwin-x64",
	"linux/arm64":  "linux-arm64",
	"linux/amd64":  "linux-x64",
}

// probeNode finds node on PATH and asks it for its version, as an absolute
// program and the text node prints (v22.1.0). It returns an empty program
// when node is not there or does not answer.
func probeNode() (string, string) {
	program, err := exec.LookPath("node")
	if err != nil {
		return "", ""
	}
	if absolute, err := filepath.Abs(program); err == nil {
		program = absolute
	}
	output, err := exec.Command(program, "--version").Output()
	if err != nil {
		return "", ""
	}
	return program, strings.TrimSpace(string(output))
}
