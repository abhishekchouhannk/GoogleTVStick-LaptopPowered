; lib\AudioRouting.ahk - policy layer: emulator audio -> TV, everything else untouched.
class AudioRouting {
    static TvDevice := ""
    static _timerFn := ""
    static _userDefault := Map()
    static _warnedNoDevice := false
    static _warnedNotMoved := false
    static _ev := ""
    static _evId := ""

    static Enabled => Config.Bool("Audio", "RouteEmulatorToTv", true)

    static Start() {
        if !this._timerFn
            this._timerFn := ObjBindMethod(this, "Tick")
        this._warnedNoDevice := false
        this._warnedNotMoved := false
        try this._SeedUserDefaults()
        this.Tick()
        SetTimer(this._timerFn, Max(1000, Config.Int("Audio", "CheckIntervalMs", 4000)))
    }

    static Stop() {
        if this._timerFn
            SetTimer(this._timerFn, 0)
    }

    static Tick(*) {
        try {
            if this.Enabled
                this.ApplyRoute()
            if Config.Bool("Audio", "ProtectDefaultDevice", true)
                this.ProtectDefault()
            if this.Enabled
                this._CheckStreamMoved()
        } catch as e {
            Logger.Warn("Audio: " e.Message)
        }
    }

    static FindTvDevice(devs := "") {
        match := Config.Get("Audio", "TvDeviceMatch", "LG TV")
        for d in (IsObject(devs) ? devs : CoreAudio.RenderDevices())
            if InStr(d.Name, match)
                return d
        return ""
    }

    ; Make sure Windows' per-app route for the emulator process points at the TV.
    static ApplyRoute() {
        if !(Emulator.Pid && ProcessExist(Emulator.Pid))
            return false
        dev := this.FindTvDevice()
        if !dev {
            this.TvDevice := ""
            if !this._warnedNoDevice {
                this._warnedNoDevice := true
                Logger.Warn("Audio: TV audio device not found (TvDeviceMatch='" Config.Get("Audio", "TvDeviceMatch", "LG TV") "')")
            }
            return false
        }
        this._warnedNoDevice := false
        this.TvDevice := dev
        cur := ""
        try cur := AudioPolicy.GetForPid(Emulator.Pid)
        if (cur != dev.Id) {
            AudioPolicy.SetForPid(Emulator.Pid, dev.Id)
            Logger.Info("Audio: emulator (pid " Emulator.Pid ") routed -> " dev.Name)
        }
        return true
    }

    static ClearRoute(*) {
        if !(Emulator.Pid && ProcessExist(Emulator.Pid))
            return
        try {
            AudioPolicy.SetForPid(Emulator.Pid, "")
            Logger.Info("Audio: emulator routing reset to the Windows default")
        } catch as e {
            Logger.Warn("Audio: reset failed: " e.Message)
        }
    }

    ; Windows likes to auto-switch the default to a newly (re)connected HDMI device.
    ; While Google TV runs, the TV/monitor endpoints may never become the system default.
    static ProtectDefault() {
        devs := CoreAudio.RenderDevices()
        blocked := this._BlockedIds(devs)
        if !blocked.Count
            return
        for role in [0, 1, 2] {
            cur := CoreAudio.DefaultRenderId(role)
            if (cur = "")
                continue
            if !blocked.Has(cur) {
                this._userDefault[role] := cur          ; remember what YOU picked
                continue
            }
            back := this._userDefault.Has(role) ? this._userDefault[role] : ""
            if (back = "" || blocked.Has(back) || this._NameIn(devs, back, "") = "")
                back := this._FirstAllowed(devs, blocked)
            if (back = "")
                continue
            CoreAudio.SetDefaultRender(back, role)
            Logger.Info(Format("Audio: Windows default ({}) switched to '{}' - restored '{}'"
                , ["console", "multimedia", "communications"][role + 1], blocked[cur], this._NameIn(devs, back)))
        }
    }

    static FixSession(*) {
        if !(Emulator.Pid && ProcessExist(Emulator.Pid)) {
            TrayTip("Google TV is not running.", "Google TV Host", "Iconi")
            return
        }
        n := 0
        for se in CoreAudio.SessionsFor(Map(Emulator.Pid, true)) {
            CoreAudio.SetSessionVolume(se, 1.0, false)
            n++
        }
        Logger.Info("Audio: emulator session(s) unmuted + 100%: " n)
        TrayTip(n ? "Emulator audio unmuted and set to 100% (" n " stream(s))."
                  : "The emulator has no audio stream yet - see the no-audio checklist.", "Google TV Host", "Iconi")
    }

