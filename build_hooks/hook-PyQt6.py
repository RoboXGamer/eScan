"""Collect Qt runtime files except the unused software OpenGL renderer."""
from pathlib import Path
from PyInstaller.utils.hooks.qt import pyqt6_library_info, ensure_single_qt_bindings_package

ensure_single_qt_bindings_package("PyQt6")
if pyqt6_library_info.version is not None:
    hiddenimports = ["PyQt6.sip", "pkgutil"]
    binaries = [(source, destination) for source, destination in pyqt6_library_info.collect_extra_binaries()
                if Path(source).name.lower() != "opengl32sw.dll"]
