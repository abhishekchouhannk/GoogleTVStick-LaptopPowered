; lib\Remote.ahk - Chromecast Voice Remote (Bluetooth HID) -> Google TV, without touching Windows focus.
class Remote {
    static Enabled := true
    static Present := false
    static InspectAll := false
    static Devices := Map()
    static History := []
    static _vkMap := Map()           ; vk -> action
    static _hidMap := Map()          ; "HID:0C:0223" -> action
    static _blockNames := Map()      ; AHK key name -> true
    static _blockedVk := Map()       ; "vk|ext" -> true
    static _created := Map()
    static _blocking := false
    static _blockFn := ""
    static _held := Map()
    static _hidState := Map()
    static _pre := Map()
    static _volAt := 0
    static _modeAt := 0
    static _errs := 0

    static LINUX := Map(
        "DPAD_UP", 103, "DPAD_DOWN", 108, "DPAD_LEFT", 105, "DPAD_RIGHT", 106, "DPAD_CENTER", 353,
        "ENTER", 28, "BACK", 158, "HOME", 172, "MENU", 139, "SEARCH", 217,
        "VOLUME_UP", 115, "VOLUME_DOWN", 114, "MUTE", 113, "POWER", 116,
        "PLAY_PAUSE", 164, "PLAY", 207, "PAUSE", 119, "STOP", 166, "NEXT", 163, "PREVIOUS", 165,
        "REWIND", 168, "FAST_FORWARD", 208
    )
    static ANDROID := Map(
        "MUTE", "VOLUME_MUTE", "PLAY_PAUSE", "MEDIA_PLAY_PAUSE", "PLAY", "MEDIA_PLAY", "PAUSE", "MEDIA_PAUSE",
        "STOP", "MEDIA_STOP", "NEXT", "MEDIA_NEXT", "PREVIOUS", "MEDIA_PREVIOUS", "REWIND", "MEDIA_REWIND",
        "FAST_FORWARD", "MEDIA_FAST_FORWARD"
    )
    static AHKKEY := Map("DPAD_UP", "Up", "DPAD_DOWN", "Down", "DPAD_LEFT", "Left", "DPAD_RIGHT", "Right",
        "DPAD_CENTER", "Enter", "ENTER", "Enter", "BACK", "Escape")

    static Init() {
        this.Enabled := Config.Bool("Remote", "Enabled", true)
        this._blockFn := (*) => 0
        this._LoadMaps()
        this._RegisterRawInput()
        OnMessage(0x00FF, ObjBindMethod(this, "_OnInput"))          ; WM_INPUT
        OnMessage(0x00FE, ObjBindMethod(this, "_OnDeviceChange"))   ; WM_INPUT_DEVICE_CHANGE
        this.Rescan()
    }

    static Shutdown() {
        this.ReleaseAll()
        this.Enabled := false
        this.Update()
    }

    static SetEnabled(on) {
        this.Enabled := on
        Config.Set("Remote", "Enabled", on ? 1 : 0)
        if !on
            this.ReleaseAll()
        this.Update()
    }

    ; Turns key capture on/off depending on: enabled, remote present, TV mode.
    static Update(*) {
        want := this.Enabled && this.Present && App.Mode = "tv"
        if (want = this._blocking)
            return
        for name in this._blockNames {
            try {
                if want {
                    Hotkey("*" name, this._blockFn, "On")
                    this._created[name] := true
                } else if this._created.Has(name) {
                    Hotkey("*" name, "Off")
                }
            } catch as e {
                Logger.Warn("Remote: hotkey '" name "': " e.Message)
            }
        }
        this._blocking := want
        Logger.Info("Remote key capture " (want ? "ON" : "OFF"))
    }

    static ReleaseAll() {
        for code in this._held
            EmuInject.Key(code, 0, "")
        this._held := Map()
    }

