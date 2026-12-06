#!/usr/bin/env python3
"""
remote_bridge.py - Chromecast Voice Remote diagnostics + HID -> adb bridge for Google TV Host
(Windows 11, 64-bit Python 3.10+).

Modes
  --diag    Inspect: the remote's HID collections, every report (press/release + raw bytes),
            Bluetooth LE link state with timestamps, GATT services, PnP ID (VID/PID), battery,
            and a HID-over-GATT subscription attempt (shows Windows' reservation of 0x1812).
  --bridge  Service: HID reports -> [RemoteMap] -> 'input keyevent KEYCODE_*' through ONE
            persistent 'adb shell'. Special targets (@ToggleMode, @VolumeUp, ...) and every event
            are forwarded to AutoHotkey (WM_COPYDATA). Keeps the BLE link alive.

Standard library only. Optional: pip install bleak   (link monitor + keep-alive + GATT inspection)
"""
import argparse
import asyncio
import ctypes
import ctypes.wintypes as wt
import json
import re
import subprocess
import sys
import threading
import time
from ctypes import (POINTER, Structure, byref, c_char_p, c_int, c_size_t, c_ubyte, c_ulong, c_void_p,
                    create_string_buffer, create_unicode_buffer, sizeof, wstring_at)

if sys.platform != "win32":
    sys.exit("Windows only")

# ----------------------------------------------------------------------------- logging
_plock = threading.Lock()


def ts():
    t = time.time()
    return time.strftime("%H:%M:%S", time.localtime(t)) + ".%03d" % int((t % 1) * 1000)


def log(kind, msg):
    with _plock:
        print(f"[{ts()}] {kind:<5} {msg}", flush=True)


# ----------------------------------------------------------------------------- Win32 / HID
KERNEL32 = ctypes.WinDLL("kernel32", use_last_error=True)
USER32 = ctypes.WinDLL("user32", use_last_error=True)
HID = ctypes.WinDLL("hid", use_last_error=True)
SETUPAPI = ctypes.WinDLL("setupapi", use_last_error=True)
OLE32 = ctypes.WinDLL("ole32", use_last_error=True)


class GUID(Structure):
    _fields_ = [("Data1", wt.DWORD), ("Data2", wt.WORD), ("Data3", wt.WORD), ("Data4", c_ubyte * 8)]


class SP_DEVICE_INTERFACE_DATA(Structure):
    _fields_ = [("cbSize", wt.DWORD), ("InterfaceClassGuid", GUID), ("Flags", wt.DWORD), ("Reserved", c_size_t)]


class HIDD_ATTRIBUTES(Structure):
    _fields_ = [("Size", wt.ULONG), ("VendorID", wt.USHORT), ("ProductID", wt.USHORT), ("VersionNumber", wt.USHORT)]


class HIDP_CAPS(Structure):
    _fields_ = [("Usage", wt.USHORT), ("UsagePage", wt.USHORT),
                ("InputReportByteLength", wt.USHORT), ("OutputReportByteLength", wt.USHORT),
                ("FeatureReportByteLength", wt.USHORT), ("Reserved", wt.USHORT * 17),
                ("NumberLinkCollectionNodes", wt.USHORT),
                ("NumberInputButtonCaps", wt.USHORT), ("NumberInputValueCaps", wt.USHORT),
                ("NumberInputDataIndices", wt.USHORT),
                ("NumberOutputButtonCaps", wt.USHORT), ("NumberOutputValueCaps", wt.USHORT),
                ("NumberOutputDataIndices", wt.USHORT),
                ("NumberFeatureButtonCaps", wt.USHORT), ("NumberFeatureValueCaps", wt.USHORT),
                ("NumberFeatureDataIndices", wt.USHORT)]


class USAGE_AND_PAGE(Structure):
    _fields_ = [("Usage", wt.USHORT), ("UsagePage", wt.USHORT)]


class OVERLAPPED(Structure):
    _fields_ = [("Internal", c_size_t), ("InternalHigh", c_size_t), ("Offset", wt.DWORD),
                ("OffsetHigh", wt.DWORD), ("hEvent", c_void_p)]


class COPYDATASTRUCT(Structure):
    _fields_ = [("dwData", c_size_t), ("cbData", wt.DWORD), ("lpData", c_void_p)]


