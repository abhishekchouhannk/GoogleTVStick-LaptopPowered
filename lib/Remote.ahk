; lib\Remote.ahk - Chromecast Voice Remote -> Google TV while Windows keeps its focus.
;  * Raw Input tells us which device sent each key (also blocks remote keys Windows would act on).
;  * Key delivery: the Python bridge (persistent adb shell) when it runs; one-shot adb as fallback.
;  * Collections the bridge reads itself are NOT dispatched here (no double presses).
class Remote {
    static Enabled := true
    static Connected := false
    static RemoteName := ""
    static InspectorOpen := false
    static LastRemote := ""
    static Actions := Map()
    static ActionOrder := []
    static TokenMap := Map()
    static HookKeys := Map()
    static _devs := Map()
    static _hid := Map()
    static _state := Map()
    static _recDown := Map()
    static _evidence := []
    static _queue := []
    static _deferMs := 40
    static _blockInMonitor := true
    static _lastToggle := 0
    static _hookFn := ""
    static _hotIf := ""
    static _resolveFn := ""

    ; Fallback (no bridge): Linux KEY_* targets -> Android KEYCODE_* for `adb shell input keyevent`
    static KeyCodes := Map(
        "KEY_UP", "KEYCODE_DPAD_UP", "KEY_DOWN", "KEYCODE_DPAD_DOWN",
        "KEY_LEFT", "KEYCODE_DPAD_LEFT", "KEY_RIGHT", "KEYCODE_DPAD_RIGHT",
        "KEY_ENTER", "KEYCODE_DPAD_CENTER", "KEY_BACK", "KEYCODE_BACK",
        "KEY_HOME", "KEYCODE_HOME", "KEY_HOMEPAGE", "KEYCODE_HOME",
        "KEY_PLAYPAUSE", "KEYCODE_MEDIA_PLAY_PAUSE", "KEY_VOLUMEUP", "KEYCODE_VOLUME_UP",
        "KEY_VOLUMEDOWN", "KEYCODE_VOLUME_DOWN", "KEY_MUTE", "KEYCODE_VOLUME_MUTE",
        "KEY_MENU", "KEYCODE_MENU", "KEY_SEARCH", "KEYCODE_SEARCH"
    )

    static Synth := Map(
        "hid:0c:00e2", 0xAD, "hid:0c:00e9", 0xAF, "hid:0c:00ea", 0xAE,
        "hid:0c:00cd", 0xB3, "hid:0c:00b5", 0xB0, "hid:0c:00b6", 0xB1, "hid:0c:00b7", 0xB2,
        "hid:0c:0221", 0xAA, "hid:0c:0223", 0xAC, "hid:0c:0224", 0xA6, "hid:0c:0225", 0xA7,
        "hid:0c:0227", 0xA8, "hid:0c:022a", 0xAB, "hid:0c:018a", 0xB4, "hid:0c:0183", 0xB5,
        "hid:0c:0192", 0xB7, "hid:0c:0194", 0xB6
    )

    static Init() {
        this._resolveFn := ObjBindMethod(this, "_ResolveQueue")
        this.Enabled := Config.Bool("Remote", "Enabled", true)
        this.LoadMap()
        OnMessage(0x00FF, ObjBindMethod(this, "_OnInput"), 20)
        OnMessage(0x00FE, ObjBindMethod(this, "_OnDeviceChange"), 5)
        if this.Enabled
            this._Register(true)
        this.RefreshConnected()
    }

    static SetEnabled(on) {
        this.Enabled := on ? true : false
        Config.Set("Remote", "Enabled", on ? 1 : 0)
        this.ReleaseAll()
        this._Register(this.Enabled)
        this.LoadMap()
        if this.Enabled
            Bridge.Start()
        else
            Bridge.Stop()
        Logger.Info("Remote input " (on ? "enabled" : "disabled"))
    }

    static HookActive(*) => this.Enabled && (App.Mode = "tv" || this._blockInMonitor)