    static Rescan(*) {
        this.Devices := Map()
        this._pre := Map()
        n := 0
        DllCall("GetRawInputDeviceList", "ptr", 0, "uint*", &n, "uint", 16)
        present := false
        if n {
            list := Buffer(n * 16, 0)
            n := DllCall("GetRawInputDeviceList", "ptr", list, "uint*", &n, "uint", 16)
            Loop n {
                h := NumGet(list, (A_Index - 1) * 16, "ptr"), type := NumGet(list, (A_Index - 1) * 16 + 8, "uint")
                d := this._Describe(h, type)
                this.Devices[h] := d
                if d.IsRemote
                    present := true
            }
        }
        this.Present := present
        Logger.Info("Remote scan: " (present ? "remote FOUND" : "remote not found") " (" n " raw input devices)")
        if !present
            this.ReleaseAll()
        this.Update()
    }

    ; ---------- actions ----------
    static Exec(act, up) {
        switch act, false {
            case "NONE":
                return
            case "MODE_TOGGLE", "POWER_TOGGLE":
                if (!up && A_TickCount - this._modeAt > Config.Int("Remote", "ModeToggleDebounceMs", 3000)) {
                    this._modeAt := A_TickCount
                    SetTimer(() => App.ToggleMode(), -10)
                }
                return
            case "FOCUS_TOGGLE":
                if !up
                    SetTimer(() => Isolation.ToggleFocus(), -10)
                return
            case "START_TV":
                if (!up && Emulator.State = "stopped")
                    SetTimer(() => App.Start(), -10)
                return
            case "VOLUME_UP", "VOLUME_DOWN", "MUTE":
                tgt := StrLower(Config.Get("Remote", "VolumeTarget", "tv"))
                if ((tgt = "tv" || tgt = "both") && !up)
                    this._TvVolume(act)
                if (tgt = "android" || tgt = "both")
                    this._Linux(this.LINUX[act], up, act)
                return
        }
        code := this._LinuxCode(act)
        if code
            this._Linux(code, up, act)
        else
            Logger.Warn("Remote: unknown action '" act "'")
    }

    static Test(*) {
        this.Exec("DPAD_RIGHT", false)
        SetTimer(() => Remote.Exec("DPAD_RIGHT", true), -80)
        TrayTip("Sent DPAD_RIGHT to Google TV via " Config.Get("Remote", "InjectMode", "console"), "Google TV Host", "Iconi")
    }

    ; ---------- diagnostics ----------
    static Inspect(*) {
        s := "Remote: " (this.Present ? "present" : "NOT FOUND") "   |   capture: " (this._blocking ? "ON" : "off")
           . "   |   inspect all keyboards: " (this.InspectAll ? "on" : "off") "`n`n"
        if !this.History.Length
            s .= "No keys seen yet. Press buttons on the remote, then open this again.`n"
        i := this.History.Length
        while (i >= 1) {
            e := this.History[i--]
            s .= Format("{}  {:-6}  {:-32} {:-4}  -> {}`n", e.T, e.Src, e.Key, e.Up ? "up" : "down", e.Act = "" ? "(unmapped)" : e.Act)
        }
        s .= "`nMap a key: add  <KeyName>=<ACTION>  under [RemoteKeys] (KeyName as shown, e.g. Browser_Back or HID:0C:0030)."
        A_Clipboard := s
        MsgBox(s, "Google TV Host - remote inspector (copied)", "0x40000")
    }

    static ListDevices(*) {
        this.Rescan()
        s := ""
        for h, d in this.Devices
            s .= Format("{} {}  {}`n     {}`n"
                , d.IsRemote ? "[REMOTE]" : "        "
                , (d.Type = 0) ? "mouse" : (d.Type = 1) ? "keyboard" : (d.Type = 2) ? "hid" : "type-" d.Type
                , d.Product = "" ? "(no product string)" : d.Product, d.Path)
        s .= "`nDeviceMatch = " Config.Get("Remote", "DeviceMatch", "")
        A_Clipboard := s
        MsgBox(s, "Google TV Host - raw input devices (copied)", "0x40000")
    }