KERNEL32.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, c_void_p, wt.DWORD, wt.DWORD, c_void_p]
KERNEL32.CreateFileW.restype = c_void_p
KERNEL32.CloseHandle.argtypes = [c_void_p]
KERNEL32.ReadFile.argtypes = [c_void_p, c_void_p, wt.DWORD, POINTER(wt.DWORD), c_void_p]
KERNEL32.GetOverlappedResult.argtypes = [c_void_p, c_void_p, POINTER(wt.DWORD), wt.BOOL]
KERNEL32.WaitForSingleObject.argtypes = [c_void_p, wt.DWORD]
KERNEL32.WaitForSingleObject.restype = wt.DWORD
KERNEL32.CreateEventW.argtypes = [c_void_p, wt.BOOL, wt.BOOL, wt.LPCWSTR]
KERNEL32.CreateEventW.restype = c_void_p
KERNEL32.ResetEvent.argtypes = [c_void_p]
KERNEL32.CancelIoEx.argtypes = [c_void_p, c_void_p]
HID.HidD_GetAttributes.argtypes = [c_void_p, POINTER(HIDD_ATTRIBUTES)]
HID.HidD_GetProductString.argtypes = [c_void_p, c_void_p, wt.ULONG]
HID.HidD_GetPreparsedData.argtypes = [c_void_p, POINTER(c_void_p)]
HID.HidD_FreePreparsedData.argtypes = [c_void_p]
HID.HidP_GetCaps.argtypes = [c_void_p, POINTER(HIDP_CAPS)]
HID.HidP_GetCaps.restype = c_ulong
HID.HidP_GetButtonCaps.argtypes = [c_int, c_void_p, POINTER(wt.USHORT), c_void_p]
HID.HidP_GetButtonCaps.restype = c_ulong
HID.HidP_MaxUsageListLength.argtypes = [c_int, wt.USHORT, c_void_p]
HID.HidP_MaxUsageListLength.restype = c_ulong
HID.HidP_GetUsagesEx.argtypes = [c_int, wt.USHORT, POINTER(USAGE_AND_PAGE), POINTER(c_ulong), c_void_p, c_char_p, c_ulong]
HID.HidP_GetUsagesEx.restype = c_ulong
SETUPAPI.SetupDiGetClassDevsW.argtypes = [POINTER(GUID), wt.LPCWSTR, c_void_p, wt.DWORD]
SETUPAPI.SetupDiGetClassDevsW.restype = c_void_p
SETUPAPI.SetupDiEnumDeviceInterfaces.argtypes = [c_void_p, c_void_p, POINTER(GUID), wt.DWORD, POINTER(SP_DEVICE_INTERFACE_DATA)]
SETUPAPI.SetupDiGetDeviceInterfaceDetailW.argtypes = [c_void_p, POINTER(SP_DEVICE_INTERFACE_DATA), c_void_p, wt.DWORD, POINTER(wt.DWORD), c_void_p]
SETUPAPI.SetupDiDestroyDeviceInfoList.argtypes = [c_void_p]
OLE32.CLSIDFromString.argtypes = [wt.LPCWSTR, POINTER(GUID)]
USER32.SendMessageTimeoutW.argtypes = [c_void_p, wt.UINT, c_size_t, c_void_p, wt.UINT, wt.UINT, POINTER(c_size_t)]
USER32.IsWindow.argtypes = [c_void_p]

INVALID = c_void_p(-1).value
HIDP_SUCCESS = 0x00110000
GUID_HID = GUID()
OLE32.CLSIDFromString("{4D1E55B2-F16F-11CF-88CB-001111000030}", byref(GUID_HID))

