"""find_autocad_window must find every AutoCAD product, whatever its title."""

import sys
import types

import pytest

from autocad_mcp.backends import file_ipc

pytestmark = pytest.mark.skipif(sys.platform != "win32", reason="Win32 window lookup")


def _fake_win32gui(windows):
    """windows: {hwnd: (visible, [child class names])}"""

    def enum_windows(cb, result):
        for hwnd in windows:
            cb(hwnd, result)

    def enum_child_windows(hwnd, cb, extra):
        for i, cls in enumerate(windows[hwnd][1]):
            if cb((hwnd, i, cls), extra) is False:
                return

    return types.SimpleNamespace(
        EnumWindows=enum_windows,
        EnumChildWindows=enum_child_windows,
        IsWindowVisible=lambda hwnd: windows[hwnd][0],
        GetClassName=lambda child: child[2],
    )


@pytest.fixture
def desktop(monkeypatch):
    def install(windows, exes):
        monkeypatch.setitem(sys.modules, "win32gui", _fake_win32gui(windows))
        monkeypatch.setattr(file_ipc, "_process_exe_name", lambda hwnd: exes[hwnd])

    return install


@pytest.mark.parametrize("exe", ["acad.exe", "acadlt.exe"])
def test_finds_main_frame_of_any_autocad_product(desktop, exe):
    # e.g. "Autodesk Civil 3D 2026 - [Drawing1.dwg]" has no "AutoCAD" in its title
    desktop({1: (True, ["Static", "MDIClient"])}, {1: exe})
    assert file_ipc.find_autocad_window() == 1


def test_skips_palettes_hidden_windows_and_other_programs(desktop):
    desktop(
        {
            1: (True, ["MDIClient"]),   # another program with an MDI frame
            2: (True, ["Button"]),      # AutoCAD palette / dialog
            3: (False, ["MDIClient"]),  # hidden AutoCAD frame
            4: (True, ["MDIClient"]),   # AutoCAD main window
        },
        {1: "notepad++.exe", 2: "acad.exe", 3: "acad.exe", 4: "acad.exe"},
    )
    assert file_ipc.find_autocad_window() == 4


def test_none_when_autocad_not_running(desktop):
    desktop({1: (True, ["MDIClient"])}, {1: "explorer.exe"})
    assert file_ipc.find_autocad_window() is None


def test_process_exe_name_of_real_window():
    import ctypes

    hwnd = ctypes.windll.user32.GetDesktopWindow()
    assert file_ipc._process_exe_name(hwnd) in ("", "csrss.exe")  # never raises
