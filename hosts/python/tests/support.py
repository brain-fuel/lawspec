"""Loads the modules under test from their files, with no installation."""

import importlib.util
import os

HERE = os.path.dirname(os.path.abspath(__file__))
PACKAGE = os.path.dirname(HERE)
ROOT = os.path.dirname(os.path.dirname(PACKAGE))


def load(name, path):
    """Imports the module in a file."""
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


tool = load("package_wheel", os.path.join(ROOT, "tools", "package-wheel.py"))
backend = load("build_backend", os.path.join(PACKAGE, "build_backend.py"))
launcher = load(
    "lawspec_launcher", os.path.join(PACKAGE, "src", "lawspec", "_launcher.py")
)