# Linux input key names (AHK [RemoteMap] targets) -> Android keycodes
KEYCODES = {
    "KEY_UP": "KEYCODE_DPAD_UP", "KEY_DOWN": "KEYCODE_DPAD_DOWN", "KEY_LEFT": "KEYCODE_DPAD_LEFT",
    "KEY_RIGHT": "KEYCODE_DPAD_RIGHT", "KEY_ENTER": "KEYCODE_DPAD_CENTER", "KEY_SELECT": "KEYCODE_DPAD_CENTER",
    "KEY_BACK": "KEYCODE_BACK", "KEY_HOME": "KEYCODE_HOME", "KEY_HOMEPAGE": "KEYCODE_HOME",
    "KEY_MENU": "KEYCODE_MENU", "KEY_SEARCH": "KEYCODE_SEARCH", "KEY_POWER": "KEYCODE_POWER",
    "KEY_PLAYPAUSE": "KEYCODE_MEDIA_PLAY_PAUSE", "KEY_PLAY": "KEYCODE_MEDIA_PLAY", "KEY_PAUSE": "KEYCODE_MEDIA_PAUSE",
    "KEY_STOP": "KEYCODE_MEDIA_STOP", "KEY_NEXTSONG": "KEYCODE_MEDIA_NEXT", "KEY_PREVIOUSSONG": "KEYCODE_MEDIA_PREVIOUS",
    "KEY_REWIND": "KEYCODE_MEDIA_REWIND", "KEY_FASTFORWARD": "KEYCODE_MEDIA_FAST_FORWARD",
    "KEY_VOLUMEUP": "KEYCODE_VOLUME_UP", "KEY_VOLUMEDOWN": "KEYCODE_VOLUME_DOWN", "KEY_MUTE": "KEYCODE_VOLUME_MUTE",
    "KEY_INFO": "KEYCODE_INFO", "KEY_TV": "KEYCODE_TV", "KEY_CHANNELUP": "KEYCODE_CHANNEL_UP",
    "KEY_CHANNELDOWN": "KEYCODE_CHANNEL_DOWN", "KEY_ESC": "KEYCODE_ESCAPE",
}


def hid_paths():
    hset = SETUPAPI.SetupDiGetClassDevsW(byref(GUID_HID), None, None, 0x12)   # PRESENT | DEVICEINTERFACE
    if not hset or hset == INVALID:
        return []
    out = []
    try:
        idx = 0
        while True:
            idata = SP_DEVICE_INTERFACE_DATA()
            idata.cbSize = sizeof(idata)
            if not SETUPAPI.SetupDiEnumDeviceInterfaces(hset, None, byref(GUID_HID), idx, byref(idata)):
                break
            idx += 1
            need = wt.DWORD(0)
            SETUPAPI.SetupDiGetDeviceInterfaceDetailW(hset, byref(idata), None, 0, byref(need), None)
            if not need.value:
                continue
            buf = create_string_buffer(need.value)
            ctypes.cast(buf, POINTER(wt.DWORD))[0] = 8                      # cbSize (x64)
            if SETUPAPI.SetupDiGetDeviceInterfaceDetailW(hset, byref(idata), buf, need, None, None):
                out.append(wstring_at(ctypes.addressof(buf) + 4))
    finally:
        SETUPAPI.SetupDiDestroyDeviceInfoList(hset)
    return out


class Collection:
    """One HID top-level collection of the remote (keyboard / consumer / vendor ...)."""

    def __init__(self, path):
        self.path = path
        m = re.search(r"&Col(\d+)", path, re.I)
        self.col = m.group(1) if m else "?"
        self.vid = self.pid = 0
        self.product = ""
        self.pp = None
        self.caps = None
        self.uses_ids = False
        self.max_usages = 0
        self.keys_per_report = 0
        self.readable = None

    @property
    def kind(self):
        if not self.caps:
            return "?"
        pg, u = self.caps.UsagePage, self.caps.Usage
        if (pg, u) == (1, 6):
            return "keyboard"
        if (pg, u) == (0x0C, 1):
            return "consumer"
        if (pg, u) == (1, 0x80):
            return "system"
        if pg >= 0xFF00:
            return f"vendor {pg:04X}:{u:04X}"
        return f"{pg:02X}:{u:04X}"

    def probe(self):
        h = KERNEL32.CreateFileW(self.path, 0, 3, None, 3, 0, None)          # zero access: attributes only
        if not h or h == INVALID:
            return False
        try:
            a = HIDD_ATTRIBUTES()
            a.Size = sizeof(a)
            if not HID.HidD_GetAttributes(h, byref(a)):
                return False
            self.vid, self.pid = a.VendorID, a.ProductID
            b = create_unicode_buffer(128)
            if HID.HidD_GetProductString(h, b, 256):
                self.product = b.value
            pp = c_void_p()
            if HID.HidD_GetPreparsedData(h, byref(pp)) and pp.value:
                self.pp = pp
                caps = HIDP_CAPS()
                if HID.HidP_GetCaps(pp, byref(caps)) == HIDP_SUCCESS:
                    self.caps = caps
                    self.max_usages = HID.HidP_MaxUsageListLength(0, 0, pp)
                    self._button_caps()
        finally:
            KERNEL32.CloseHandle(h)
        return True

    def _button_caps(self):
        n = wt.USHORT(self.caps.NumberInputButtonCaps)
        if not n.value:
            return
        buf = create_string_buffer(72 * n.value)                              # HIDP_BUTTON_CAPS[]
        if HID.HidP_GetButtonCaps(0, buf, byref(n), self.pp) != HIDP_SUCCESS:
            return
        for i in range(n.value):
            o = i * 72
            if buf.raw[o + 2]:                                                 # ReportID
                self.uses_ids = True
            self.keys_per_report = max(self.keys_per_report, int.from_bytes(buf.raw[o + 16:o + 18], "little"))


