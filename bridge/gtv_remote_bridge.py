#!/usr/bin/env python3
"""
gtv_remote_bridge.py - Chromecast Voice Remote -> Google TV (emulator) bridge for Google TV Host.

  * Reads the remote's HID reports straight from Windows' HID class driver (independent of AutoHotkey).
  * Keeps the BLE link to the remote alive/fast (GATT session, reconnect scan, keep-alive, optional
    connection parameters) and logs every link transition - the thing that loses single presses.
  * Delivers keys to Google TV through ONE persistent `adb shell` (no Windows focus involved),
    with D-pad auto-repeat and long-press support.
  * Talks to GoogleTVHost.ahk: events -> WM_COPYDATA, commands <- stdin.

Modes
  python gtv_remote_bridge.py --list       list every HID collection Windows exposes
  python gtv_remote_bridge.py --inspect    diagnostics: GATT tree, link parameters, live HID reports + timing
  python gtv_remote_bridge.py              bridge (normally started by GoogleTVHost.ahk with --ahk-hwnd)
  add --force-adb to send keys to the TV without the host (standalone testing)

Requires Windows 10/11, 64-bit Python 3.9+. BLE features need pywinrt (requirements.txt);
without it the bridge still reads HID and drives adb.
"""
from __future__ import annotations

import argparse
import asyncio
import configparser
import ctypes
import ctypes.wintypes as wt
import os
import queue
import re
import subprocess
import sys
import threading
import time

VERSION = "1.0.0"
CREATE_NO_WINDOW = 0x08000000
MAGIC = 0x47545642  # 'GTVB'

# ============================================================================ logging
_print_lock = threading.Lock()
_ahk = None  # AhkLink when started by the host


def log(level: str, msg: str, forward: bool = False) -> None:
    now = time.time()
    stamp = time.strftime("%H:%M:%S", time.localtime(now)) + f".{int(now * 1000) % 1000:03d}"
    with _print_lock:
        try:
            print(f"{stamp} [{level:<5}] {msg}", flush=True)
        except Exception:
            pass
    if _ahk is not None and (forward or level in ("WARN", "ERROR")):
        _ahk.post("log", level, msg)


# ============================================================================ config.ini
class Settings:
    def __init__(self, path: str):
        self.path = path
        self.cp = configparser.ConfigParser()
        self.map: dict = {}
        self.reload()

    def _parse(self, enc):
        cp = configparser.ConfigParser(delimiters=("=",), comment_prefixes=(";", "#"),
                                       interpolation=None, strict=False, allow_no_value=True)
        cp.optionxform = str
        cp.read(self.path, encoding=enc)
        return cp

    def reload(self):
        cp, last = None, None
        if self.path and os.path.exists(self.path):
            for enc in ("utf-8-sig", "utf-16", "mbcs"):
                try:
                    cp = self._parse(enc)
                    break
                except (UnicodeError, configparser.Error) as e:
                    last = e
            if cp is None:
                log("WARN", f"could not parse {self.path}: {last}")
        else:
            log("WARN", f"config not found: {self.path}")
        self.cp = cp or configparser.ConfigParser()
        self.map = {}
        if self.cp.has_section("RemoteMap"):
            for action, val in self.cp.items("RemoteMap"):
                if not val:
                    continue
                toks, _, target = val.partition("=>")
                target = target.strip() or "@None"
                for t in toks.split("|"):
                    t = t.strip()
                    if t:
                        self.map[t.lower()] = (action, target)

    def get(self, sec, key, default=""):
        try:
            v = self.cp.get(sec, key, fallback=default)
            return default if v is None else str(v).strip()
        except Exception:
            return default

    def getint(self, sec, key, default):
        try:
            return int(self.get(sec, key, str(default)))
        except ValueError:
            return default

    def getbool(self, sec, key, default):
        return self.get(sec, key, "1" if default else "0").lower() in ("1", "true", "yes", "on")


# ============================================================================ AHK link (WM_COPYDATA)
user32 = ctypes.WinDLL("user32", use_last_error=True)
user32.SendMessageTimeoutW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM, wt.UINT, wt.UINT,
                                       ctypes.POINTER(ctypes.c_size_t)]
user32.SendMessageTimeoutW.restype = ctypes.c_ssize_t
user32.IsWindow.argtypes = [wt.HWND]


class COPYDATASTRUCT(ctypes.Structure):
    _fields_ = [("dwData", ctypes.c_size_t), ("cbData", wt.DWORD), ("lpData", ctypes.c_void_p)]


class AhkLink:
    """Bridge -> host events. Sent from one thread so HID readers never block on the host."""

    def __init__(self, hwnd: int):
        self.hwnd = hwnd
        self.q: queue.Queue = queue.Queue(maxsize=2000)
        threading.Thread(target=self._run, daemon=True, name="ahk-link").start()

    def post(self, *fields):
        line = "\t".join(str(f).replace("\t", " ").replace("\r", " ").replace("\n", " ") for f in fields)
        try:
            self.q.put_nowait(line)
        except queue.Full:
            pass

    def alive(self) -> bool:
        return bool(user32.IsWindow(self.hwnd))

    def _run(self):
        res = ctypes.c_size_t()
        while True:
            line = self.q.get()
            data = line.encode("utf-8")
            buf = ctypes.create_string_buffer(data, len(data))
            cds = COPYDATASTRUCT(MAGIC, len(data), ctypes.cast(buf, ctypes.c_void_p))
            user32.SendMessageTimeoutW(self.hwnd, 0x004A, 0, ctypes.addressof(cds),
                                       0x0002, 1000, ctypes.byref(res))   # SMTO_ABORTIFHUNG


# ============================================================================ HID (Windows HID class driver)
hid_dll = ctypes.WinDLL("hid")
setupapi = ctypes.WinDLL("setupapi", use_last_error=True)
k32 = ctypes.WinDLL("kernel32", use_last_error=True)

GENERIC_READ = 0x80000000
FILE_SHARE_RW = 0x3
OPEN_EXISTING = 3
DIGCF_PRESENT, DIGCF_DEVICEINTERFACE = 0x2, 0x10
HIDP_STATUS_SUCCESS = 0x00110000
INVALID_HANDLE = ctypes.c_void_p(-1).value


