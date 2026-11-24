package effects

import "golang.org/x/sys/windows"

// terminalOf reports whether a standard stream's handle is a console and,
// for one that is, the width of its window. An output console is switched to
// virtual-terminal processing, so that it reads the colour and cursor codes
// the core writes (Windows 10 and later; a failure leaves the mode as it
// was).
func terminalOf(fd uintptr) (bool, int) {
	handle := windows.Handle(fd)
	var mode uint32
	if err := windows.GetConsoleMode(handle, &mode); err != nil {
		return false, 0
	}
	var info windows.ConsoleScreenBufferInfo
	if err := windows.GetConsoleScreenBufferInfo(handle, &info); err != nil {
		// A console input handle: attached, with no width.
		return true, 0
	}
	if mode&windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING == 0 {
		windows.SetConsoleMode(handle, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}
	return true, int(info.Window.Right-info.Window.Left) + 1
}