class Reader(threading.Thread):
    """Reads one collection with overlapped I/O and turns reports into press/release events."""

    def __init__(self, col, on_event, on_report, stop):
        super().__init__(daemon=True, name=f"hid-col{col.col}")
        self.col, self.on_event, self.on_report, self.stop = col, on_event, on_report, stop
        self.state = {}

    def run(self):
        col = self.col
        while not self.stop.is_set():
            h = KERNEL32.CreateFileW(col.path, 0x80000000, 3, None, 3, 0x40000000, None)   # READ, OVERLAPPED
            if not h or h == INVALID:
                err = ctypes.get_last_error()
                if err == 5:
                    log("HID", f"Col{col.col} {col.kind}: Windows holds this collection exclusively - its keys "
                               f"arrive through the AutoHotkey raw-input path instead (normal for keyboard-type collections)")
                    return
                log("HID", f"Col{col.col} {col.kind}: open failed (error {err}) - retrying")
                self.stop.wait(2.0)
                continue
            col.readable = True
            ev = KERNEL32.CreateEventW(None, True, False, None)
            ov = OVERLAPPED()
            ov.hEvent = ev
            n_len = col.caps.InputReportByteLength if col.caps else 64
            buf = create_string_buffer(n_len)
            log("HID", f"Col{col.col} {col.kind}: reading ({n_len}-byte reports)")
            try:
                while not self.stop.is_set():
                    KERNEL32.ResetEvent(ev)
                    got = wt.DWORD(0)
                    ok = KERNEL32.ReadFile(h, buf, n_len, byref(got), byref(ov))
                    if not ok:
                        err = ctypes.get_last_error()
                        if err != 997:                                         # ERROR_IO_PENDING
                            log("HID", f"Col{col.col}: read error {err} (remote away?) - reopening")
                            break
                        while not self.stop.is_set():
                            if KERNEL32.WaitForSingleObject(ev, 250) == 0:
                                break
                        if self.stop.is_set():
                            KERNEL32.CancelIoEx(h, byref(ov))
                            break
                        if not KERNEL32.GetOverlappedResult(h, byref(ov), byref(got), False):
                            log("HID", f"Col{col.col}: read failed ({ctypes.get_last_error()}) - reopening")
                            break
                    data = buf.raw[:got.value]
                    if data:
                        self._handle(data)
            finally:
                KERNEL32.CloseHandle(h)
                KERNEL32.CloseHandle(ev)
            col.readable = False
            self.stop.wait(1.0)

    def _handle(self, data):
        col = self.col
        self.on_report(col, data)
        if not col.pp:
            return
        n = max(col.max_usages, 1)
        arr = (USAGE_AND_PAGE * n)()
        ln = c_ulong(n)
        if HID.HidP_GetUsagesEx(0, 0, arr, byref(ln), col.pp, data, len(data)) != HIDP_SUCCESS:
            return
        now = {f"hid:{arr[i].UsagePage:02X}:{arr[i].Usage:04X}" for i in range(ln.value) if arr[i].Usage}
        key = data[0] if col.uses_ids else 0
        prev = self.state.get(key, set())
        for t in sorted(now - prev):
            self.on_event(col, t, True, data)
        for t in sorted(prev - now):
            self.on_event(col, t, False, data)
        self.state[key] = now