    ; ---------- internals ----------
    static _LoadMaps() {
        sec := ""
        try sec := IniRead(Config.Path, "RemoteKeys")
        for line in StrSplit(sec, "`n", "`r") {
            if !RegExMatch(line, "^\s*([^;=\s][^=]*?)\s*=\s*(.*?)\s*$", &m)
                continue
            key := m[1], act := StrUpper(m[2])
            if (SubStr(key, 1, 4) = "HID:") {
                this._hidMap[StrUpper(key)] := act
                continue
            }
            vk := 0, sc := 0
            try vk := GetKeyVK(key)
            if !vk {
                Logger.Warn("Remote: unknown key name '" key "' in [RemoteKeys]")
                continue
            }
            try sc := GetKeySC(key)
            this._vkMap[vk] := act
            this._blockedVk[vk "|" (sc >= 0x100 ? 1 : 0)] := true
            this._blockNames[key] := true
        }
    }

    static _RegisterRawInput() {
        rid := Buffer(32, 0)                         ; 2 x RAWINPUTDEVICE
        flags := 0x100 | 0x2000                      ; RIDEV_INPUTSINK | RIDEV_DEVNOTIFY
        NumPut("ushort", 1, "ushort", 6, "uint", flags, "ptr", A_ScriptHwnd, rid, 0)      ; keyboard
        NumPut("ushort", 0x0C, "ushort", 1, "uint", flags, "ptr", A_ScriptHwnd, rid, 16)  ; consumer control
        if !DllCall("RegisterRawInputDevices", "ptr", rid, "uint", 2, "uint", 16)
            Logger.Error("Remote: RegisterRawInputDevices failed (" A_LastError ")")
    }

    static _OnDeviceChange(*) {
        SetTimer(ObjBindMethod(this, "Rescan"), -500)
    }

