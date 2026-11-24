package lawspec

import (
	"os/exec"
	"path/filepath"
	"strings"

	"goforge.dev/lawspec/internal/effects"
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

// canonPathKeys are the tools.canon fields that hold paths, at any depth
// of the report: they reach the core in its form (effects.CorePath),
// which differs from the native one on Windows only.
var canonPathKeys = map[string]bool{"explicit": true, "cache": true, "path": true, "presets": true, "command": true}

// canonForCore is a tools.canon value with its paths in the core's form.
func canonForCore(canon map[string]any, goos string) map[string]any {
	converted := map[string]any{}
	for key, value := range canon {
		converted[key] = canonValueForCore(key, value, goos)
	}
	return converted
}

func canonValueForCore(key string, value any, goos string) any {
	switch typed := value.(type) {
	case map[string]any:
		return canonForCore(typed, goos)
	case map[string]string:
		paths := map[string]string{}
		for name, entry := range typed {
			if canonPathKeys[name] {
				entry = effects.CorePath(goos, entry)
			}
			paths[name] = entry
		}
		return paths
	case string:
		if canonPathKeys[key] {
			return effects.CorePath(goos, typed)
		}
		return typed
	case []string:
		if !canonPathKeys[key] {
			return typed
		}
		paths := make([]string, len(typed))
		for i, entry := range typed {
			paths[i] = effects.CorePath(goos, entry)
		}
		return paths
	default:
		return value
	}
}