class GUID(ctypes.Structure):
    _fields_ = [("Data1", wt.DWORD), ("Data2", wt.WORD), ("Data3", wt.WORD), ("Data4", ctypes.c_ubyte * 8)]


class SP_DEVICE_INTERFACE_DATA(ctypes.Structure):
    _fields_ = [("cbSize", wt.DWORD), ("InterfaceClassGuid", GUID), ("Flags", wt.DWORD),
                ("Reserved", ctypes.c_void_p)]


class HIDD_ATTRIBUTES(ctypes.Structure):
    _fields_ = [("Size", wt.ULONG), ("VendorID", wt.USHORT), ("ProductID", wt.USHORT),
                ("VersionNumber", wt.USHORT)]


class HIDP_CAPS(ctypes.Structure):
    _fields_ = [("Usage", wt.USHORT), ("UsagePage", wt.USHORT), ("InputReportByteLength", wt.USHORT),
                ("OutputReportByteLength", wt.USHORT), ("FeatureReportByteLength", wt.USHORT),
                ("Reserved", wt.USHORT * 17), ("NumberLinkCollectionNodes", wt.USHORT),
                ("NumberInputButtonCaps", wt.USHORT), ("NumberInputValueCaps", wt.USHORT),
                ("NumberInputDataIndices", wt.USHORT), ("NumberOutputButtonCaps", wt.USHORT),
                ("NumberOutputValueCaps", wt.USHORT), ("NumberOutputDataIndices", wt.USHORT),
                ("NumberFeatureButtonCaps", wt.USHORT), ("NumberFeatureValueCaps", wt.USHORT),
                ("NumberFeatureDataIndices", wt.USHORT)]


class USAGE_AND_PAGE(ctypes.Structure):
    _fields_ = [("Usage", wt.USHORT), ("UsagePage", wt.USHORT)]


setupapi.SetupDiGetClassDevsW.restype = ctypes.c_void_p
setupapi.SetupDiGetClassDevsW.argtypes = [ctypes.POINTER(GUID), wt.LPCWSTR, wt.HWND, wt.DWORD]
setupapi.SetupDiEnumDeviceInterfaces.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(GUID),
                                                 wt.DWORD, ctypes.POINTER(SP_DEVICE_INTERFACE_DATA)]
setupapi.SetupDiGetDeviceInterfaceDetailW.argtypes = [ctypes.c_void_p, ctypes.POINTER(SP_DEVICE_INTERFACE_DATA),
                                                      ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD),
                                                      ctypes.c_void_p]
setupapi.SetupDiDestroyDeviceInfoList.argtypes = [ctypes.c_void_p]
k32.CreateFileW.restype = wt.HANDLE
k32.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, wt.HANDLE]
k32.ReadFile.argtypes = [wt.HANDLE, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD), ctypes.c_void_p]
k32.CloseHandle.argtypes = [wt.HANDLE]
k32.CancelIoEx.argtypes = [wt.HANDLE, ctypes.c_void_p]
hid_dll.HidD_GetHidGuid.argtypes = [ctypes.POINTER(GUID)]
hid_dll.HidD_GetAttributes.argtypes = [wt.HANDLE, ctypes.POINTER(HIDD_ATTRIBUTES)]
hid_dll.HidD_GetProductString.argtypes = [wt.HANDLE, ctypes.c_void_p, wt.ULONG]
hid_dll.HidD_GetPreparsedData.argtypes = [wt.HANDLE, ctypes.POINTER(ctypes.c_void_p)]
hid_dll.HidD_FreePreparsedData.argtypes = [ctypes.c_void_p]
hid_dll.HidP_GetCaps.argtypes = [ctypes.c_void_p, ctypes.POINTER(HIDP_CAPS)]
hid_dll.HidP_GetCaps.restype = ctypes.c_long
hid_dll.HidP_MaxUsageListLength.argtypes = [ctypes.c_int, wt.USHORT, ctypes.c_void_p]
hid_dll.HidP_MaxUsageListLength.restype = wt.ULONG
hid_dll.HidP_GetUsagesEx.argtypes = [ctypes.c_int, wt.USHORT, ctypes.POINTER(USAGE_AND_PAGE),
                                     ctypes.POINTER(wt.ULONG), ctypes.c_void_p, ctypes.c_void_p, wt.ULONG]
hid_dll.HidP_GetUsagesEx.restype = ctypes.c_long
hid_dll.HidP_GetButtonCaps.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(wt.USHORT), ctypes.c_void_p]
hid_dll.HidP_GetButtonCaps.restype = ctypes.c_long

COLLECTIONS = {(0x01, 0x02): "Mouse", (0x01, 0x06): "Keyboard", (0x01, 0x80): "System Control",
               (0x0C, 0x01): "Consumer Control"}


def enum_hid_paths() -> list:
    g = GUID()
    hid_dll.HidD_GetHidGuid(ctypes.byref(g))
    h = setupapi.SetupDiGetClassDevsW(ctypes.byref(g), None, None, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE)
    if not h or h == INVALID_HANDLE:
        return []
    paths = []
    try:
        i = 0
        while True:
            ifd = SP_DEVICE_INTERFACE_DATA()
            ifd.cbSize = ctypes.sizeof(ifd)
            if not setupapi.SetupDiEnumDeviceInterfaces(h, None, ctypes.byref(g), i, ctypes.byref(ifd)):
                break
            i += 1
            need = wt.DWORD(0)
            setupapi.SetupDiGetDeviceInterfaceDetailW(h, ctypes.byref(ifd), None, 0, ctypes.byref(need), None)
            if not need.value:
                continue
            buf = ctypes.create_string_buffer(need.value)
            ctypes.cast(buf, ctypes.POINTER(wt.DWORD))[0] = 8 if ctypes.sizeof(ctypes.c_void_p) == 8 else 6
            if setupapi.SetupDiGetDeviceInterfaceDetailW(h, ctypes.byref(ifd), buf, need.value, None, None):
                paths.append(ctypes.wstring_at(ctypes.addressof(buf) + 4))
    finally:
        setupapi.SetupDiDestroyDeviceInfoList(h)
    return paths


