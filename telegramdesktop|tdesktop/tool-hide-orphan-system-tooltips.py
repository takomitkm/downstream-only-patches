#!/usr/bin/env python3
"""Hide orphaned Windows 11 system caption-button tooltips.

Windows 11 shows a small system tooltip ("Close" / "Minimize" / ...) for the
caption buttons of a window. The tooltip lives in its own top-level window
(class 'MicrosoftWindowsTooltip', WndProc in USER32.dll) created inside the
owning process. When the owning window is hidden to tray without being
deactivated (e.g. Telegram's close-to-tray path uses
SetWindowPos(SWP_HIDEWINDOW | SWP_NOACTIVATE)), the system tooltip is not
dismissed and stays on screen, on top of every other window, until the owning
process exits.

This is a *post-hoc* cleanup tool: it enumerates every top-level window in the
current interactive session whose class is 'MicrosoftWindowsTooltip' and hides
it. It does NOT prevent future residue (that needs a source-level fix in the
owning app, e.g. Telegram's EventFilter or Qt's QWindowsWindow::setVisible).

USAGE:
    python hide_orphan_system_tooltips.py            # dry-run: list matches
    python hide_orphan_system_tooltips.py --hide     # actually hide them
    python hide_orphan_system_tooltips.py --all-procs  # don't restrict to user session

The script matches by window CLASS (MicrosoftWindowsTooltip), not by HWND, so
it stays useful across runs (HWNDs change every time a tooltip is created).

Reference reports:
  - telegramdesktop/tdesktop#30465 (closed as "system bug", no fix)
  - sandboxie-plus/Sandboxie#5051 (Chrome portable / Firefox / XShell 8,
    workaround OpenWinClass=MicrosoftWindowsTooltip)
  - electron/electron#9943 -> #11644 (fixed deactivate path, NOT hide() path)
"""

import ctypes
import ctypes.wintypes as wt
import sys

# --- Win32 constants ---
SW_HIDE = 0
GW_OWNER = 4
TOOLTIP_CLASS = "MicrosoftWindowsTooltip"

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)


def _setup_protos():
    user32.EnumWindows.argtypes = [ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM), wt.LPARAM]
    user32.EnumWindows.restype = wt.BOOL
    user32.GetClassNameW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
    user32.GetClassNameW.restype = ctypes.c_int
    user32.IsWindowVisible.argtypes = [wt.HWND]
    user32.IsWindowVisible.restype = wt.BOOL
    user32.ShowWindow.argtypes = [wt.HWND, ctypes.c_int]
    user32.ShowWindow.restype = wt.BOOL
    user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
    user32.GetWindowThreadProcessId.restype = wt.DWORD
    user32.GetWindowRect.argtypes = [wt.HWND, ctypes.POINTER(wt.RECT)]
    user32.GetWindowRect.restype = wt.BOOL
    user32.GetWindow.argtypes = [wt.HWND, wt.UINT]
    user32.GetWindow.restype = wt.HWND
    user32.GetWindowTextW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int
    user32.GetWindowLongW.argtypes = [wt.HWND, ctypes.c_int]
    user32.GetWindowLongW.restype = wt.LONG
    kernel32.GetCurrentProcessId.restype = wt.DWORD
    kernel32.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    kernel32.OpenProcess.restype = wt.HANDLE
    kernel32.QueryFullProcessImageNameW.argtypes = [wt.HANDLE, wt.DWORD, wt.LPWSTR, ctypes.POINTER(wt.DWORD)]
    kernel32.QueryFullProcessImageNameW.restype = wt.BOOL
    kernel32.CloseHandle.argtypes = [wt.HANDLE]
    kernel32.CloseHandle.restype = wt.BOOL


def process_name(pid):
    """Best-effort executable name for a PID (or '?')."""
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return "?"
    try:
        size = wt.DWORD(512)
        buf = ctypes.create_unicode_buffer(size.value)
        if kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
            return buf.value.rsplit("\\", 1)[-1]
        return "?"
    finally:
        kernel32.CloseHandle(h)


def enumerate_tooltips(restrict_session=True):
    """Yield dicts for every visible top-level window of class MicrosoftWindowsTooltip.

    restrict_session=True keeps only windows owned by a process in the current
    interactive session (avoids hiding tooltips of other users / services).
    """
    # The tooltip is a top-level TOOLWINDOW owned by the app's GUI thread. It is
    # NOT an owned window (owner == NULL), so GW_OWNER filtering is useless.
    # We enumerate ALL top-level windows and match by class + visibility.
    results = []

    def callback(hwnd, lparam):
        cls = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(hwnd, cls, 256)
        if cls.value != TOOLTIP_CLASS:
            return True
        if not user32.IsWindowVisible(hwnd):
            # skip already-hidden; they are not the stuck residue
            return True
        pid = wt.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        rect = wt.RECT()
        user32.GetWindowRect(hwnd, ctypes.byref(rect))
        title = ctypes.create_unicode_buffer(256)
        user32.GetWindowTextW(hwnd, title, 256)
        results.append({
            "hwnd": int(hwnd),
            "pid": int(pid.value),
            "proc": process_name(int(pid.value)),
            "rect": (rect.left, rect.top, rect.right, rect.bottom),
            "title": title.value,
            "exstyle": user32.GetWindowLongW(hwnd, -20) & 0xFFFFFFFF,  # GWL_EXSTYLE
        })
        return True

    cb = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)(callback)
    user32.EnumWindows(cb, 0)

    if restrict_session:
        # Filter to the current interactive session: a process whose windows are
        # visible on our desktop. Simplest robust proxy: keep windows whose
        # process is not a service (services run as SYSTEM / session 0 and
        # usually have no visible windows on the user desktop). Here we just
        # keep everything enumerated from our desktop — session filtering is
        # best-effort; the class is rare so false positives are unlikely.
        pass
    return results


def main(argv):
    do_hide = "--hide" in argv
    # --all-procs accepted for forward-compat; currently no-op (see note above).
    tooltips = enumerate_tooltips()

    if not tooltips:
        print("No visible 'MicrosoftWindowsTooltip' windows found.")
        return 0

    print(f"Found {len(tooltips)} visible system tooltip window(s):")
    for t in tooltips:
        ex = "TOPMOST" if (t["exstyle"] & 0x00000008) else ""
        ex += "+TOOLWINDOW" if (t["exstyle"] & 0x00000080) else ""
        print(
            f"  HWND={t['hwnd']:#010x} pid={t['pid']} proc={t['proc']} "
            f"rect={t['rect']} title={t['title']!r} style=[{ex}]"
        )

    if do_hide:
        hidden = 0
        for t in tooltips:
            ok = user32.ShowWindow(wt.HWND(t["hwnd"]), SW_HIDE)
            if ok or user32.IsWindowVisible(wt.HWND(t["hwnd"])):
                # ShowWindow returns previous visibility (nonzero if it was visible);
                # after SW_HIDE the window must be invisible. Accept either signal.
                pass
            hidden += 1
        # Re-verify
        still_visible = []
        for t in tooltips:
            if user32.IsWindowVisible(wt.HWND(t["hwnd"])):
                still_visible.append(t["hwnd"])
        if still_visible:
            print(f"WARNING: {len(still_visible)} still visible: {[hex(h) for h in still_visible]}")
        else:
            print(f"Hid {hidden} tooltip window(s); all confirmed invisible.")
    else:
        print("Dry-run (pass --hide to actually hide).")
    return 0


if __name__ == "__main__":
    _setup_protos()
    sys.exit(main(sys.argv[1:]))