    ; ---------------- mapping ----------------
    static LoadMap() {
        this._deferMs := Max(10, Config.Int("Remote", "DeferMs", 40))
        this._blockInMonitor := Config.Bool("Remote", "BlockInMonitorMode", true)
        this.Actions := Map(), this.TokenMap := Map(), this.ActionOrder := []
        sec := ""
        try sec := IniRead(Config.Path, "RemoteMap")
        for line in StrSplit(sec, "`n", "`r") {
            if !RegExMatch(line, "^\s*([A-Za-z0-9_]+)\s*=(.*)$", &m)
                continue
            parts := StrSplit(m[2], "=>", , 2)
            target := (parts.Length > 1) ? Trim(parts[2]) : "@None"
            toks := []
            for t in StrSplit(parts[1], "|", " `t") {
                if (t = "")
                    continue
                toks.Push(t)
                this.TokenMap[StrLower(t)] := m[1]
            }
            this.Actions[m[1]] := {Name: m[1], Tokens: toks, Target: target}
            this.ActionOrder.Push(m[1])
        }
        this._BuildHooks()
    }

    static AssignToken(action, token) {
        if !this.Actions.Has(action)
            return
        lt := StrLower(token)
        for name, a in this.Actions {
            if (name = action)
                continue
            idx := 0
            for i, t in a.Tokens
                if (StrLower(t) = lt)
                    idx := i
            if idx {
                a.Tokens.RemoveAt(idx)
                this._WriteAction(a)
            }
        }
        a := this.Actions[action]
        for t in a.Tokens
            if (StrLower(t) = lt)
                return
        a.Tokens.Push(token)
        this._WriteAction(a)
        Logger.Info("Remote: " token " -> " action)
        this.LoadMap()
        Bridge.Send("reload")
    }

    static LearnDevice(path) {
        if !(RegExMatch(path, "i)VID&[0-9A-F]+_PID&[0-9A-F]+", &m) || RegExMatch(path, "i)VID_[0-9A-F]+&PID_[0-9A-F]+", &m)) {
            MsgBox("Couldn't find a VID/PID in this device path:`n" path, "Google TV Host", "Icon! 0x40000")
            return false
        }
        Config.Set("Remote", "DeviceId", m[0])
        this._devs := Map(), this._hid := Map()
        this.RefreshConnected()
        Bridge.Send("reload")
        Logger.Info("Remote device learned: " m[0])
        return true
    }

    static Test(name, *) {
        if !this.Actions.Has(name)
            return
        t := this.Actions[name].Target
        if (SubStr(t, 1, 1) = "@")
            return this._Special(SubStr(t, 2))
        if (App.Mode != "tv" || Emulator.State != "running") {
            TrayTip("Google TV isn't running.", "Google TV Host", "Icon!")
            return
        }
        if (SubStr(t, 1, 4) = "adb:") {
            cmd := SubStr(t, 5)
            SetTimer(() => Emulator.Shell(cmd, 10000), -1)
            return
        }
        if (Bridge.Running && Bridge.Send("tap " t))
            return
        kc := this._KeyCode(t)
        SetTimer(() => Emulator.Shell("input keyevent " kc, 10000), -1)
    }

    static ReleaseAll() {
        this._state := Map(), this._hid := Map(), this._recDown := Map(), this._queue := []
        if Bridge.Running
            Bridge.Send("releaseall")
    }

    static RefreshConnected(*) {
        was := this.Connected
        this.Connected := false, this.RemoteName := ""
        n := 0
        DllCall("GetRawInputDeviceList", "ptr", 0, "uint*", &n, "uint", 16)
        if n {
            buf := Buffer(16 * n, 0)
            cnt := DllCall("GetRawInputDeviceList", "ptr", buf, "uint*", &n, "uint", 16, "int")
            Loop Max(cnt, 0) {
                d := this._Dev(NumGet(buf, (A_Index - 1) * 16, "ptr"))
                if d.IsRemote {
                    this.Connected := true, this.RemoteName := d.Label
                    break
                }
            }
        }
        if (was != this.Connected)
            Logger.Info("Remote " (this.Connected ? "present: " this.RemoteName : "not present"))
        if this.InspectorOpen
            RemoteInspector.UpdateInfo()
    }