def describe(path: str):
    """Attributes/caps of one HID collection (opened with zero access - never blocks other readers)."""
    h = k32.CreateFileW(path, 0, FILE_SHARE_RW, None, OPEN_EXISTING, 0, None)
    if not h or h == INVALID_HANDLE:
        return None
    try:
        attrs = HIDD_ATTRIBUTES()
        attrs.Size = ctypes.sizeof(attrs)
        hid_dll.HidD_GetAttributes(h, ctypes.byref(attrs))
        sbuf = ctypes.create_unicode_buffer(256)
        product = sbuf.value if hid_dll.HidD_GetProductString(h, sbuf, ctypes.sizeof(sbuf)) else ""
        caps = HIDP_CAPS()
        pp = ctypes.c_void_p()
        if hid_dll.HidD_GetPreparsedData(h, ctypes.byref(pp)):
            hid_dll.HidP_GetCaps(pp, ctypes.byref(caps))
            hid_dll.HidD_FreePreparsedData(pp)
        kind = COLLECTIONS.get((caps.UsagePage, caps.Usage), "Vendor" if caps.UsagePage >= 0xFF00 else "Other")
        return {"path": path, "vid": attrs.VendorID, "pid": attrs.ProductID, "product": product,
                "page": caps.UsagePage, "usage": caps.Usage, "kind": kind,
                "label": f"{product or 'HID'} {caps.UsagePage:02X}:{caps.Usage:02X} {kind}"}
    finally:
        k32.CloseHandle(h)


def uses_report_ids(pp, caps) -> bool:
    n = wt.USHORT(caps.NumberInputButtonCaps)
    if not n.value:
        return False
    buf = ctypes.create_string_buffer(72 * n.value)
    if (hid_dll.HidP_GetButtonCaps(0, buf, ctypes.byref(n), pp) & 0xFFFFFFFF) != HIDP_STATUS_SUCCESS:
        return False
    raw = buf.raw
    return any(raw[i * 72 + 2] for i in range(n.value))


def bt_address_from_path(path: str):
    m = re.search(r"_rev&[0-9a-f]{4}_([0-9a-f]{12})(?:&col|#)", path, re.I)
    return int(m.group(1), 16) if m else None


def fmt_addr(a: int) -> str:
    return ":".join(f"{(a >> (8 * i)) & 0xFF:02X}" for i in reversed(range(6)))


class RemoteMatcher:
    def __init__(self, s: Settings):
        self.did = s.get("Remote", "DeviceId", "").lower()
        self.name_re = s.get("Remote", "DeviceMatch", "Chromecast")
        self.vid = self.pid = None
        m = re.search(r"vid[&_]([0-9a-f]+)[&_]pid[&_]([0-9a-f]+)", self.did)
        if m:
            self.vid, self.pid = int(m.group(1)[-4:], 16), int(m.group(2)[-4:], 16)

    def match(self, info) -> bool:
        p = info["path"].lower()
        if self.did and self.did in p:
            return True
        if self.vid is not None and info["vid"] == self.vid and info["pid"] == self.pid:
            return True
        if not self.did and self.name_re and info["product"]:
            return re.search(self.name_re, info["product"], re.I) is not None
        return False


class HidReader(threading.Thread):
    """Blocking reader for one HID collection; converts reports into press/release edges."""

    def __init__(self, info, bridge):
        super().__init__(daemon=True, name="hid-" + info["kind"])
        self.info, self.b = info, bridge
        self.handle = None
        self.denied = False

    def run(self):
        info = self.info
        h = k32.CreateFileW(info["path"], GENERIC_READ, FILE_SHARE_RW, None, OPEN_EXISTING, 0, None)
        if not h or h == INVALID_HANDLE:
            err = ctypes.get_last_error()
            self.denied = err == 5
            self.b.on_hid_state(info, "denied" if self.denied else f"error {err}")
            return
        self.handle = h
        pp = ctypes.c_void_p()
        if not hid_dll.HidD_GetPreparsedData(h, ctypes.byref(pp)):
            k32.CloseHandle(h)
            self.b.on_hid_state(info, "no preparsed data")
            return
        try:
            caps = HIDP_CAPS()
            hid_dll.HidP_GetCaps(pp, ctypes.byref(caps))
            n = max(caps.InputReportByteLength, 1)
            maxu = max(hid_dll.HidP_MaxUsageListLength(0, 0, pp), 1)
            ids = uses_report_ids(pp, caps)
            buf = (ctypes.c_ubyte * n)()
            usages = (USAGE_AND_PAGE * maxu)()
            got = wt.DWORD(0)
            state: dict = {}
            self.b.on_hid_state(info, "open")
            while not self.b.stopping:
                if not k32.ReadFile(h, ctypes.byref(buf), n, ctypes.byref(got), None):
                    self.b.on_hid_state(info, f"closed (error {ctypes.get_last_error()})")
                    break
                data = bytes(buf[: got.value])
                ln = wt.ULONG(maxu)
                st = hid_dll.HidP_GetUsagesEx(0, 0, usages, ctypes.byref(ln), pp,
                                              ctypes.byref(buf), got.value) & 0xFFFFFFFF
                pressed = None
                if st == HIDP_STATUS_SUCCESS:
                    pressed = {f"hid:{usages[i].UsagePage:02X}:{usages[i].Usage:04X}"
                               for i in range(ln.value) if usages[i].Usage}
                self.b.on_hid_report(info, data, pressed)
                if pressed is None:
                    continue
                rid = data[0] if (ids and data) else 0
                prev = state.get(rid, set())
                for t in sorted(pressed - prev):
                    self.b.on_edge(info, t, True)
                for t in sorted(prev - pressed):
                    self.b.on_edge(info, t, False)
                state[rid] = pressed
        finally:
            hid_dll.HidD_FreePreparsedData(pp)
            k32.CloseHandle(h)
            self.handle = None

    def cancel(self):
        if self.handle:
            k32.CancelIoEx(self.handle, None)