# ----------------------------------------------------------------------------- adb
class AdbShell:
    """One persistent 'adb shell'; each key is a line written to its stdin."""

    def __init__(self, adb, serial):
        self.adb, self.serial = adb, serial
        self.p = None
        self.lock = threading.Lock()
        self.last_spawn = 0.0

    def alive(self):
        return self.p is not None and self.p.poll() is None

    def _spawn(self):
        if time.time() - self.last_spawn < 1.0:
            return False
        self.last_spawn = time.time()
        try:
            self.p = subprocess.Popen([self.adb, "-s", self.serial, "shell"], stdin=subprocess.PIPE,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                      creationflags=0x08000000)              # CREATE_NO_WINDOW
            time.sleep(0.15)
            if self.alive():
                log("ADB", f"shell attached to {self.serial}")
                return True
        except OSError as e:
            log("ADB", f"cannot start adb ({self.adb}): {e}")
        self.p = None
        return False

    def send(self, line):
        with self.lock:
            for _ in range(2):
                if not self.alive() and not self._spawn():
                    continue
                try:
                    self.p.stdin.write((line + "\n").encode())
                    self.p.stdin.flush()
                    return True
                except (OSError, ValueError):
                    self.p = None
        log("ADB", f"not delivered (emulator offline?): {line}")
        return False

    def keyevent(self, code):
        return self.send("input keyevent " + code)

    def close(self):
        if self.p:
            try:
                self.p.kill()
            except OSError:
                pass


# ----------------------------------------------------------------------------- AutoHotkey link
class AhkLink:
    MAGIC = 0x47545648                                                         # "GTVH"

    def __init__(self, hwnd):
        self.hwnd = hwnd

    def alive(self):
        return bool(self.hwnd) and bool(USER32.IsWindow(self.hwnd))

    def send(self, *fields):
        if not self.hwnd:
            return
        s = "\t".join(str(f) for f in fields)
        buf = create_unicode_buffer(s)
        cds = COPYDATASTRUCT(self.MAGIC, sizeof(buf), ctypes.cast(buf, c_void_p))
        res = c_size_t()
        USER32.SendMessageTimeoutW(self.hwnd, 0x004A, 0, byref(cds), 0x0002, 400, byref(res))  # SMTO_ABORTIFHUNG


# ----------------------------------------------------------------------------- BLE (optional)
def fmt_addr(a):
    return ":".join(f"{(a >> (8 * i)) & 0xFF:02X}" for i in range(5, -1, -1))


async def inspect_gatt(client):
    try:
        pnp = await client.read_gatt_char("00002a50-0000-1000-8000-00805f9b34fb")
        log("GATT", f"PnP ID: source={pnp[0]} VID=0x{int.from_bytes(pnp[1:3], 'little'):04X} "
                    f"PID=0x{int.from_bytes(pnp[3:5], 'little'):04X} version=0x{int.from_bytes(pnp[5:7], 'little'):04X}")
    except Exception as e:
        log("GATT", f"PnP ID not readable: {e}")
    for svc in client.services:
        log("GATT", f"service {svc.uuid}  {svc.description}")
        for ch in svc.characteristics:
            log("GATT", f"    char {ch.uuid} [{','.join(ch.properties)}] {ch.description}")
    hid = client.services.get_service("00001812-0000-1000-8000-00805f9b34fb")
    if not hid:
        log("GATT", "no HID service found (not a HID-over-GATT device?)")
        return
    for ch in hid.characteristics:
        if not ch.uuid.startswith("00002a4d"):
            continue
        try:
            await client.start_notify(ch, lambda c, d: log("GATT", f"HID report via GATT (!): {d.hex(' ')}"))
            log("GATT", f"subscribed to HID Report handle {ch.handle} - unexpected but excellent")
        except Exception as e:
            log("GATT", f"HID Report handle {ch.handle}: {e}")
            log("GATT", "   ^ Windows reserves the HID service (0x1812) for its own driver; applications cannot read")
            log("GATT", "     or subscribe. This is why the bridge reads reports through the HID stack instead.")


async def read_battery(client, state):
    try:
        data = await client.read_gatt_char("00002a19-0000-1000-8000-00805f9b34fb")
        state["battery"] = int(data[0])
        return int(data[0])
    except Exception as e:
        log("BLE", f"battery read failed: {e}")
        return None