    static Status() {
        s := "Remote input: " (this.Enabled ? "enabled" : "DISABLED")
            . "   |   HID device: " (this.Connected ? "present - " this.RemoteName : "not present")
        s .= "`nMatching: DeviceMatch='" Config.Get("Remote", "DeviceMatch", "Chromecast") "'   DeviceId='" Config.Get("Remote", "DeviceId", "") "'"
        s .= "`nPython bridge: " (Bridge.Running ? "running (pid " Bridge.Pid ")" : (Bridge.Enabled ? "NOT running" : "disabled"))
            . "   |   BLE link: " Bridge.LinkState (Bridge.Battery != "" ? "   |   battery " Bridge.Battery " %" : "")
            . "   |   collections read by bridge: " Bridge.OwnedPaths.Count
        names := ""
        for vk, hk in this.HookKeys
            names .= (names = "" ? "" : ", ") hk.Name (hk.BlockOnly ? "*" : "")
        s .= "`nKept away from Windows when sent by the remote: " (names = "" ? "-" : names) "   (* = blocked even if the sender is unknown)"
        return s
    }

    ; ---------------- bridge callbacks ----------------
    static NoteBridge(token, down, action, target, product, path) {
        if !down
            return
        ev := {Time: FormatTime(, "HH:mm:ss") "." A_MSec, Device: (product != "" ? product : "remote") " (bridge)"
            , Remote: true, Source: "BRIDGE", Token: token, Details: "HID report read by the Python bridge"
            , Mapped: (action != "" ? action " -> " target : "(not mapped)"), Path: path}
        this.LastRemote := ev
        if this.InspectorOpen
            RemoteInspector.Add(ev)
    }

    static BridgeSpecial(what) => this._Special(what)

    ; ---------------- raw input ----------------
    static _Register(on) {
        usages := [[0x01, 0x06], [0x0C, 0x01], [0x01, 0x80]]
        buf := Buffer(16 * usages.Length, 0)
        for i, u in usages {
            o := (i - 1) * 16
            NumPut("ushort", u[1], buf, o), NumPut("ushort", u[2], buf, o + 2)
            NumPut("uint", on ? 0x2100 : 0x1, buf, o + 4)
            NumPut("ptr", on ? A_ScriptHwnd : 0, buf, o + 8)
        }
        ok := DllCall("RegisterRawInputDevices", "ptr", buf, "uint", usages.Length, "uint", 16)
        Logger.Info("Raw input " (on ? "registered" : "released") ": " (ok ? "ok" : "FAILED (" A_LastError ")"))
    }

    static _OnInput(wParam, lParam, msg, hwnd) {
        if !this.Enabled
            return
        size := 0
        DllCall("GetRawInputData", "ptr", lParam, "uint", 0x10000003, "ptr", 0, "uint*", &size, "uint", 24)
        if !size
            return
        buf := Buffer(size, 0)
        if (DllCall("GetRawInputData", "ptr", lParam, "uint", 0x10000003, "ptr", buf, "uint*", &size, "uint", 24, "int") <= 0)
            return
        type := NumGet(buf, 0, "uint")
        dev := this._Dev(NumGet(buf, 8, "ptr"))
        if (type = 1)
            this._OnKeyboard(buf, dev)
        else if (type = 2)
            this._OnHid(buf, dev)
    }

    static _OnKeyboard(buf, dev) {
        mk := NumGet(buf, 24, "ushort"), fl := NumGet(buf, 26, "ushort"), vk := NumGet(buf, 30, "ushort")
        if (vk = 0 || vk = 0xFF)
            return
        up := (fl & 1) ? 1 : 0
        sc := mk | ((fl & 2) ? 0x100 : 0)
        if (dev.Handle && this.HookKeys.Has(vk)) {
            this._AddEvidence(vk, up, dev.IsRemote, sc)
            if this._queue.Length
                this._ResolveQueue()
        }
        if !(dev.IsRemote || this.InspectorOpen)
            return
        kn := GetKeyName(Format("vk{:X}", vk))
        token := "kb:" (kn != "" ? kn : Format("vk{:02X}", vk))
        this._Note(dev, token, Format("keystroke  VK 0x{:02X}  SC 0x{:03X}", vk, sc), up)
        if dev.IsRemote                                       ; keyboard collection: bridge can't open it
            this._Dispatch(token, !up)
    }

    static _OnHid(buf, dev) {
        if !dev.Preparsed
            return
        sz := NumGet(buf, 24, "uint"), cnt := NumGet(buf, 28, "uint")
        Loop cnt
            this._HidReport(dev, buf.Ptr + 32 + (A_Index - 1) * sz, sz)
    }

