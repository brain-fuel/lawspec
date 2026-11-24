package effects

import (
	"path"
	"strings"
)

// The core speaks absolute POSIX paths only (host-effects.md). On Windows
// the host presents a path to it as a POSIX path whose first segment is the
// drive: C:\Users\me is /C:/Users/me, and the UNC path \\server\share\dir
// is //server/share/dir. The effects below turn such a path back into a
// native one, with forward slashes, which every Windows file API accepts.
// The functions take the operating system as a parameter, so that they are
// checked on every host; on any system but Windows they are the identity.

func isWindows(goos string) bool {
	return goos == "windows"
}

// drivePrefix reports whether a path starts with a drive letter and a
// colon, and the rest after them.
func drivePrefix(file string) (drive string, rest string, found bool) {
	if len(file) >= 2 && file[1] == ':' && isLetter(file[0]) {
		return strings.ToUpper(file[:1]), file[2:], true
	}
	return "", file, false
}

func isLetter(c byte) bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'
}

// CorePath is a native path in the form the core is given: forward slashes,
// and a drive as the first segment.
func CorePath(goos, file string) string {
	if !isWindows(goos) {
		return file
	}
	file = strings.ReplaceAll(file, `\`, "/")
	file = strings.TrimPrefix(file, "//?/")
	if drive, rest, found := drivePrefix(file); found {
		if rest == "" {
			rest = "/"
		}
		return "/" + drive + ":" + rest
	}
	return file
}

// NativePath is a path of the core's form, or a Windows path in any spelling,
// as the file APIs of the operating system take it.
func NativePath(goos, file string) string {
	if !isWindows(goos) {
		return file
	}
	file = strings.ReplaceAll(file, `\`, "/")
	file = strings.TrimPrefix(file, "//?/")
	if len(file) >= 3 && file[0] == '/' {
		if _, _, found := drivePrefix(file[1:]); found {
			file = file[1:]
		}
	}
	if drive, rest, found := drivePrefix(file); found {
		if rest == "" {
			rest = "/"
		}
		return drive + ":" + rest
	}
	return file
}

// isAbsolutePath reports whether a request's path is absolute: POSIX
// absolute, or on Windows also a drive-letter path.
func isAbsolutePath(goos, file string) bool {
	if !isWindows(goos) {
		return path.IsAbs(file)
	}
	file = strings.ReplaceAll(file, `\`, "/")
	if strings.HasPrefix(file, "/") {
		return true
	}
	_, rest, found := drivePrefix(file)
	return found && strings.HasPrefix(rest, "/")
}

// normalPath is the cleaned absolute path of a request, native in form, or
// false when the request's path is not absolute.
func normalPath(goos, file string) (string, bool) {
	if !isAbsolutePath(goos, file) {
		return "", false
	}
	core := CorePath(goos, file)
	cleaned := path.Clean(core)
	// path.Clean collapses the leading // of a UNC path.
	if isWindows(goos) && strings.HasPrefix(core, "//") && !strings.HasPrefix(core, "///") {
		cleaned = "/" + cleaned
	}
	return NativePath(goos, cleaned), true
}

// windowsKind classifies the Win32 and Winsock error codes that have a
// POSIX counterpart the core acts on, or gives "" for any other code.
// syscall.Errno on Windows holds these codes, not errno values.
func windowsKind(code uintptr) string {
	switch code {
	case 2, 3, 15, 53, 67: // file, path, drive, network path, network name not found
		return kindNotFound
	case 80, 183: // ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS
		return kindAlreadyExists
	case 10048: // WSAEADDRINUSE: serve, the port is taken
		return kindAlreadyExists
	case 5, 19, 65: // access denied, write protected, network access denied
		return kindPermissionDenied
	case 267: // ERROR_DIRECTORY
		return kindNotADirectory
	case 145: // ERROR_DIR_NOT_EMPTY
		return kindDirectoryNotEmpty
	}
	return ""
}