async def ble_task(args, state, stop):
    try:
        from bleak import BleakClient, BleakScanner
    except ImportError:
        log("BLE", "bleak is not installed (pip install bleak) - no link monitor / keep-alive; HID bridge still works")
        return
    BluetoothLEDevice = None
    for ns in ("winrt", "bleak_winrt"):
        try:
            mod_b = __import__(f"{ns}.windows.devices.bluetooth", fromlist=["BluetoothLEDevice", "BluetoothConnectionStatus"])
            mod_e = __import__(f"{ns}.windows.devices.enumeration", fromlist=["DeviceInformation"])
            BluetoothLEDevice = mod_b.BluetoothLEDevice
            BluetoothConnectionStatus = mod_b.BluetoothConnectionStatus
            DeviceInformation = mod_e.DeviceInformation
            break
        except ImportError:
            continue

    addr, wdev = None, None
    if BluetoothLEDevice:
        try:
            sel = BluetoothLEDevice.get_device_selector_from_pairing_state(True)
            infos = await DeviceInformation.find_all_async(sel)
            for info in infos:
                nm = info.name or ""
                if args.name.lower() in nm.lower():
                    d = await BluetoothLEDevice.from_id_async(info.id)
                    if d is not None:
                        wdev, addr = d, fmt_addr(d.bluetooth_address)
                        log("BLE", f"paired remote: '{nm}' {addr}")
                        break
        except Exception as e:
            log("BLE", f"paired-device lookup failed: {e}")
    if wdev is not None:
        def on_status(sender, _args):
            st = "CONNECTED" if sender.connection_status == BluetoothConnectionStatus.CONNECTED else "DISCONNECTED"
            state["ble"] = st.lower()
            log("BLE", f"link {st}")
        try:
            wdev.add_connection_status_changed(on_status)
            cur = wdev.connection_status == BluetoothConnectionStatus.CONNECTED
            state["ble"] = "connected" if cur else "disconnected"
            log("BLE", f"link is {'CONNECTED' if cur else 'DISCONNECTED'} right now")
        except Exception as e:
            log("BLE", f"status events unavailable: {e}")
    if addr is None:
        log("BLE", f"no paired device named like '{args.name}' - scanning 6 s ...")
        try:
            for d in await BleakScanner.discover(timeout=6.0):
                if d.name and args.name.lower() in d.name.lower():
                    addr = d.address
                    log("BLE", f"found advertising: {d.name} {addr}")
                    break
        except Exception as e:
            log("BLE", f"scan failed: {e}")
    if addr is None:
        log("BLE", "remote not found over BLE (is it paired and awake?) - link monitor off")
        return
    if args.no_keepalive and not args.diag:
        return

    inspected = False
    while not stop.is_set():
        try:
            def on_dc(_c):
                log("BLE", "GATT session dropped (remote went to sleep or link lost)")
            async with BleakClient(addr, disconnected_callback=on_dc, timeout=10.0) as client:
                log("BLE", f"GATT session up - keep-alive active (battery read every {args.battery_interval:g} s)")
                state["ble"] = "connected"
                if args.diag and not inspected:
                    await inspect_gatt(client)
                    inspected = True
                b = await read_battery(client, state)
                if b is not None:
                    log("BLE", f"battery {b}%")
                while not stop.is_set() and client.is_connected:
                    await asyncio.sleep(args.battery_interval)
                    if client.is_connected:
                        await read_battery(client, state)
        except Exception as e:
            log("BLE", f"session: {e} - retrying")
            await asyncio.sleep(3.0)