class HidScanner(threading.Thread):
    """Finds the remote's collections (every 3 s) and keeps one reader per collection."""

    def __init__(self, bridge):
        super().__init__(daemon=True, name="hid-scan")
        self.b = bridge
        self.readers: dict = {}
        self.ignored: set = set()
        self.denied: set = set()

    def reset(self):
        self.ignored.clear()
        self.denied.clear()

    def run(self):
        while not self.b.stopping:
            try:
                for path, r in list(self.readers.items()):
                    if not r.is_alive():
                        if r.denied:
                            self.denied.add(path)
                        del self.readers[path]
                for path in enum_hid_paths():
                    if path in self.readers or path in self.ignored or path in self.denied:
                        continue
                    info = describe(path)
                    if not info or not self.b.matcher.match(info):
                        self.ignored.add(path)
                        continue
                    r = HidReader(info, self.b)
                    self.readers[path] = r
                    r.start()
            except Exception as e:
                log("WARN", f"HID scan failed: {e}")
            time.sleep(3)

    def close(self):
        for r in list(self.readers.values()):
            r.cancel()


def list_hid(matcher: RemoteMatcher):
    rows = [d for d in (describe(p) for p in enum_hid_paths()) if d]
    print(f"{'':2}{'VID':>6} {'PID':>6}  {'Pg:Us':<7} {'Collection':<17} {'Product':<28} Path")
    for d in sorted(rows, key=lambda x: (x["vid"], x["pid"], x["page"], x["usage"])):
        mark = "* " if matcher.match(d) else "  "
        print(f"{mark}{d['vid']:06X} {d['pid']:06X}  {d['page']:02X}:{d['usage']:02X}   {d['kind']:<17} "
              f"{d['product'][:28]:<28} {d['path']}")
    print("\n* = matched as your remote ([Remote] DeviceId / DeviceMatch)")


# ============================================================================ adb delivery
KEYCODES = {
    "KEY_UP": "KEYCODE_DPAD_UP", "KEY_DOWN": "KEYCODE_DPAD_DOWN", "KEY_LEFT": "KEYCODE_DPAD_LEFT",
    "KEY_RIGHT": "KEYCODE_DPAD_RIGHT", "KEY_ENTER": "KEYCODE_DPAD_CENTER", "KEY_SELECT": "KEYCODE_DPAD_CENTER",
    "KEY_OK": "KEYCODE_DPAD_CENTER", "KEY_BACK": "KEYCODE_BACK", "KEY_ESC": "KEYCODE_BACK",
    "KEY_HOME": "KEYCODE_HOME", "KEY_HOMEPAGE": "KEYCODE_HOME", "KEY_MENU": "KEYCODE_MENU",
    "KEY_PLAYPAUSE": "KEYCODE_MEDIA_PLAY_PAUSE", "KEY_PLAY": "KEYCODE_MEDIA_PLAY",
    "KEY_PAUSE": "KEYCODE_MEDIA_PAUSE", "KEY_STOPCD": "KEYCODE_MEDIA_STOP",
    "KEY_NEXTSONG": "KEYCODE_MEDIA_NEXT", "KEY_PREVIOUSSONG": "KEYCODE_MEDIA_PREVIOUS",
    "KEY_FASTFORWARD": "KEYCODE_MEDIA_FAST_FORWARD", "KEY_REWIND": "KEYCODE_MEDIA_REWIND",
    "KEY_VOLUMEUP": "KEYCODE_VOLUME_UP", "KEY_VOLUMEDOWN": "KEYCODE_VOLUME_DOWN",
    "KEY_MUTE": "KEYCODE_VOLUME_MUTE", "KEY_SEARCH": "KEYCODE_SEARCH", "KEY_SETTINGS": "KEYCODE_SETTINGS",
    "KEY_TV": "KEYCODE_TV", "KEY_GUIDE": "KEYCODE_GUIDE", "KEY_INFO": "KEYCODE_INFO",
    "KEY_SUBTITLE": "KEYCODE_CAPTIONS",
}


class AdbSink:
    """One long-lived `adb shell`; every key is a line of text -> ~30-80 ms instead of a new adb process."""

    def __init__(self, adb_path: str, serial_fn):
        self.adb = adb_path
        self.serial_fn = serial_fn
        self.proc = None
        self.serial = None
        self.q: queue.Queue = queue.Queue()
        threading.Thread(target=self._run, daemon=True, name="adb").start()

    @staticmethod
    def keycode(target: str):
        t = (target or "").strip().upper()
        if t in KEYCODES:
            return KEYCODES[t]
        if t.startswith("KEYCODE_") or t.isdigit():
            return t
        return None

    def tap(self, kc: str, longpress: bool = False):
        self.q.put((time.perf_counter(), f"input keyevent {'--longpress ' if longpress else ''}{kc}"))

    def warm(self):
        self.q.put((time.perf_counter(), None))

    def shell_async(self, cmd: str):
        try:
            subprocess.Popen([self.adb, "-s", self.serial_fn(), "shell", cmd], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW)
            log("ADB", f"shell: {cmd}")
        except OSError as e:
            log("ERROR", f"adb failed: {e}")

    def _open(self) -> bool:
        serial = self.serial_fn()
        if self.proc and self.proc.poll() is None and serial == self.serial:
            return True
        self.close()
        try:
            self.proc = subprocess.Popen([self.adb, "-s", serial, "shell"], stdin=subprocess.PIPE,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                         creationflags=CREATE_NO_WINDOW)
            self.serial = serial
            time.sleep(0.08)
            if self.proc.poll() is not None:
                log("WARN", f"adb shell to {serial} exited at once (emulator offline?)")
                self.proc = None
                return False
            log("INFO", f"adb shell session open ({serial})")
            return True
        except OSError as e:
            log("ERROR", f"cannot start adb ({self.adb}): {e}")
            self.proc = None
            return False

    def _run(self):
        while True:
            t_q, cmd = self.q.get()
            if cmd == "__quit__":
                break
            for _ in range(2):
                if not self._open():
                    time.sleep(0.3)
                    continue
                if cmd is None:
                    break
                try:
                    self.proc.stdin.write((cmd + "\n").encode())
                    self.proc.stdin.flush()
                    log("ADB", f"{cmd}   (+{(time.perf_counter() - t_q) * 1000:.0f} ms)")
                    break
                except OSError:
                    self.close()

    def close(self):
        p, self.proc = self.proc, None
        if p:
            try:
                p.stdin.close()
            except Exception:
                pass
            try:
                p.terminate()
            except Exception:
                pass

    def quit(self):
        self.q.put((0, "__quit__"))
        self.close()