    static _HidReport(dev, rep, sz) {
        n := Max(dev.MaxUsages, 1), len := n
        list := Buffer(4 * n, 0)
        st := DllCall("hid\HidP_GetUsagesEx", "int", 0, "ushort", 0, "ptr", list, "uint*", &len
            , "ptr", dev.Preparsed, "ptr", rep, "uint", sz, "uint")
        if (st != 0x00110000)
            return
        key := dev.Handle "|" (dev.UsesIds ? NumGet(rep, 0, "uchar") : 0)
        now := Map()
        Loop len {
            o := (A_Index - 1) * 4
            u := NumGet(list, o, "ushort"), pg := NumGet(list, o + 2, "ushort")
            if u
                now[Format("hid:{:02X}:{:04X}", pg, u)] := true
        }
        prev := this._hid.Has(key) ? this._hid[key] : Map()
        for t in now
            if !prev.Has(t)
                this._HidEdge(dev, t, true)
        for t in prev
            if !now.Has(t)
                this._HidEdge(dev, t, false)
        this._hid[key] := now
    }

    static _HidEdge(dev, token, down) {
        lt := StrLower(token)
        if (dev.IsRemote && this.Synth.Has(lt)) {
            this._AddEvidence(this.Synth[lt], down ? 0 : 1, true, 0)
            if this._queue.Length
                this._ResolveQueue()
        }
        if !(dev.IsRemote || this.InspectorOpen)
            return
        this._Note(dev, token, "HID usage " (down ? "press" : "release") " (Raw Input)", !down)
        if (dev.IsRemote && !Bridge.Owns(dev.Path))            ; the bridge delivers its own collections
            this._Dispatch(token, down)
    }

    static _OnDeviceChange(wParam, lParam, *) {
        if (wParam = 2 && this._devs.Has(lParam))
            this._devs.Delete(lParam)
        SetTimer(ObjBindMethod(this, "RefreshConnected"), -400)
    }

    ; ---------------- dispatch ----------------
    static _Dispatch(token, down) {
        lt := StrLower(token)
        if this.TokenMap.Has(lt)
            this._Action(this.TokenMap[lt], down ? 1 : 0)
    }

    static _Action(name, down) {
        was := (this._state.Has(name) && this._state[name]) ? 1 : 0
        if (down = was)
            return
        this._state[name] := down
        t := this.Actions[name].Target
        if (t = "" || t = "@None")
            return
        if (SubStr(t, 1, 1) = "@") {
            if down
                this._Special(SubStr(t, 2))
            return
        }
        if (App.Mode != "tv" || Emulator.State != "running")
            return
        if (SubStr(t, 1, 4) = "adb:") {
            if down {
                cmd := SubStr(t, 5)
                SetTimer(() => Emulator.Shell(cmd, 10000), -1)
            }
            return
        }
        if (Bridge.Running && Bridge.Key(t, down))              ; fast path: persistent adb shell, repeat/long-press
            return
        if down {                                              ; fallback: one-shot adb (your debug patch)
            kc := this._KeyCode(t)
            SetTimer(() => Emulator.Shell("input keyevent " kc, 10000), -1)
        }
    }

    static _KeyCode(t) {
        u := StrUpper(t)
        return this.KeyCodes.Has(u) ? this.KeyCodes[u] : t
    }

    static _Special(what) {
        switch StrLower(what) {
            case "togglemode":
                if (App.IsBusy() || A_TickCount - this._lastToggle < Config.Int("Remote", "PowerDebounceMs", 3000)) {
                    Logger.Info("Remote: mode toggle ignored (busy / debounce)")
                    return
                }
                this._lastToggle := A_TickCount
                Logger.Info("Remote: toggle TV <-> monitor mode")
                SetTimer(() => App.Request("togglemode"), -10)
            case "volumeup":
                TvVolume.Step(+1)
            case "volumedown":
                TvVolume.Step(-1)
            case "mute":
                TvVolume.ToggleMute()
            case "focus":
                Isolation.ToggleFocus()
            case "none":
                return
            default:
                Logger.Warn("Remote: unknown action @" what)
        }
    }