    static Status() {
        devs := CoreAudio.RenderDevices()
        tv := this.FindTvDevice(devs)
        s := "TV audio device:   " (tv ? tv.Name : "NOT FOUND (TvDeviceMatch=" Config.Get("Audio", "TvDeviceMatch", "LG TV") ")") "`n"
        s .= "Windows default:   " this._NameIn(devs, CoreAudio.DefaultRenderId(1)) "`n"
        names := ""
        for id, n in this._BlockedIds(devs)
            names .= (names = "" ? "" : ", ") n
        s .= "Never default:     " (names = "" ? "-" : names) "`n`n"
        if !(Emulator.Pid && ProcessExist(Emulator.Pid))
            return s "Emulator:          not running"
        route := ""
        try route := AudioPolicy.GetForPid(Emulator.Pid)
        catch as e
            route := "?? " e.Message
        s .= "Emulator route:    " (route = "" ? "system default (NOT routed)" : this._NameIn(devs, route)) "`n"
        sessions := CoreAudio.SessionsFor(Map(Emulator.Pid, true))
        if !sessions.Length
            s .= "Emulator stream:   NONE - the VM has not opened an audio stream`n"
        for se in sessions
            s .= Format("Emulator stream:   {} | {} | volume {}% | {} | peak {:.2f}`n"
                , se.Device, ["idle", "ACTIVE", "expired"][se.State + 1], Round(se.Volume * 100)
                , se.Muted ? "MUTED" : "not muted", se.Peak)
        return s "`nTip: play something in Google TV and reopen this - the peak should be > 0."
    }

    ; --- internals ---
    static _CheckStreamMoved() {
        if this._warnedNotMoved || !IsObject(this.TvDevice) || !Emulator.Pid
            return
        for se in CoreAudio.SessionsFor(Map(Emulator.Pid, true)) {
            if (se.State = 1 && se.DeviceId != this.TvDevice.Id) {
                this._warnedNotMoved := true
                Logger.Warn("Audio: emulator is still playing on '" se.Device "'. Restart Google TV once - the TV route is saved for future launches.")
                TrayTip("Google TV audio is still on '" se.Device "'.`nRestart Google TV once; the route is remembered.", "Google TV Host", "Icon!")
                return
            }
        }
    }
    static _BlockedIds(devs) {
        out := Map()
        pats := StrSplit(Config.Get("Audio", "BlockAsDefault", "LG TV"), "|", " `t")
        for d in devs
            for p in pats
                if (p != "" && InStr(d.Name, p)) {
                    out[d.Id] := d.Name
                    break
                }
        return out
    }
    static _FirstAllowed(devs, blocked) {
        for d in devs
            if !blocked.Has(d.Id)
                return d.Id
        return ""
    }
    static _SeedUserDefaults() {
        devs := CoreAudio.RenderDevices()
        blocked := this._BlockedIds(devs)
        for role in [0, 1, 2] {
            cur := CoreAudio.DefaultRenderId(role)
            if (cur != "" && !blocked.Has(cur))
                this._userDefault[role] := cur
        }
    }
    static _NameIn(devs, id, notFound := "?") {
        if (id = "")
            return "-"
        for d in devs
            if (d.Id = id)
                return d.Name
        return notFound = "?" ? id : notFound
    }
    ; Remote volume keys change the LG HDMI endpoint only (laptop speakers untouched)
    static TvVolumeStep(dir) {
        try {
            ev := this._EndpointVolume()
            if !ev
                return ""
            step := Config.Int("Remote", "VolumeStepPercent", 4) / 100.0
            lvl := Max(0.0, Min(1.0, CoreAudio.GetVolume(ev) + dir * step))
            CoreAudio.SetVolume(ev, lvl)
            if (dir > 0 && CoreAudio.GetMute(ev))
                CoreAudio.SetMute(ev, false)
            return {Level: lvl, Muted: CoreAudio.GetMute(ev)}
        } catch as e {
            this._ev := ""
            Logger.Warn("TV volume: " e.Message)
            return ""
        }
    }
    static TvMuteToggle() {
        try {
            ev := this._EndpointVolume()
            if !ev
                return ""
            CoreAudio.SetMute(ev, !CoreAudio.GetMute(ev))
            return {Level: CoreAudio.GetVolume(ev), Muted: CoreAudio.GetMute(ev)}
        } catch as e {
            this._ev := ""
            Logger.Warn("TV mute: " e.Message)
            return ""
        }
    }
    static _EndpointVolume() {
        dev := IsObject(this.TvDevice) ? this.TvDevice : this.FindTvDevice()
        if !dev
            return ""
        if (this._ev && this._evId = dev.Id)
            return this._ev
        this._ev := CoreAudio.EndpointVolume(dev.Id), this._evId := dev.Id
        return this._ev
    }
}