class KeyEngine:
    """Press/release -> taps, D-pad auto-repeat while held, optional long-press."""
    REPEATABLE = {"KEYCODE_DPAD_UP", "KEYCODE_DPAD_DOWN", "KEYCODE_DPAD_LEFT", "KEYCODE_DPAD_RIGHT",
                  "KEYCODE_VOLUME_UP", "KEYCODE_VOLUME_DOWN", "KEYCODE_MEDIA_FAST_FORWARD",
                  "KEYCODE_MEDIA_REWIND"}
    MAX_HOLD = 15.0

    def __init__(self, adb: AdbSink, s: Settings):
        self.adb = adb
        self.lock = threading.Lock()
        self.held: dict = {}
        self.configure(s)

    def configure(self, s: Settings):
        self.delay = s.getint("Bridge", "RepeatDelayMs", 400) / 1000
        self.rate = max(s.getint("Bridge", "RepeatRateMs", 110), 40) / 1000
        self.lp = s.getint("Bridge", "LongPressMs", 600) / 1000
        keys = s.get("Bridge", "LongPressKeys", "KEY_ENTER|KEY_HOMEPAGE").split("|")
        self.longpress = {AdbSink.keycode(k) for k in keys if k.strip()} - {None}

    def edge(self, kc: str, down: bool):
        with self.lock:
            if down:
                if kc in self.held:
                    return
                ev = threading.Event()
                self.held[kc] = {"ev": ev, "fired": False}
            else:
                h = self.held.pop(kc, None)
                if not h:
                    return
                h["ev"].set()
        if down:
            if kc in self.longpress:
                threading.Thread(target=self._longpress, args=(kc, ev), daemon=True).start()
            else:
                self.adb.tap(kc)
                if kc in self.REPEATABLE:
                    threading.Thread(target=self._repeat, args=(kc, ev), daemon=True).start()
        elif kc in self.longpress and not h["fired"]:
            self.adb.tap(kc)

    def _longpress(self, kc, ev):
        if ev.wait(self.lp):
            return
        with self.lock:
            h = self.held.get(kc)
            if not h or h["ev"] is not ev:
                return
            h["fired"] = True
        self.adb.tap(kc, longpress=True)

    def _repeat(self, kc, ev):
        if ev.wait(self.delay):
            return
        t0 = time.monotonic()
        while not ev.wait(self.rate):
            if time.monotonic() - t0 > self.MAX_HOLD:
                log("WARN", f"{kc} held > {self.MAX_HOLD:.0f} s - stopping repeat (lost release?)")
                with self.lock:
                    if self.held.get(kc, {}).get("ev") is ev:
                        self.held.pop(kc, None)
                return
            self.adb.tap(kc)

    def release_all(self):
        with self.lock:
            items = list(self.held.values())
            self.held.clear()
        for h in items:
            h["ev"].set()


# ============================================================================ BLE link keeper + GATT diagnostics
PROPS = [(0x01, "broadcast"), (0x02, "read"), (0x04, "write-no-resp"), (0x08, "write"),
         (0x10, "notify"), (0x20, "indicate"), (0x40, "signed-write"), (0x80, "ext")]
BASE = "-0000-1000-8000-00805f9b34fb"
UUID_NAMES = {
    "1800": "Generic Access", "1801": "Generic Attribute", "180a": "Device Information", "180f": "Battery",
    "1812": "Human Interface Device (HID over GATT)", "1813": "Scan Parameters",
    "2a00": "Device Name", "2a01": "Appearance", "2a04": "Peripheral Preferred Conn. Params",
    "2a05": "Service Changed", "2a19": "Battery Level", "2a23": "System ID", "2a24": "Model Number",
    "2a25": "Serial Number", "2a26": "Firmware Revision", "2a27": "Hardware Revision",
    "2a28": "Software Revision", "2a29": "Manufacturer", "2a50": "PnP ID", "2a4a": "HID Information",
    "2a4b": "Report Map", "2a4c": "HID Control Point", "2a4d": "Report", "2a4e": "Protocol Mode",
    "ab5e0001-5a21-4f05-bc7d-af01f617b664": "Google ATV Voice service",
    "ab5e0002-5a21-4f05-bc7d-af01f617b664": "ATVV TX (host -> remote)",
    "ab5e0003-5a21-4f05-bc7d-af01f617b664": "ATVV RX (audio)",
    "ab5e0004-5a21-4f05-bc7d-af01f617b664": "ATVV CTL (control)",
}


def uuid_short(u) -> str:
    s = str(u).lower()
    return s[4:8] if s.startswith("0000") and s.endswith(BASE) else s


def uuid_name(u) -> str:
    k = uuid_short(u)
    n = UUID_NAMES.get(k)
    return f"{k} ({n})" if n else k


def describe_value(u, v: bytes) -> str:
    k = uuid_short(u)
    if k == "2a50" and len(v) >= 7:
        src, vid, pid, ver = v[0], v[1] | v[2] << 8, v[3] | v[4] << 8, v[5] | v[6] << 8
        return (f"source={src} VID=0x{vid:04X} PID=0x{pid:04X} ver=0x{ver:04X}   "
                f"(Windows id: VID&{src:02x}{vid:04x}_PID&{pid:04x})")
    if k == "2a19" and v:
        return f"{v[0]} %"
    if k == "2a04" and len(v) >= 8:
        mn, mx, lat, to = (int.from_bytes(v[i:i + 2], "little") for i in (0, 2, 4, 6))
        return (f"wants interval {mn * 1.25:.2f}-{mx * 1.25:.2f} ms, latency {lat}, "
                f"supervision timeout {to * 10} ms")
    if v and all(32 <= b < 127 for b in v):
        return f'"{v.decode()}"'
    return v.hex(" ") if v else "(empty)"