    ; ---------------- block / verify / re-inject ----------------
    static _BuildHooks() {
        if IsObject(this._hotIf) {
            HotIf(this._hotIf)
            for vk in this.HookKeys {
                k := Format("*vk{:02X}", vk)
                try Hotkey(k, "Off")
                try Hotkey(k " up", "Off")
            }
            HotIf()
        }
        this.HookKeys := Map()
        blockOnly := "|" StrLower(Config.Get("Remote", "BlockOnlyKeys", "Browser_Back|Browser_Home|Browser_Search")) "|"
        for tok, name in this.TokenMap {
            vk := 0
            if (SubStr(tok, 1, 3) = "kb:") {
                kn := SubStr(tok, 4)
                vk := RegExMatch(kn, "i)^vk([0-9a-f]{1,2})$", &mm) ? Integer("0x" mm[1]) : GetKeyVK(kn)
            } else if this.Synth.Has(tok) {
                vk := this.Synth[tok]
            }
            if (!vk || this.HookKeys.Has(vk))
                continue
            kn := GetKeyName(Format("vk{:X}", vk))
            this.HookKeys[vk] := {Name: kn, BlockOnly: InStr(blockOnly, "|" StrLower(kn) "|") > 0}
        }
        if !this.Enabled
            return
        if !this._hookFn {
            this._hookFn := ObjBindMethod(this, "_OnHookedKey")
            this._hotIf := (*) => Remote.HookActive()
        }
        HotIf(this._hotIf)
        for vk in this.HookKeys {
            k := Format("*vk{:02X}", vk)
            try {
                Hotkey(k, this._hookFn, "On T10")
                Hotkey(k " up", this._hookFn, "On T10")
            } catch as e {
                Logger.Warn("Remote: cannot hook " k ": " e.Message)
            }
        }
        HotIf()
    }

    static _OnHookedKey(thisHotkey) {
        if !RegExMatch(thisHotkey, "i)vk([0-9a-f]+)(\s+up)?$", &m)
            return
        this._queue.Push({vk: Integer("0x" m[1]), up: (m[2] != "") ? 1 : 0, t: A_TickCount})
        this._ResolveQueue()
    }

    static _ResolveQueue(*) {
        Critical
        while this._queue.Length {
            q := this._queue[1]
            ev := this._TakeEvidence(q.vk, q.up)
            if (!IsObject(ev) && A_TickCount - q.t < this._deferMs) {
                SetTimer(this._resolveFn, -(this._deferMs - (A_TickCount - q.t) + 2))
                break
            }
            this._queue.RemoveAt(1)
            if (IsObject(ev) && ev.remote)
                continue
            hk := this.HookKeys.Has(q.vk) ? this.HookKeys[q.vk] : ""
            if (!IsObject(ev) && IsObject(hk) && hk.BlockOnly)
                continue
            sc := (IsObject(ev) && ev.sc) ? ev.sc : GetKeySC(Format("vk{:X}", q.vk))
            SendInput(Format("{Blind}{vk{:02X}sc{:03X} {}}", q.vk, sc, q.up ? "up" : "down"))
        }
        Critical "Off"
    }

    static _AddEvidence(vk, up, remote, sc) {
        now := A_TickCount
        while (this._evidence.Length && now - this._evidence[1].t > 600)
            this._evidence.RemoveAt(1)
        for e in this._evidence
            if (!e.used && e.vk = vk && e.up = up && e.remote = remote && now - e.t < 60)
                return
        this._evidence.Push({vk: vk, up: up, remote: remote ? 1 : 0, sc: sc, t: now, used: false})
    }

    static _TakeEvidence(vk, up) {
        now := A_TickCount
        for e in this._evidence
            if (!e.used && e.vk = vk && e.up = up && now - e.t < 600) {
                e.used := true
                return e
            }
        return ""
    }

