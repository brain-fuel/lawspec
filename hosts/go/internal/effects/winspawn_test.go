package effects

import (
	"errors"
	"strings"
	"testing"
)

func existing(files ...string) func(string) bool {
	return func(file string) bool {
		for _, f := range files {
			if strings.EqualFold(f, file) {
				return true
			}
		}
		return false
	}
}

// A bare command name is searched in the working directory and then each
// `PATH` entry, trying every `PATHEXT` extension, so `mvn` finds `mvn.cmd`
// and is flagged as a batch file. The test also checks the search order.
// ref:REQ-go-host
func TestResolveWindowsCommandFindsBatchFilesThroughPathext(t *testing.T) {
	environment := []string{`Path=C:\tools;C:\maven\bin`, `PATHEXT=.COM;.EXE;.BAT;.CMD`}
	got := resolveWindowsCommand("mvn", environment, "C:/work", existing("C:/maven/bin/mvn.cmd"))
	if !got.Found || got.File != "C:/maven/bin/mvn.CMD" || !got.Batch {
		t.Fatalf("%+v", got)
	}
	want := []string{
		"C:/work/mvn.COM", "C:/work/mvn.EXE", "C:/work/mvn.BAT", "C:/work/mvn.CMD",
		"C:/tools/mvn.COM", "C:/tools/mvn.EXE", "C:/tools/mvn.BAT", "C:/tools/mvn.CMD",
		"C:/maven/bin/mvn.COM", "C:/maven/bin/mvn.EXE", "C:/maven/bin/mvn.BAT", "C:/maven/bin/mvn.CMD",
	}
	if strings.Join(got.Searched, " ") != strings.Join(want, " ") {
		t.Errorf("searched %v", got.Searched)
	}
}

// The working directory is searched first unless
// `NoDefaultCurrentDirectoryInExePath` is set. A name without an extension is
// never tried bare, and a name with one is tried as written.
// ref:REQ-go-host
func TestResolveWindowsCommandWorkingDirectoryRules(t *testing.T) {
	environment := []string{`PATH=C:\tools`}
	here := resolveWindowsCommand("go", environment, "C:/work", existing("C:/work/go.exe", "C:/tools/go.exe"))
	if here.File != "C:/work/go.EXE" {
		t.Errorf("the working directory comes first: %+v", here)
	}
	skipped := resolveWindowsCommand("go", append(environment, "NoDefaultCurrentDirectoryInExePath=1"), "C:/work", existing("C:/work/go.exe", "C:/tools/go.exe"))
	if skipped.File != "C:/tools/go.EXE" {
		t.Errorf("the variable removes it: %+v", skipped)
	}
	// A name with no extension is never tried bare.
	bare := resolveWindowsCommand("gradlew", environment, "C:/work", existing("C:/work/gradlew", "C:/work/gradlew.bat"))
	if bare.File != "C:/work/gradlew.BAT" || !bare.Batch {
		t.Errorf("%+v", bare)
	}
	// A name with an extension is tried as written first.
	written := resolveWindowsCommand("tool.exe", environment, "C:/work", existing("C:/tools/tool.exe"))
	if written.File != "C:/tools/tool.exe" || written.Batch {
		t.Errorf("%+v", written)
	}
}

// A command given as a path is looked up there and not on `PATH`, with
// relative paths resolved against the working directory. A command that is
// not found reports where it looked.
// ref:REQ-go-host
func TestResolveWindowsCommandExplicitPaths(t *testing.T) {
	got := resolveWindowsCommand("/C:/canon/canon.exe", nil, "C:/work", existing("C:/canon/canon.exe"))
	if !got.Found || got.File != "C:/canon/canon.exe" {
		t.Errorf("%+v", got)
	}
	relative := resolveWindowsCommand(`.\tools\x`, nil, "C:/work", existing("C:/work/tools/x.cmd"))
	if relative.File != "C:/work/tools/x.CMD" {
		t.Errorf("%+v", relative)
	}
	missing := resolveWindowsCommand("nope", []string{`PATH=C:\a`}, "C:/w", existing())
	if missing.Found || len(missing.Searched) == 0 {
		t.Errorf("%+v", missing)
	}
}

