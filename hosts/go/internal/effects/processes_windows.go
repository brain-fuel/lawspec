package effects

import (
	"os/exec"
	"syscall"
)

// setCommandLine makes a command start with a command line of its own,
// passed to CreateProcess verbatim, which cmd.exe needs for a batch file.
func setCommandLine(cmd *exec.Cmd, line string) {
	if line != "" {
		cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: line}
	}
}
