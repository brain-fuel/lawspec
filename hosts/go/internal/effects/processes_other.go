//go:build !windows

package effects

import "os/exec"

// setCommandLine is for Windows batch files only.
func setCommandLine(*exec.Cmd, string) {}