class BleLink:
    def __init__(self, bridge):
        self.b = bridge
        s = bridge.s
        self.maintain = s.getbool("Bridge", "MaintainConnection", True)
        self.scan = s.getbool("Bridge", "FastReconnectScan", True)
        self.keepalive = max(0, s.getint("Bridge", "KeepAliveSec", 20))
        self.profile = s.get("Bridge", "LinkProfile", "default").lower()
        self.dev = self.session = self.param_req = self.watcher = self.battery_char = None
        self.tok = None
        self.status, self.status_since, self.connected_at = "unknown", None, None
        self.battery = None
        self._adv_last = 0.0
        self._last_params = None

    def uptime(self) -> str:
        if self.status == "CONNECTED" and self.connected_at:
            return f"{time.monotonic() - self.connected_at:.1f}s"
        return self.status.lower()

    async def run(self):
        try:
            import winrt.windows.devices.bluetooth  # noqa: F401
        except ImportError:
            log("WARN", "pywinrt not installed - BLE link keeper/diagnostics disabled "
                        "(run setup\\Setup-Bridge.ps1)", forward=True)
            return
        while not self.b.stopping and self.dev is None:
            self.dev = await self._locate()
            if self.dev is None:
                await asyncio.sleep(5)
        if self.dev is None:
            return
        d = self.dev
        self.tok = d.add_connection_status_changed(self._on_conn)
        self.status, self.status_since = self._status_name(), time.monotonic()
        if self.status == "CONNECTED":
            self.connected_at = time.monotonic()
        log("LINK", f"remote '{d.name}' {fmt_addr(d.bluetooth_address)} is {self.status}", forward=True)
        if _ahk:
            _ahk.post("link", self.status)
        await self._session()
        self._request_params()
        self._log_params(force=True)
        if self.scan:
            self._start_watcher()
        if self.b.args.inspect:
            await self.inspect_gatt()
        await self._find_battery()
        tick = 0
        while not self.b.stopping:
            await asyncio.sleep(1)
            tick += 1
            if tick % 10 == 0:
                self._log_params()
            if self.keepalive and tick % self.keepalive == 0:
                await self._keepalive()

    async def _locate(self):
        from winrt.windows.devices.bluetooth import BluetoothLEDevice
        try:
            if self.b.bt_addr:
                dev = await BluetoothLEDevice.from_bluetooth_address_async(self.b.bt_addr)
                if dev:
                    return dev
            from winrt.windows.devices.enumeration import DeviceInformation
            sel = BluetoothLEDevice.get_device_selector_from_pairing_state(True)
            rx = self.b.matcher.name_re or "Chromecast"
            for info in await DeviceInformation.find_all_async(sel):
                if info.name and re.search(rx, info.name, re.I):
                    dev = await BluetoothLEDevice.from_id_async(info.id)
                    if dev:
                        return dev
        except Exception as e:
            log("WARN", f"BLE lookup failed: {e}")
        return None

    def _status_name(self) -> str:
        from winrt.windows.devices.bluetooth import BluetoothConnectionStatus
        return "CONNECTED" if self.dev.connection_status == BluetoothConnectionStatus.CONNECTED else "DISCONNECTED"

    def _on_conn(self, sender, args):
        try:
            st, now = self._status_name(), time.monotonic()
            was = f" (was {self.status.lower()} {now - self.status_since:.1f} s)" if self.status_since else ""
            self.status, self.status_since = st, now
            if st == "CONNECTED":
                self.connected_at = now
            elif self.b.keys:
                self.b.keys.release_all()
            log("LINK", f"remote {st}{was}", forward=True)
            if _ahk:
                _ahk.post("link", st)
        except Exception as e:
            log("WARN", f"link event error: {e}")

    async def _session(self):
        if not self.maintain:
            return
        try:
            from winrt.windows.devices.bluetooth.genericattributeprofile import GattSession
            self.session = await GattSession.from_device_id_async(self.dev.bluetooth_device_id)
            self.session.maintain_connection = True
            log("BLE", f"GATT session held with maintain_connection=True "
                       f"(can_maintain={self.session.can_maintain_connection})", forward=True)
        except Exception as e:
            log("WARN", f"GATT session failed: {e}")

    def _request_params(self):
        if self.profile in ("", "default"):
            return
        try:
            from winrt.windows.devices.bluetooth import BluetoothLEPreferredConnectionParameters as P
            choice = {"balanced": P.balanced, "throughput": P.throughput_optimized,
                      "power": P.power_optimized}[self.profile]
            self.param_req = self.dev.request_preferred_connection_parameters(choice)
            log("BLE", f"requested '{self.profile}' connection parameters: {self.param_req.status.name}", forward=True)
        except KeyError:
            log("WARN", f"unknown LinkProfile '{self.profile}'")
        except Exception as e:
            log("WARN", f"connection-parameter request unavailable (needs Windows 11 22H2+): {e}")

    def _log_params(self, force=False):
        try:
            p = self.dev.get_connection_parameters()
            cur = (p.connection_interval, p.connection_latency, p.link_timeout)
            if force or cur != self._last_params:
                self._last_params = cur
                log("BLE", f"link parameters: interval {cur[0] * 1.25:.2f} ms, peripheral latency {cur[1]}, "
                           f"supervision timeout {cur[2] * 10} ms", forward=True)
        except Exception:
            pass  # older Windows, or link currently down

    def _start_watcher(self):
        try:
            from winrt.windows.devices.bluetooth.advertisement import (
                BluetoothLEAdvertisementWatcher, BluetoothLEScanningMode)
            w = BluetoothLEAdvertisementWatcher()
            w.scanning_mode = BluetoothLEScanningMode.ACTIVE
            w.add_received(self._on_adv)
            w.start()
            self.watcher = w
            log("BLE", "fast-reconnect scan running")
        except Exception as e:
            log("WARN", f"advertisement watcher failed: {e}")

    def _on_adv(self, sender, args):
        try:
            if self.dev and args.bluetooth_address == self.dev.bluetooth_address:
                now = time.monotonic()
                if now - self._adv_last > 1.0:
                    self._adv_last = now
                    log("LINK", "remote is ADVERTISING (it woke up and wants to reconnect)")
        except Exception:
            pass

    async def _find_battery(self):
        try:
            from winrt.windows.devices.bluetooth import BluetoothCacheMode
            res = await self.dev.get_gatt_services_async(BluetoothCacheMode.CACHED)
            for svc in res.services:
                if uuid_short(svc.uuid) == "180f":
                    cres = await svc.get_characteristics_async(BluetoothCacheMode.CACHED)
                    for ch in cres.characteristics:
                        if uuid_short(ch.uuid) == "2a19":
                            self.battery_char = ch
                            await self._keepalive(first=True)
                            return
        except Exception as e:
            log("WARN", f"battery service lookup failed: {e}")

    async def _keepalive(self, first=False):
        if not self.battery_char:
            return
        from winrt.windows.devices.bluetooth import BluetoothCacheMode
        from winrt.windows.devices.bluetooth.genericattributeprofile import GattCommunicationStatus
        t = time.perf_counter()
        try:
            r = await self.battery_char.read_value_async(BluetoothCacheMode.UNCACHED)
            ms = (time.perf_counter() - t) * 1000
            if r.status == GattCommunicationStatus.SUCCESS:
                pct = bytes(r.value)[0]
                if pct != self.battery:
                    self.battery = pct
                    log("BLE", f"battery {pct} %", forward=first)
                    if _ahk:
                        _ahk.post("battery", pct)
                if self.b.log_reports:
                    log("BLE", f"keep-alive read ok ({ms:.0f} ms)")
            else:
                log("BLE", f"keep-alive read: {r.status.name} after {ms:.0f} ms")
        except Exception as e:
            log("BLE", f"keep-alive read error: {e}")

    async def inspect_gatt(self):
        from winrt.windows.devices.bluetooth import BluetoothCacheMode
        from winrt.windows.devices.bluetooth.genericattributeprofile import GattCommunicationStatus
        log("GATT", "reading the GATT database Windows exposes to apps (uncached)...")
        try:
            res = await self.dev.get_gatt_services_async(BluetoothCacheMode.UNCACHED)
        except Exception as e:
            log("WARN", f"GATT services: {e}")
            return
        if res.status != GattCommunicationStatus.SUCCESS:
            log("GATT", f"GATT services: {res.status.name} (press a button to wake the remote and retry)")
            return
        saw_hid = False
        for svc in res.services:
            short = uuid_short(svc.uuid)
            saw_hid |= short == "1812"
            log("GATT", f"service {uuid_name(svc.uuid)}")
            try:
                cres = await svc.get_characteristics_async(BluetoothCacheMode.UNCACHED)
            except Exception as e:
                log("GATT", f"   characteristics: error {e}")
                continue
            if cres.status != GattCommunicationStatus.SUCCESS:
                hint = "   <- reserved by Windows' HID-over-GATT driver" if short == "1812" else ""
                log("GATT", f"   characteristics: {cres.status.name}{hint}")
                continue
            for ch in cres.characteristics:
                props = int(ch.characteristic_properties)
                flags = ",".join(n for bit, n in PROPS if props & bit)
                line = f"   char {uuid_name(ch.uuid)} [{flags}]"
                if props & 0x02:
                    try:
                        r = await ch.read_value_async(BluetoothCacheMode.UNCACHED)
                        if r.status == GattCommunicationStatus.SUCCESS:
                            line += "  = " + describe_value(ch.uuid, bytes(r.value))
                        else:
                            line += f"  (read: {r.status.name})"
                    except Exception as e:
                        line += f"  (read error: {e})"
                log("GATT", line)
        if not saw_hid:
            log("GATT", "HID service 0x1812 is not exposed to apps - Windows keeps it for its HID driver "
                        "(expected). Key reports are read via the HID class driver instead.")

    def close(self):
        for f in (lambda: self.watcher and self.watcher.stop(),
                  lambda: self.tok is not None and self.dev.remove_connection_status_changed(self.tok),
                  lambda: self.param_req and self.param_req.close(),
                  lambda: self.session and setattr(self.session, "maintain_connection", False),
                  lambda: self.session and self.session.close(),
                  lambda: self.dev and self.dev.close()):
            try:
                f()
            except Exception:
                pass


