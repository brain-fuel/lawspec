"""Finds the bundled `lawspec` executable and runs it.

The wheel holds, under `lawspec/_native/`, the platform's executable
(`lawspec`, or `lawspec.exe` on Windows), the native Canon bundle (`canon/`)
and the package resources `lawspec learn` serves (`resources/`), each only
where the platform has it. The launcher sets `LAWSPEC_CANON` and
`LAWSPEC_RESOURCES` to those, unless they are already set, and replaces
itself with the executable (a child process on Windows, where there is no
exec), passing the arguments, the working directory, the environment, the
standard streams and the exit code through.
"""

import os
import subprocess
import sys

NATIVE_DIRECTORY = "_native"


class LaunchError(Exception):
    """The bundled executable is missing."""


class Layout:
    """Where the bundled files are, for one platform's path rules."""

    def __init__(self, root, windows, path=None):
        """Describes the bundle under `root`.

        Args:
          root: The package's `_native` directory.
          windows: Whether the executable is `lawspec.exe`.
          path: The path module to join with, `os.path` by default; tests
            pass `ntpath` to check Windows rules from any platform.
        """
        path = path or os.path
        self.executable = path.join(
            root, "lawspec.exe" if windows else "lawspec"
        )
        self.canon = path.join(root, "canon")
        self.resources = path.join(root, "resources")


def native_root(package_file=None):
    """Returns the directory the wheel keeps the bundled files in."""
    package_file = package_file or __file__
    return os.path.join(
        os.path.dirname(os.path.abspath(package_file)), NATIVE_DIRECTORY
    )


def environment(layout, current, isdir=os.path.isdir):
    """Returns the variables to add to the inherited environment.

    Args:
      layout: The `Layout` of the bundle.
      current: The environment the process has.
      isdir: Tells whether a directory exists.

    Returns:
      A dict with `LAWSPEC_CANON` and `LAWSPEC_RESOURCES`, each only when its
      directory is bundled and the variable is not already set.
    """
    added = {}
    if "LAWSPEC_CANON" not in current and isdir(layout.canon):
        added["LAWSPEC_CANON"] = layout.canon
    if "LAWSPEC_RESOURCES" not in current and isdir(layout.resources):
        added["LAWSPEC_RESOURCES"] = layout.resources
    return added


def command(layout, arguments):
    """Returns the argument vector that runs the executable."""
    return [layout.executable] + list(arguments)


def main(argv=None, windows=None, native=None):
    """Runs `lawspec` with the arguments and exits with its code.

    Args:
      argv: The arguments after the program name; `sys.argv[1:]` by default.
      windows: Whether this is Windows; detected by default.
      native: The directory holding the bundle; the package's by default.
    """
    arguments = sys.argv[1:] if argv is None else argv
    windows = os.name == "nt" if windows is None else windows
    layout = Layout(native or native_root(), windows)
    if not os.path.isfile(layout.executable):
        sys.stderr.write(
            "lawspec: the bundled executable %s is missing; reinstall the "
            "package, or install a wheel for this platform.\n"
            % layout.executable
        )
        sys.exit(127)
    env = dict(os.environ)
    env.update(environment(layout, env))
    argv_vector = command(layout, arguments)
    if windows:
        sys.exit(subprocess.call(argv_vector, env=env))
    os.execve(layout.executable, argv_vector, env)