    ; ---------------- devices ----------------
    static _Dev(hDev) {
        if this._devs.Has(hDev)
            return this._devs[hDev]
        d := {Handle: hDev, Path: "", Product: "", Label: "", IsRemote: false, Type: -1
            , Preparsed: 0, PreBuf: "", MaxUsages: 0, UsesIds: false}
        if hDev {
            sz := 0
            DllCall("GetRawInputDeviceInfoW", "ptr", hDev, "uint", 0x20000007, "ptr", 0, "uint*", &sz)
            if sz {
                b := Buffer(sz * 2 + 2, 0)
                if (DllCall("GetRawInputDeviceInfoW", "ptr", hDev, "uint", 0x20000007, "ptr", b, "uint*", &sz, "int") > 0)
                    d.Path := StrGet(b, "UTF-16")
            }
            info := Buffer(32, 0), isz := 32
            NumPut("uint", 32, info, 0)
            if (DllCall("GetRawInputDeviceInfoW", "ptr", hDev, "uint", 0x2000000B, "ptr", info, "uint*", &isz, "int") > 0)
                d.Type := NumGet(info, 4, "uint")
            if (d.Type = 2) {
                psz := 0
                DllCall("GetRawInputDeviceInfoW", "ptr", hDev, "uint", 0x20000005, "ptr", 0, "uint*", &psz)
                if psz {
                    d.PreBuf := Buffer(psz, 0)
                    if (DllCall("GetRawInputDeviceInfoW", "ptr", hDev, "uint", 0x20000005, "ptr", d.PreBuf, "uint*", &psz, "int") > 0) {
                        d.Preparsed := d.PreBuf.Ptr
                        d.MaxUsages := DllCall("hid\HidP_MaxUsageListLength", "int", 0, "ushort", 0, "ptr", d.Preparsed, "uint")
                        d.UsesIds := this._UsesReportIds(d.Preparsed)
                    }
                }
            }
            d.Product := this._ProductString(d.Path)
        }
        vidpid := RegExMatch(d.Path, "i)VID[&_][0-9A-F]+[&_]PID[&_][0-9A-F]+", &mm) ? mm[0] : ""
        d.Label := (d.Product != "") ? d.Product : (vidpid != "" ? vidpid : (hDev ? "HID device" : "(software / injected)"))
        d.IsRemote := this._IsRemote(d)
        this._devs[hDev] := d
        return d
    }

    static _IsRemote(d) {
        if !d.Handle
            return false
        id := Trim(Config.Get("Remote", "DeviceId", ""))
        if (id != "" && InStr(d.Path, id))
            return true
        m := Trim(Config.Get("Remote", "DeviceMatch", "Chromecast"))
        return (m != "" && d.Product != "" && RegExMatch(d.Product, "i)" m) > 0)
    }

    static _ProductString(path) {
        if (path = "")
            return ""
        h := DllCall("CreateFileW", "wstr", path, "uint", 0, "uint", 3, "ptr", 0, "uint", 3, "uint", 0, "ptr", 0, "ptr")
        if (h = -1)
            return ""
        b := Buffer(512, 0)
        s := DllCall("hid\HidD_GetProductString", "ptr", h, "ptr", b, "uint", 512) ? StrGet(b, "UTF-16") : ""
        DllCall("CloseHandle", "ptr", h)
        return s
    }

    static _UsesReportIds(pp) {
        caps := Buffer(64, 0)
        if (DllCall("hid\HidP_GetCaps", "ptr", pp, "ptr", caps, "uint") != 0x00110000)
            return false
        n := NumGet(caps, 46, "ushort")
        if !n
            return false
        bc := Buffer(72 * n, 0)
        if (DllCall("hid\HidP_GetButtonCaps", "int", 0, "ptr", bc, "ushort*", &n, "ptr", pp, "uint") != 0x00110000)
            return false
        Loop n
            if NumGet(bc, (A_Index - 1) * 72 + 2, "uchar")
                return true
        return false
    }

    static _Note(dev, token, details, isUp) {
        k := dev.Handle "|" token
        if isUp {
            if this._recDown.Has(k)
                this._recDown.Delete(k)
            return
        }
        if this._recDown.Has(k)
            return
        this._recDown[k] := true
        lt := StrLower(token)
        mapped := this.TokenMap.Has(lt) ? this.TokenMap[lt] " -> " this.Actions[this.TokenMap[lt]].Target : "(not mapped)"
        ev := {Time: FormatTime(, "HH:mm:ss") "." A_MSec, Device: dev.Label, Remote: dev.IsRemote
            , Source: dev.IsRemote ? "REMOTE" : "other", Token: token, Details: details, Mapped: mapped, Path: dev.Path}
        if dev.IsRemote
            this.LastRemote := ev
        if this.InspectorOpen
            RemoteInspector.Add(ev)
    }

    static _WriteAction(a) {
        s := ""
        for t in a.Tokens
            s .= (s = "" ? "" : " | ") t
        Config.Set("RemoteMap", a.Name, s " => " a.Target)
    }
}