# ============================================================================ the bridge
class Bridge:
    def __init__(self, args, settings: Settings):
        self.args, self.s = args, settings
        self.matcher = RemoteMatcher(settings)
        self.stopping = False
        self.state = {"tv": 0, "running": 0, "serial": args.serial}
        self.adb = None
        self.keys = None
        self.scanner = None
        self.ble = BleLink(self)
        self.loop = None
        self.stop_evt = None
        self.last_report = 0.0
        addr = re.sub(r"[^0-9a-fA-F]", "", settings.get("Bridge", "BtAddress", ""))
        self.bt_addr = int(addr, 16) if len(addr) == 12 else None
        self.log_reports = args.inspect or settings.getbool("Bridge", "LogReports", False)

    # ---- delivery
    def can_send(self) -> bool:
        if self.args.force_adb:
            return True
        return _ahk is not None and self.state.get("tv") == 1 and self.state.get("running") == 1

    def deliver(self, target: str, down: bool, explicit: bool = False):
        t = (target or "").strip()
        if not t or t.lower() == "@none":
            return
        if t.startswith("@"):
            if down:
                if _ahk:
                    _ahk.post("special", t[1:])
                else:
                    log("INFO", f"special action {t} (handled by the host)")
            return
        if self.keys is None:
            return
        if not (explicit or self.can_send()):
            if down:
                log("INFO", f"{t}: Google TV is not running - ignored")
            return
        if t.lower().startswith("adb:"):
            if down:
                self.adb.shell_async(t[4:].strip())
            return
        kc = AdbSink.keycode(t)
        if not kc:
            if down:
                log("WARN", f"unknown key target '{t}' (use KEY_*, KEYCODE_* or a number)")
            return
        if explicit:
            self.adb.tap(kc)
        else:
            self.keys.edge(kc, down)

    # ---- HID callbacks (reader threads)
    def on_hid_state(self, info, status):
        note = ""
        if status == "denied":
            note = "  (keyboard-type collection owned by Windows' keyboard driver - AHK Raw Input handles it)"
        log("HID", f"{info['label']}: {status}{note}", forward=True)
        if _ahk:
            _ahk.post("hid", info["path"], status, info["label"])
        if status == "open" and self.bt_addr is None:
            a = bt_address_from_path(info["path"])
            if a:
                self.bt_addr = a
                log("INFO", f"remote Bluetooth address (from HID path): {fmt_addr(a)}")

    def on_hid_report(self, info, data: bytes, pressed):
        now = time.monotonic()
        dt = (now - self.last_report) * 1000 if self.last_report else 0.0
        self.last_report = now
        if self.log_reports:
            u = ",".join(sorted(pressed)) if pressed else ("-" if pressed is not None else "n/a")
            log("HID", f"{info['kind']:<16} +{dt:7.0f} ms  link {self.ble.uptime():>12}  "
                       f"[{data.hex(' ')}]  pressed={u}")

    def on_edge(self, info, token: str, down: bool):
        action, target = self.s.map.get(token.lower(), ("", ""))
        log("KEY", f"{'DOWN' if down else 'up  '} {token:<13} -> {action or '(not mapped)'} {target}")
        if _ahk:
            _ahk.post("key", token, 1 if down else 0, action, target, info["product"], info["path"])
        if action and (not self.args.inspect or self.args.force_adb):
            self.deliver(target, down)

    # ---- host commands (stdin)
    def stdin_loop(self):
        try:
            for raw in sys.stdin:
                line = raw.strip()
                if line:
                    self.command(line)
        except Exception as e:
            log("WARN", f"stdin error: {e}")
        log("INFO", "stdin closed - host is gone, exiting")
        self.request_stop()

    def command(self, line: str):
        parts = line.split()
        cmd = parts[0].lower()
        if cmd == "state":
            was_running = self.state.get("running")
            for kv in parts[1:]:
                k, _, v = kv.partition("=")
                self.state[k] = int(v) if v.isdigit() else v
            if self.keys and not self.state.get("running"):
                self.keys.release_all()
            if self.adb and self.state.get("running") and not was_running:
                self.adb.warm()                      # open the shell before the first key
        elif cmd == "key" and len(parts) >= 3:
            self.deliver(parts[1], parts[2] == "1")
        elif cmd == "tap" and len(parts) >= 2:
            self.deliver(" ".join(parts[1:]), True, explicit=True)
        elif cmd == "releaseall":
            if self.keys:
                self.keys.release_all()
        elif cmd == "reload":
            self.s.reload()
            self.matcher = RemoteMatcher(self.s)
            if self.keys:
                self.keys.configure(self.s)
            if self.scanner:
                self.scanner.reset()
            log("INFO", f"config reloaded ({len(self.s.map)} mapped tokens)", forward=True)
        elif cmd == "ping" and _ahk:
            _ahk.post("pong")
        elif cmd == "quit":
            log("INFO", "quit requested by host")
            self.request_stop()

    def request_stop(self):
        self.stopping = True
        if self.loop and self.stop_evt:
            self.loop.call_soon_threadsafe(self.stop_evt.set)

    # ---- main
    async def main(self):
        self.loop = asyncio.get_running_loop()
        self.stop_evt = asyncio.Event()
        if not self.args.inspect or self.args.force_adb:
            self.adb = AdbSink(self.args.adb, lambda: str(self.state.get("serial") or self.args.serial))
            self.keys = KeyEngine(self.adb, self.s)
        self.scanner = HidScanner(self)
        self.scanner.start()
        if _ahk:
            threading.Thread(target=self.stdin_loop, daemon=True, name="stdin").start()
            _ahk.post("hello", VERSION, os.getpid())
        if self.args.inspect:
            log("INFO", "INSPECT: press ONE button every ~5 s. Watch for LINK DISCONNECTED/ADVERTISING between "
                        "presses (= reconnect latency eats presses). Ctrl+C to quit.")
        ble_task = None if self.args.no_ble else asyncio.create_task(self.ble.run())
        while not self.stop_evt.is_set():
            try:
                await asyncio.wait_for(self.stop_evt.wait(), 2)
            except asyncio.TimeoutError:
                pass
            if _ahk and not _ahk.alive():
                log("INFO", "host window is gone - exiting")
                break
        self.stopping = True
        if ble_task:
            ble_task.cancel()

    def close(self):
        self.stopping = True
        self.ble.close()
        if self.keys:
            self.keys.release_all()
        if self.adb:
            self.adb.quit()
        if self.scanner:
            self.scanner.close()
        if _ahk:
            _ahk.post("bye")
            time.sleep(0.2)
        log("INFO", "bridge stopped")


