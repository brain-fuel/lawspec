package effects

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

// Starting programs on Windows. CreateProcess does not apply PATHEXT, so
// `mvn` never finds `mvn.cmd`, and a batch file cannot be started without
// cmd.exe, whose command-line parsing is its own. This is the Go twin of
// templates/npm/spawn.mjs, whose comments give the reasons: the same
// resolution order (the working directory, then PATH, each with the PATHEXT
// extensions), the same quoting for a batch file's arguments (the Rust
// standard library's fix for CVE-2024-24576), and the same refusal of
// arguments that cannot be quoted safely. Every function here reads only its
// arguments, so that it is checked on every host.

const defaultPathExt = ".COM;.EXE;.BAT;.CMD"

// cmdLineLimit is the longest command line cmd.exe accepts.
const cmdLineLimit = 8191

// windowsEnvironmentValue is a variable of an "NAME=value" environment, the
// name matched without regard to case as Windows does; the last entry of a
// name wins.
func windowsEnvironmentValue(environment []string, name string) (string, bool) {
	value, found := "", false
	for _, entry := range environment {
		key, rest, ok := strings.Cut(entry, "=")
		if ok && strings.EqualFold(key, name) {
			value, found = rest, true
		}
	}
	return value, found
}

// windowsJoin joins and cleans native paths.
func windowsJoin(parts ...string) string {
	joined := strings.Join(parts, "/")
	if normal, ok := normalPath("windows", joined); ok {
		return normal
	}
	return NativePath("windows", path.Clean(CorePath("windows", joined)))
}

func windowsExtension(command string) string {
	base := command[strings.LastIndexAny(command, `/\`)+1:]
	return path.Ext(base)
}

// windowsCommand is where a command was found, or what was looked for.
type windowsCommand struct {
	File     string
	Batch    bool
	Found    bool
	Searched []string
}

// resolveWindowsCommand finds a command as libuv and node-which do. The
// working directory cwd is native; exists tells whether a regular file
// exists.
func resolveWindowsCommand(command string, environment []string, cwd string, exists func(string) bool) windowsCommand {
	command = NativePath("windows", command)
	_, _, hasDrive := drivePrefix(command)
	explicit := strings.Contains(command, "/") || hasDrive
	var directories []string
	if !explicit {
		if _, skip := windowsEnvironmentValue(environment, "NoDefaultCurrentDirectoryInExePath"); !skip {
			directories = append(directories, cwd)
		}
		list, _ := windowsEnvironmentValue(environment, "PATH")
		for _, entry := range strings.Split(list, ";") {
			entry = strings.ReplaceAll(entry, `"`, "")
			if entry == "" {
				continue
			}
			if !isAbsolutePath("windows", entry) {
				entry = windowsJoin(cwd, entry)
			}
			directories = append(directories, windowsJoin(entry))
		}
	}
	extensions := []string{""}
	pathExt, _ := windowsEnvironmentValue(environment, "PATHEXT")
	if strings.TrimSpace(pathExt) == "" {
		pathExt = defaultPathExt
	}
	var listed []string
	for _, extension := range strings.Split(pathExt, ";") {
		extension = strings.TrimSpace(extension)
		if strings.HasPrefix(extension, ".") && len(extension) > 1 {
			listed = append(listed, extension)
		}
	}
	// A name with an extension is tried as written first. A name without one
	// is never tried bare: `gradlew` beside `gradlew.bat` is a shell script
	// Windows cannot start.
	if windowsExtension(command) != "" {
		extensions = append(extensions, listed...)
	} else {
		extensions = listed
	}
	var bases []string
	if explicit {
		bases = []string{command}
		if !isAbsolutePath("windows", command) {
			bases = []string{windowsJoin(cwd, command)}
		}
	} else {
		seen := map[string]bool{}
		for _, directory := range directories {
			if !seen[strings.ToLower(directory)] {
				seen[strings.ToLower(directory)] = true
				bases = append(bases, windowsJoin(directory, command))
			}
		}
	}
	result := windowsCommand{}
	for _, base := range bases {
		for _, extension := range extensions {
			file := base + extension
			result.Searched = append(result.Searched, file)
			if exists(file) {
				lower := strings.ToLower(file)
				result.File = file
				result.Found = true
				result.Batch = strings.HasSuffix(lower, ".cmd") || strings.HasSuffix(lower, ".bat")
				return result
			}
		}
	}
	return result
}

// batchBare is the ASCII a batch argument may carry without quotes; every
// other character forces quotes. `=`, `,`, `;` and spaces separate a batch
// file's parameters, so they are among the quoted.
var batchBare = regexp.MustCompile(`^[A-Za-z0-9#$*+\-./:?@\\_]+$`)