# ----------------------------------------------------------------------------- the bridge
class Bridge:
    def __init__(self, args):
        self.args = args
        self.vid, self.pid = int(args.vid, 16), int(args.pid, 16)
        self.stop = threading.Event()
        self.readers = {}
        self.state = {"ble": "n/a"}
        self.ahk = AhkLink(args.hwnd)
        self.adb = AdbShell(args.adb, args.serial) if args.bridge else None
        self.tokens, self.keycodes = {}, dict(KEYCODES)
        self.action_state = {}
        self._load_map()

    def _load_map(self):
        if not self.args.map:
            return
        try:
            with open(self.args.map, encoding="utf-8") as f:
                m = json.load(f)
            self.tokens = {k.lower(): v for k, v in m.get("tokens", {}).items()}
            self.keycodes.update(m.get("keycodes", {}))
            log("MAP", f"{len(self.tokens)} tokens loaded from {self.args.map}")
        except Exception as e:
            log("MAP", f"mapping not loaded ({e}) - events are shown but not injected")

    def rescan(self):
        for path in hid_paths():
            if path in self.readers:
                continue
            col = Collection(path)
            if not col.probe() or (col.vid, col.pid) != (self.vid, self.pid):
                continue
            log("HID", f"remote collection Col{col.col}: {col.kind:<18} product='{col.product}' "
                       f"report={col.caps.InputReportByteLength if col.caps else '?'}B "
                       f"report-ids={'yes' if col.uses_ids else 'no'} max-keys-per-report={col.keys_per_report}")
            r = Reader(col, self.on_event, self.on_report, self.stop)
            self.readers[path] = r
            r.start()

    def on_report(self, col, data):
        if self.args.raw:
            log("RAW", f"Col{col.col} {data.hex(' ')}")

    def on_event(self, col, token, down, data):
        m = self.tokens.get(token.lower())
        mapped = f"{m['action']} => {m['target']}" if m else "(not mapped - assign it in the Remote inspector)"
        log("KEY", f"{'press  ' if down else 'release'} {token:<14} Col{col.col} {col.kind:<10} raw={data.hex(' ')}  {mapped}")
        self.ahk.send("evt", token, int(down), f"bridge Col{col.col} {col.product or ''}".strip())
        if not self.args.bridge or not m:
            return
        action, target = m["action"], m["target"]
        if self.action_state.get(action, False) == down:
            return                                                             # duplicate edge
        self.action_state[action] = down
        if target in ("", "@None"):
            return
        if target.startswith("@"):
            if down:
                self.ahk.send("act", target)                                   # AHK: mode toggle, TV volume, ...
            return
        if target.startswith("adb:"):
            if down:
                self.adb.send(target[4:])
            return
        if down:
            self.adb.keyevent(self.keycodes.get(target, target))

    def send_status(self):
        opened = sum(1 for r in self.readers.values() if r.col.readable)
        self.ahk.send("st", f"hid={opened}/{len(self.readers)}", f"ble={self.state.get('ble', 'n/a')}",
                      f"battery={self.state.get('battery', '?')}",
                      f"adb={'ok' if (self.adb and self.adb.alive()) else 'down'}")

    async def run(self):
        a = self.args
        log("SYS", f"{'DIAGNOSTIC' if a.diag else 'BRIDGE'} mode - remote VID 0x{self.vid:04X} PID 0x{self.pid:04X}"
                   f"{'  (adb -s ' + a.serial + ')' if a.bridge else ''}")
        if a.diag:
            log("SYS", "Test: press ONE button, wait 10 s, press ONE button again. Watch for 'link DISCONNECTED' lines")
            log("SYS", "      between presses, and whether the first press after a pause produces a KEY line.")
        self.rescan()
        if not self.readers:
            log("HID", "no HID collection with that VID/PID is present right now (remote asleep/unpaired?) - waiting")
        ble = asyncio.create_task(ble_task(a, self.state, self.stop))
        last_scan = last_status = time.time()
        try:
            while not self.stop.is_set():
                now = time.time()
                if self.ahk.hwnd and not self.ahk.alive():
                    log("SYS", "AutoHotkey host window is gone - exiting")
                    break
                if now - last_scan > 5:
                    self.rescan()
                    last_scan = now
                if now - last_status > 5:
                    self.send_status()
                    last_status = now
                await asyncio.sleep(0.5)
        finally:
            self.stop.set()
            ble.cancel()
            if self.adb:
                self.adb.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--diag", action="store_true", help="diagnostics only (no injection)")
    ap.add_argument("--bridge", action="store_true", help="service mode: inject via adb")
    ap.add_argument("--vid", default="18d1")
    ap.add_argument("--pid", default="9450")
    ap.add_argument("--name", default="Chromecast", help="Bluetooth name fragment (for the link monitor)")
    ap.add_argument("--map", default="", help="mapping.json written by the AutoHotkey host")
    ap.add_argument("--hwnd", type=int, default=0, help="AutoHotkey host window (WM_COPYDATA target)")
    ap.add_argument("--adb", default="adb")
    ap.add_argument("--serial", default="emulator-5554")
    ap.add_argument("--no-keepalive", action="store_true")
    ap.add_argument("--battery-interval", type=float, default=8.0)
    ap.add_argument("--raw", action="store_true", help="print every raw report")
    args = ap.parse_args()
    if not args.bridge:
        args.diag = True
    try:
        asyncio.run(Bridge(args).run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()