def find_adb(s: Settings) -> str:
    roots = [s.get("Paths", "SdkRoot", ""), os.environ.get("ANDROID_SDK_ROOT", ""),
             os.environ.get("ANDROID_HOME", ""), os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk")]
    for r in roots:
        p = os.path.join(r, "platform-tools", "adb.exe") if r else ""
        if p and os.path.exists(p):
            return p
    return "adb"


def main():
    global _ahk
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="Chromecast Voice Remote -> Google TV bridge")
    ap.add_argument("--config", default=os.path.join(here, "..", "config.ini"))
    ap.add_argument("--ahk-hwnd", type=lambda x: int(x, 0), default=0)
    ap.add_argument("--adb", default="")
    ap.add_argument("--serial", default="")
    ap.add_argument("--inspect", action="store_true", help="diagnostics: GATT, link, live HID reports")
    ap.add_argument("--list", action="store_true", help="list all HID collections")
    ap.add_argument("--force-adb", action="store_true", help="send keys without the host")
    ap.add_argument("--no-ble", action="store_true", help="skip the BLE link keeper")
    args = ap.parse_args()
    if os.name != "nt":
        sys.exit("Windows only")
    settings = Settings(os.path.abspath(args.config))
    if args.list:
        list_hid(RemoteMatcher(settings))
        return
    args.adb = args.adb or find_adb(settings)
    args.serial = args.serial or f"emulator-{settings.getint('Emulator', 'ConsolePort', 5554)}"
    if args.ahk_hwnd:
        _ahk = AhkLink(args.ahk_hwnd)
    mode = "inspect" if args.inspect else ("host" if _ahk else "standalone")
    log("INFO", f"gtv_remote_bridge {VERSION} pid={os.getpid()} mode={mode} adb={args.adb} serial={args.serial}")
    if mode == "standalone" and not args.force_adb:
        log("INFO", "standalone without --force-adb: keys are decoded and logged, not sent")
    bridge = Bridge(args, settings)
    try:
        asyncio.run(bridge.main())
    except KeyboardInterrupt:
        log("INFO", "Ctrl+C")
    finally:
        bridge.close()
        sys.stdout.flush()
        os._exit(0)


if __name__ == "__main__":
    main()