    static _OnInput(wParam, lParam, msg, hwnd) {
        try {
            this._HandleInput(lParam)
        } catch as e {
            if (++this._errs <= 5)
                Logger.Warn("Remote input error: " e.Message)
            if (this._errs = 20) {
                Logger.Error("Remote: too many input errors - key capture disabled for safety")
                this.Enabled := false
                this.Update()
            }
        }
    }

static _HandleInput(hRaw) {
        size := 0
        DllCall("GetRawInputData", "ptr", hRaw, "uint", 0x10000003, "ptr", 0, "uint*", &size, "uint", 24)
        if !size
            return
        buf := Buffer(size, 0)
        if (DllCall("GetRawInputData", "ptr", hRaw, "uint", 0x10000003, "ptr", buf, "uint*", &size, "uint", 24) = -1)
            return
        type := NumGet(buf, 0, "uint"), hDev := NumGet(buf, 8, "ptr")
        if !hDev
            return                                   ; injected input (ours or anyone's) - never touch it
        dev := this._Dev(hDev)
        if (type = 1) {                              ; RIM_TYPEKEYBOARD
            make := NumGet(buf, 24, "ushort"), flags := NumGet(buf, 26, "ushort"), vk := NumGet(buf, 30, "ushort")
            if (vk = 255)
                return
            up := flags & 1, e0 := (flags & 2) ? 1 : 0
            if dev.IsRemote {
                act := this._vkMap.Has(vk) ? this._vkMap[vk] : ""
                if (act = "") {
                    switch vk {
                        case 0x26: act := "DPAD_UP"
                        case 0x28: act := "DPAD_DOWN"
                        case 0x25: act := "DPAD_LEFT"
                        case 0x27: act := "DPAD_RIGHT"
                        case 0x0D: act := "DPAD_CENTER"
                        case 0x08, 0x1B: act := "BACK"
                    }
                }
                this._Record("REMOTE", dev, this._KeyDesc(vk, make, e0), up, act)
                if (this.Enabled && App.Mode = "tv" && act != "")
                    this.Exec(act, up)
                return
            }
            if this.InspectAll
                this._Record("other", dev, this._KeyDesc(vk, make, e0), up, "")
            if (this._blocking && (this._blockedVk.Has(vk "|" e0) || this._blockedVk.Has(vk "|0") || this._blockedVk.Has(vk "|1"))) {
                name := GetKeyName("vk" Format("{:X}", vk))
                if (name != "") {
                    SetKeyDelay(-1, -1)
                    SendEvent("{Blind}{" name (up ? " up}" : " down}"))
                } else {
                    this._Reinject(vk, make, e0, up)
                }
            }
        } else if (type = 2) {                       ; RIM_TYPEHID (consumer reports not claimed by kbdhid)
            if (dev.IsRemote || this.InspectAll)
                this._HandleHid(buf, hDev, dev)
        }
    }

    static _Reinject(vk, make, e0, up) {
        key := "{vk" Format("{:X}", vk) (make ? "sc" Format("{:X}", (e0 ? 0x100 : 0) | make) : "") (up ? " up}" : " down}")
        SetKeyDelay(-1, -1)
        SendEvent("{Blind}" key)                     ; AHK-marked => our own hotkeys ignore it, Raw Input sees hDevice=0
    }

    static _Linux(code, up, act) {
        if (Emulator.State != "running")
            return
        if up {
            if !this._held.Has(code)
                return
            this._held.Delete(code)
            EmuInject.Key(code, 0, act)
        } else {
            if this._held.Has(code)
                return                               ; hardware auto-repeat: Android generates its own repeats
            this._held[code] := true
            EmuInject.Key(code, 1, act)
        }
    }

    static _LinuxCode(act) {
        if this.LINUX.Has(act)
            return this.LINUX[act]
        if RegExMatch(act, "^(?:KEY|LINUX):(\d+)$", &m)
            return Integer(m[1])
        return IsInteger(act) ? Integer(act) : 0
    }

    static _TvVolume(act) {
        if (A_TickCount - this._volAt < 150)
            return
        this._volAt := A_TickCount
        r := (act = "MUTE") ? AudioRouting.TvMuteToggle() : AudioRouting.TvVolumeStep(act = "VOLUME_UP" ? 1 : -1)
        if IsObject(r)
            TvOsd.Show(r.Muted ? "Muted" : "Volume " Round(r.Level * 100) "%")
    }

    static _HandleHid(buf, hDev, dev) {
        sizeHid := NumGet(buf, 24, "uint"), count := NumGet(buf, 28, "uint")
        pre := this._Preparsed(hDev)
        if !pre
            return
        maxLen := DllCall("hid\HidP_MaxUsageListLength", "int", 0, "ushort", 0, "ptr", pre, "uint")
        if !maxLen
            return
        ul := Buffer(maxLen * 4, 0)
        Loop count {
            rep := buf.Ptr + 32 + (A_Index - 1) * sizeHid
            len := maxLen
            if (DllCall("hid\HidP_GetUsagesEx", "int", 0, "ushort", 0, "ptr", ul, "uint*", &len, "ptr", pre, "ptr", rep, "uint", sizeHid, "int") != 0x110000)
                continue
            now := Map()
            Loop len
                now[Format("HID:{:02X}:{:04X}", NumGet(ul, (A_Index - 1) * 4 + 2, "ushort"), NumGet(ul, (A_Index - 1) * 4, "ushort"))] := true
            prev := this._hidState.Has(hDev) ? this._hidState[hDev] : Map()
            for k in now
                if !prev.Has(k)
                    this._OnHidKey(k, dev, false)
            for k in prev
                if !now.Has(k)
                    this._OnHidKey(k, dev, true)
            this._hidState[hDev] := now
        }
    }
    static _OnHidKey(key, dev, up) {
        act := this._hidMap.Has(key) ? this._hidMap[key] : ""
        this._Record(dev.IsRemote ? "REMOTE" : "other", dev, key, up, act)
        if (dev.IsRemote && this.Enabled && App.Mode = "tv" && act != "")
            this.Exec(act, up)
    }
    static _Preparsed(h) {
        if this._pre.Has(h)
            return this._pre[h]
        size := 0
        DllCall("GetRawInputDeviceInfoW", "ptr", h, "uint", 0x20000005, "ptr", 0, "uint*", &size)
        pre := ""
        if size {
            pre := Buffer(size, 0)
            if (DllCall("GetRawInputDeviceInfoW", "ptr", h, "uint", 0x20000005, "ptr", pre, "uint*", &size) <= 0)
                pre := ""
        }
        this._pre[h] := pre
        return pre
    }

    static _Dev(h) {
        if !this.Devices.Has(h)
            this.Devices[h] := this._Describe(h, 1)
        return this.Devices[h]
    }
    static _Describe(h, type) {
        size := 0
        DllCall("GetRawInputDeviceInfoW", "ptr", h, "uint", 0x20000007, "ptr", 0, "uint*", &size)
        path := ""
        if size {
            buf := Buffer(size * 2 + 2, 0)
            DllCall("GetRawInputDeviceInfoW", "ptr", h, "uint", 0x20000007, "ptr", buf, "uint*", &size)
            path := StrGet(buf, "UTF-16")
        }
        product := this._ProductString(path)
        isRemote := false
        for pat in StrSplit(Config.Get("Remote", "DeviceMatch", "Chromecast|VID&0218D1"), "|", " `t")
            if (pat != "" && (InStr(path, pat) || InStr(product, pat))) {
                isRemote := true
                break
            }
        return {Handle: h, Path: path, Product: product, IsRemote: isRemote, Type: type}
    }
    static _ProductString(path) {
        if (path = "")
            return ""
        hf := DllCall("CreateFileW", "wstr", path, "uint", 0, "uint", 3, "ptr", 0, "uint", 3, "uint", 0, "ptr", 0, "ptr")
        if (hf = -1 || hf = 0)
            return ""
        buf := Buffer(256, 0)
        ok := DllCall("hid\HidD_GetProductString", "ptr", hf, "ptr", buf, "uint", 256)
        DllCall("CloseHandle", "ptr", hf)
        return ok ? StrGet(buf, "UTF-16") : ""
    }
    static _KeyDesc(vk, make, e0) {
        name := ""
        try name := GetKeyName("vk" Format("{:X}", vk))
        if (name = "")
            name := "vk" Format("{:X}", vk)
        return Format("{} (vk{:02X} sc{:03X})", name, vk, (e0 ? 0x100 : 0) | make)
    }
    static _Record(src, dev, key, up, act) {
        dname := dev.Product != "" ? dev.Product : SubStr(dev.Path, -40)
        this.History.Push({T: FormatTime(, "HH:mm:ss") "." Format("{:03}", A_MSec), Src: src, Dev: dname, Key: key, Up: up, Act: act})
        if (this.History.Length > 40)
            this.History.RemoveAt(1)
    }
}

; Sends a Linux key event into the running VM. console = fast + focus-free; window/adb = fallbacks.
class EmuInject {
    static Key(code, val, act := "") {
        if (Emulator.State != "running")
            return false
        mode := StrLower(Config.Get("Remote", "InjectMode", "console"))
        if (mode = "console") {
            if EmuConsole.Send("event send EV_KEY:" code ":" val " EV_SYN:0:0")
                return true
            Logger.Warn("Console injection failed - falling back to adb")
            mode := "adb"
        }
        if (mode = "window" && Remote.AHKKEY.Has(act)) {
            try ControlSend("{" Remote.AHKKEY[act] (val ? " down}" : " up}"), , Emulator.Main)
            return true
        }
        if (val = 1 && act != "") {                  ; adb: press only (slow, ~300 ms)
            name := Remote.ANDROID.Has(act) ? Remote.ANDROID[act] : act
            SetTimer(() => Emulator.Shell("input keyevent KEYCODE_" name, 8000), -1)
        }
        return true
    }
}

; Small volume overlay on the TV (ours, so isolation ignores it)
class TvOsd {
    static Gui := ""
    static _txt := ""
    static _fn := ""

    static Show(text) {
        mon := Emulator.Mon
        if !IsObject(mon)
            return
        if !this.Gui {
            g := Gui("-Caption +ToolWindow +AlwaysOnTop -DPIScale +E0x08000000", "GoogleTVHost OSD")
            g.BackColor := "101010"
            g.MarginX := 0, g.MarginY := 0
            g.SetFont("s22 cEEEEEE", "Segoe UI")
            this._txt := g.AddText("x0 y0 w420 h70 Center 0x200 Background101010", "")
            this.Gui := g
            this._fn := ObjBindMethod(this, "Hide")
        }
        this._txt.Text := text
        this.Gui.Show(Format("x{} y{} w420 h70 NoActivate", mon.Right - 460, mon.Bottom - 110))
        W32.SetPos(this.Gui.Hwnd, W32.HWND_TOPMOST, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010)
        SetTimer(this._fn, -1500)
    }
    static Hide(*) {
        if this.Gui
            this.Gui.Hide()
    }
}