// quoteBatchArgument is one argument of a batch file's command line: inside
// the quotes cmd reads & | < > ( ) ^ literally; a quote is doubled, so that
// the quotes cmd counts stay balanced however often the batch file's own
// lines are parsed, and the backslashes before a quote are doubled for the C
// runtime of the program that finally receives it. cmd expands %NAME% even
// inside quotes, so `%` is written `%%cd:~,%`: an empty substring of the
// always-defined `cd`, after a `%` that then pairs with nothing.
func quoteBatchArgument(argument string) (string, error) {
	if index := strings.IndexAny(argument, "\r\n\x00"); index >= 0 {
		kind := "line break"
		if argument[index] == 0 {
			kind = "NUL"
		}
		return "", fmt.Errorf("an argument containing a %s cannot be passed to a Windows batch file: %q", kind, argument)
	}
	if batchBare.MatchString(argument) && !strings.HasSuffix(argument, `\`) {
		return argument, nil
	}
	var quoted strings.Builder
	quoted.WriteByte('"')
	backslashes := 0
	for _, unit := range argument {
		if unit == '\\' {
			backslashes++
		} else {
			if unit == '"' {
				quoted.WriteString(strings.Repeat(`\`, backslashes))
				quoted.WriteByte('"')
			} else if unit == '%' {
				quoted.WriteString("%%cd:~,")
			}
			backslashes = 0
		}
		quoted.WriteRune(unit)
	}
	quoted.WriteString(strings.Repeat(`\`, backslashes))
	quoted.WriteByte('"')
	return quoted.String(), nil
}

// batchCommandLine is the text cmd.exe runs after /c: the batch file in
// quotes, then its arguments. /s makes cmd strip exactly the outer pair of
// quotes added by windowsInvocation.
func batchCommandLine(script string, arguments []string) (string, error) {
	if index := strings.IndexAny(script, "\"%\r\n\x00"); index >= 0 {
		return "", fmt.Errorf("a batch file whose path contains %q cannot be run safely through cmd.exe: %s", script[index], script)
	}
	words := []string{`"` + script + `"`}
	for _, argument := range arguments {
		quoted, err := quoteBatchArgument(argument)
		if err != nil {
			return "", err
		}
		words = append(words, quoted)
	}
	line := strings.Join(words, " ")
	if len(line)+2 > cmdLineLimit {
		return "", fmt.Errorf("the command line for %s has %d characters; cmd.exe accepts at most %d", script, len(line), cmdLineLimit-2)
	}
	return line, nil
}

// windowsInvocation is what to hand to CreateProcess for a command.
type windowsInvocation struct {
	// File is the program to start, native.
	File string
	// Arguments are argv; ignored when CommandLine is set.
	Arguments []string
	// CommandLine, when not empty, is the whole command line, passed
	// verbatim: a batch file through cmd.exe.
	CommandLine string
}

// windowsInvocationOf plans the start of argv in cwd with an environment.
// A command that is not found is a *notFoundError.
func windowsInvocationOf(argv, environment []string, cwd string, exists func(string) bool) (windowsInvocation, error) {
	command := resolveWindowsCommand(argv[0], environment, cwd, exists)
	if !command.Found {
		return windowsInvocation{}, &notFoundError{command: argv[0], searched: command.Searched}
	}
	if !command.Batch {
		return windowsInvocation{File: command.File, Arguments: argv}, nil
	}
	line, err := batchCommandLine(command.File, argv[1:])
	if err != nil {
		return windowsInvocation{}, err
	}
	shell, _ := windowsEnvironmentValue(environment, "ComSpec")
	if shell == "" {
		shell = "cmd.exe"
	}
	shell = NativePath("windows", shell)
	if root, found := windowsEnvironmentValue(environment, "SystemRoot"); found && shell == "cmd.exe" {
		shell = windowsJoin(root, "System32", "cmd.exe")
	}
	// /e:ON keeps the `cd` variable the percent encoding relies on; /v:OFF
	// keeps `!` literal; /d skips AutoRun commands.
	return windowsInvocation{
		File:        shell,
		CommandLine: fmt.Sprintf(`"%s" /e:ON /v:OFF /d /s /c "%s"`, shell, line),
	}, nil
}

// notFoundError is a command no search found.
type notFoundError struct {
	command  string
	searched []string
}

func (e *notFoundError) Error() string {
	return fmt.Sprintf("spawn %s ENOENT: executable file not found in PATH (looked for %s)", e.command, strings.Join(e.searched, ", "))
}
