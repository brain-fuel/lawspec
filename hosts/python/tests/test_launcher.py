"""Tests for lawspec/_launcher.py."""

import ntpath
import os
import posixpath
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from tests.support import launcher


class LayoutTest(unittest.TestCase):
    """Where the bundled files are, for each platform's path rules."""

    def test_posix(self):
        """On POSIX the executable, Canon bundle and resources sit directly
        under the native directory, and the executable is `lawspec`.
        ref:REQ-python-host
        """
        layout = launcher.Layout("/p/_native", False, posixpath)
        self.assertEqual(layout.executable, "/p/_native/lawspec")
        self.assertEqual(layout.canon, "/p/_native/canon")
        self.assertEqual(layout.resources, "/p/_native/resources")

    def test_windows_paths_use_ntpath(self):
        """On Windows the paths use backslashes, even with spaces in the
        directory, and the executable is `lawspec.exe`.
        ref:REQ-python-host
        """
        root = "C:\\Users\\Ada Lovelace\\AppData\\Roaming\\Python\\_native"
        layout = launcher.Layout(root, True, ntpath)
        self.assertEqual(layout.executable, root + "\\lawspec.exe")
        self.assertEqual(layout.canon, root + "\\canon")
        self.assertEqual(layout.resources, root + "\\resources")

    def test_a_windows_executable_is_not_posix_named(self):
        """The Windows executable name does not end in plain `lawspec`.
        ref:REQ-python-host
        """
        self.assertFalse(
            launcher.Layout("C:\\n", True, ntpath).executable.endswith(
                "lawspec"
            )
        )

    def test_command_passes_every_argument_unchanged(self):
        """`command` puts the executable first and keeps every argument as
        given, including spaces, empty strings, non-ASCII text and `$HOME`.
        ref:REQ-python-host
        """
        layout = launcher.Layout("/n", False, posixpath)
        arguments = ["check", "a b.lawspec", "--flag=x y", "", "é", "$HOME"]
        self.assertEqual(
            launcher.command(layout, arguments), ["/n/lawspec"] + arguments
        )


class EnvironmentTest(unittest.TestCase):
    """The environment variables the launcher adds."""

    def layout(self):
        """Returns a POSIX layout rooted at `/n`."""
        return launcher.Layout("/n", False, posixpath)

    def test_sets_both_when_bundled(self):
        """`LAWSPEC_CANON` and `LAWSPEC_RESOURCES` are both set when both are
        bundled.
        ref:REQ-python-host
        """
        added = launcher.environment(self.layout(), {}, lambda p: True)
        self.assertEqual(
            added,
            {"LAWSPEC_CANON": "/n/canon", "LAWSPEC_RESOURCES": "/n/resources"},
        )

    def test_omits_what_is_not_bundled(self):
        """A variable is left out when its directory is not bundled, so nothing
        is added when neither is.
        ref:REQ-python-host
        """
        added = launcher.environment(
            self.layout(), {}, lambda p: p.endswith("resources")
        )
        self.assertEqual(added, {"LAWSPEC_RESOURCES": "/n/resources"})
        self.assertEqual(
            launcher.environment(self.layout(), {}, lambda p: False), {}
        )

    def test_never_overrides_the_callers(self):
        """A value the caller already set for either variable is kept.
        ref:REQ-python-host
        """
        added = launcher.environment(
            self.layout(),
            {"LAWSPEC_CANON": "/mine", "LAWSPEC_RESOURCES": "/mine"},
            lambda p: True,
        )
        self.assertEqual(added, {})


class RunTest(unittest.TestCase):
    """Runs the launcher in a child process against a fake executable."""

    @unittest.skipIf(os.name == "nt", "the fake executable is a shell script")
    def test_end_to_end_with_a_fake_executable(self):
        """Runs `main` in a child process against a fake shell-script
        executable. The script sees both variables and the arguments, its
        error output is passed through, and its exit code 7 is the child's
        exit code.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            native = os.path.join(tmp, "_native")
            os.makedirs(os.path.join(native, "canon"))
            os.makedirs(os.path.join(native, "resources"))
            executable = os.path.join(native, "lawspec")
            with open(executable, "w") as handle:
                handle.write(
                    "#!/bin/sh\n"
                    'echo "canon=$LAWSPEC_CANON"\n'
                    'echo "resources=$LAWSPEC_RESOURCES"\n'
                    'for a in "$@"; do echo "arg=$a"; done\n'
                    "echo err >&2\n"
                    "exit 7\n"
                )
            os.chmod(executable, stat.S_IRWXU)
            source = os.path.dirname(launcher.__file__)
            code = (
                "import sys; sys.path.insert(0, %r);"
                "from lawspec import _launcher;"
                "_launcher.main(['check', 'a b', '--x=1'], False, %r)"
                % (os.path.dirname(source), native)
            )
            env = dict(os.environ)
            env.pop("LAWSPEC_CANON", None)
            env.pop("LAWSPEC_RESOURCES", None)
            result = subprocess.run(
                [sys.executable, "-I", "-c", code],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            self.assertEqual(result.returncode, 7)
            self.assertEqual(
                result.stdout.decode().splitlines(),
                [
                    "canon=" + os.path.join(native, "canon"),
                    "resources=" + os.path.join(native, "resources"),
                    "arg=check",
                    "arg=a b",
                    "arg=--x=1",
                ],
            )
            self.assertEqual(result.stderr.decode(), "err\n")

    def test_missing_executable_is_a_clear_error(self):
        """With no bundled executable, `main` writes a message that says it is
        missing and exits with code 127.
        ref:REQ-python-host
        """
        with (
            tempfile.TemporaryDirectory() as tmp,
            mock.patch.object(sys, "stderr") as stderr,
        ):
            with self.assertRaises(SystemExit) as raised:
                launcher.main([], False, tmp)
            self.assertEqual(raised.exception.code, 127)
            self.assertIn(
                "missing",
                "".join(call.args[0] for call in stderr.write.call_args_list),
            )

    def test_windows_runs_a_child_and_passes_its_exit_code(self):
        """On Windows `main` starts a child process and exits with its code, and
        never calls `execve`.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            open(os.path.join(tmp, "lawspec.exe"), "w").close()
            with (
                mock.patch.object(
                    launcher.subprocess, "call", return_value=3
                ) as call,
                mock.patch.object(launcher.os, "execve") as execve,
            ):
                with self.assertRaises(SystemExit) as raised:
                    launcher.main(["doctor", "x y"], True, tmp)
            self.assertEqual(raised.exception.code, 3)
            execve.assert_not_called()
            self.assertEqual(
                call.call_args.args[0],
                [os.path.join(tmp, "lawspec.exe"), "doctor", "x y"],
            )

    def test_posix_replaces_the_process(self):
        """On POSIX `main` calls `execve` with the executable, the arguments and
        an environment dictionary.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            open(os.path.join(tmp, "lawspec"), "w").close()
            with mock.patch.object(launcher.os, "execve") as execve:
                launcher.main(["--version"], False, tmp)
            path, vector, env = execve.call_args.args
            self.assertEqual(path, os.path.join(tmp, "lawspec"))
            self.assertEqual(vector, [path, "--version"])
            self.assertIsInstance(env, dict)


if __name__ == "__main__":
    unittest.main()