// Arguments passed to a batch file are quoted so `cmd.exe` takes them
// literally: spaces, quotes, trailing backslashes, metacharacters and `%` are
// escaped, and arguments with a newline, carriage return or NUL are refused.
// ref:REQ-go-host
func TestQuoteBatchArgument(t *testing.T) {
	cases := map[string]string{
		"plain":        "plain",
		"-Dx=1":        `"-Dx=1"`,
		"a b":          `"a b"`,
		`say "hi"`:     `"say ""hi"""`,
		`C:\dir\`:      `"C:\dir\\"`,
		`C:\dir\file`:  `C:\dir\file`,
		"a&b|c<d>e^f":  `"a&b|c<d>e^f"`,
		"100%":         `"100%%cd:~,%"`,
		"":             `""`,
		"naïve":        `"naïve"`,
		`back\"slash`:  `"back\\""slash"`,
		"semi;colon":   `"semi;colon"`,
		"(group)":      `"(group)"`,
		"/c/d:e@f+g#h": "/c/d:e@f+g#h",
	}
	for in, want := range cases {
		got, err := quoteBatchArgument(in)
		if err != nil || got != want {
			t.Errorf("quoteBatchArgument(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, bad := range []string{"a\nb", "a\rb", "a\x00b"} {
		if _, err := quoteBatchArgument(bad); err == nil {
			t.Errorf("quoteBatchArgument(%q) succeeded", bad)
		}
	}
}

// The command line for a batch file is the quoted script followed by the
// quoted arguments. A script path containing `%` or a quote, and a line over
// the length limit, are refused.
// ref:REQ-go-host
func TestBatchCommandLine(t *testing.T) {
	line, err := batchCommandLine(`C:\maven\bin\mvn.cmd`, []string{"-q", "a b", "-Dk=v"})
	if err != nil || line != `"C:\maven\bin\mvn.cmd" -q "a b" "-Dk=v"` {
		t.Errorf("%q, %v", line, err)
	}
	for _, script := range []string{`C:\a%b\x.cmd`, `C:\a"b\x.cmd`} {
		if _, err := batchCommandLine(script, nil); err == nil {
			t.Errorf("accepted %q", script)
		}
	}
	if _, err := batchCommandLine(`C:\x.cmd`, []string{strings.Repeat("x", cmdLineLimit)}); err == nil {
		t.Error("accepted a command line over the limit")
	}
}

// A batch file is run through `ComSpec` as `cmd.exe /e:ON /v:OFF /d /s /c`
// with the resolved script and its arguments, not started directly.
// ref:REQ-go-host
func TestWindowsInvocationOfBatchFile(t *testing.T) {
	environment := []string{`PATH=C:\maven\bin`, `ComSpec=C:\Windows\System32\cmd.exe`}
	plan, err := windowsInvocationOf([]string{"mvn", "-q", "a b"}, environment, "C:/work", existing("C:/maven/bin/mvn.cmd"))
	if err != nil {
		t.Fatal(err)
	}
	want := `"C:/Windows/System32/cmd.exe" /e:ON /v:OFF /d /s /c ""C:/maven/bin/mvn.CMD" -q "a b""`
	if plan.File != "C:/Windows/System32/cmd.exe" || plan.CommandLine != want {
		t.Errorf("%+v", plan)
	}
}

// An `.exe` is started directly with its arguments. An empty `ComSpec` falls
// back to the system `cmd.exe`. A missing program gives an ENOENT-style
// not-found error, and a bad argument gives a different error.
// ref:REQ-go-host
func TestWindowsInvocationOfExecutableAndMissing(t *testing.T) {
	environment := []string{`PATH=C:\tools`, `SystemRoot=C:\Windows`}
	plan, err := windowsInvocationOf([]string{"z3", "-version"}, environment, "C:/work", existing("C:/tools/z3.exe"))
	if err != nil || plan.File != "C:/tools/z3.EXE" || plan.CommandLine != "" || len(plan.Arguments) != 2 {
		t.Errorf("%+v, %v", plan, err)
	}
	shell, err := windowsInvocationOf([]string{"x"}, append(environment, "ComSpec="), "C:/work", existing("C:/tools/x.bat"))
	if err != nil || shell.File != "C:/Windows/System32/cmd.exe" {
		t.Errorf("%+v, %v", shell, err)
	}
	_, err = windowsInvocationOf([]string{"nope"}, environment, "C:/work", existing())
	var missing *notFoundError
	if !errors.As(err, &missing) || !strings.Contains(err.Error(), "ENOENT") {
		t.Errorf("%v", err)
	}
	_, err = windowsInvocationOf([]string{"x", "a\nb"}, environment, "C:/work", existing("C:/tools/x.cmd"))
	if err == nil || errors.As(err, &missing) {
		t.Errorf("%v", err)
	}
}
