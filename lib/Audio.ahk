; Core Audio (MMDevice / audio sessions) + Windows per-app default output device.
; Per-app routing == what Settings > System > Sound > Volume mixer does, via the
; AudioPolicyConfig factory (undocumented, used by EarTrumpet). Setting is keyed by
; the executable, so once set it persists across emulator restarts.
class Audio {
    static CLSID_Enumerator := "{BCDE0395-E52F-467C-8E3D-C4579291692E}"
    static IID_Enumerator := "{A95664D2-9614-4F35-A746-DE8DB63617E6}"
    static IID_SessionManager2 := "{77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F}"
    static IID_SessionControl2 := "{BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D}"
    static IID_SimpleVolume := "{87CE5498-68D6-44E5-9215-6DA47EF883D8}"
    ; Win11 21H2+ IID first, then the original Win10 IID
    static IID_PolicyFactories := ["{AB3D4648-E242-459F-B02F-541C70306324}", "{2A59116D-6C4F-45E0-A74F-707E3FEF9258}"]
    static Prefix := "\\?\SWD#MMDEVAPI#"
    static Suffix := "#{e6327cad-dcec-4949-ae8a-991e976a79d2}"   ; DEVINTERFACE_AUDIO_RENDER
    static LastOk := false

    ; ================= devices =================
    static Devices() {
        en := ComObject(this.CLSID_Enumerator, this.IID_Enumerator)
        defId := ""
        try {
            ComCall(4, en, "int", 0, "int", 1, "ptr*", &pDef := 0)      ; GetDefaultAudioEndpoint(eRender, eMultimedia)
            defId := this._Id(pDef), ObjRelease(pDef)
        }
        ComCall(3, en, "int", 0, "uint", 1, "ptr*", &pCol := 0)         ; EnumAudioEndpoints(eRender, ACTIVE)
        ComCall(3, pCol, "uint*", &n := 0)
        list := []
        Loop n {
            ComCall(4, pCol, "uint", A_Index - 1, "ptr*", &pDev := 0)
            id := this._Id(pDev)
            list.Push({Id: id, Name: this._Name(pDev), IsDefault: (id = defId)})
            ObjRelease(pDev)
        }
        ObjRelease(pCol)
        return list
    }
    static FindDevice(match) {
        for d in this.Devices()
            if InStr(d.Name, match)
                return d
        return ""
    }

    ; ================= per-app default endpoint =================
    static SetAppDefault(pid, deviceId) {
        pf := this._Policy()
        h := (deviceId != "") ? this._HStr(this.Prefix deviceId this.Suffix) : 0
        try {
            for role in [0, 1]                                          ; eConsole, eMultimedia
                ComCall(21, pf, "uint", pid, "int", 0, "int", role, "ptr", h)
        } finally {
            this._HStrFree(h)
        }
    }
    static GetAppDefault(pid) {
        pf := this._Policy()
        ComCall(22, pf, "uint", pid, "int", 0, "int", 1, "ptr*", &h := 0)
        s := this._HStrRead(h)
        this._HStrFree(h)
        return RegExMatch(s, "i)MMDEVAPI#(.+?)#\{", &m) ? m[1] : ""
    }

    ; ================= live sessions of a process =================
    ; -> [{DeviceName, State(0 inactive/1 active/2 expired), Volume(0..1), Mute, Vol(ISimpleAudioVolume)}]
    static Sessions(pid) {
        out := []
        en := ComObject(this.CLSID_Enumerator, this.IID_Enumerator)
        ComCall(3, en, "int", 0, "uint", 1, "ptr*", &pCol := 0)
        ComCall(3, pCol, "uint*", &n := 0)
        Loop n {
            ComCall(4, pCol, "uint", A_Index - 1, "ptr*", &pDev := 0)
            devName := this._Name(pDev)
            try {
                ComCall(3, pDev, "ptr", this._Guid(this.IID_SessionManager2), "uint", 23, "ptr", 0, "ptr*", &pMgr := 0)
                ComCall(5, pMgr, "ptr*", &pEnum := 0)                   ; GetSessionEnumerator
                ComCall(3, pEnum, "int*", &cnt := 0)
                Loop cnt {
                    ComCall(4, pEnum, "int", A_Index - 1, "ptr*", &pCtl := 0)
                    try {
                        ctl2 := ComObjQuery(pCtl, this.IID_SessionControl2)
                        ComCall(14, ctl2, "uint*", &spid := 0)          ; GetProcessId
                        if (spid = pid) {
                            ComCall(3, pCtl, "int*", &state := 0)       ; GetState
                            vol := ComObjQuery(pCtl, this.IID_SimpleVolume)
                            ComCall(4, vol, "float*", &level := 0.0)
                            ComCall(6, vol, "int*", &mute := 0)
                            out.Push({DeviceName: devName, State: state, Volume: level, Mute: mute, Vol: vol})
                        }
                    }
                    ObjRelease(pCtl)
                }
                ObjRelease(pEnum), ObjRelease(pMgr)
            }
            ObjRelease(pDev)
        }
        ObjRelease(pCol)
        return out
    }

    ; ================= high level =================
    ; Route the emulator (pid) to the TV; optionally unmute/level its live streams.
    static RouteTv(pid, fixSessions := false) {
        match := Config.Get("Audio", "TvDeviceMatch", "LG TV")
        dev := this.FindDevice(match)
        if !dev {
            this.LastOk := false
            Logger.Warn("TV audio device '" match "' not found (TV off? HDMI audio disabled?)")
            return false
        }
        this.SetAppDefault(pid, dev.Id)
        cur := ""
        try cur := this.GetAppDefault(pid)
        this.LastOk := (cur = dev.Id)
        Logger.Info("Emulator audio route -> '" dev.Name "' " (this.LastOk ? "(verified)" : "(NOT verified, got '" cur "')"))
        if fixSessions {
            lvl := Config.Int("Audio", "AppVolumePercent", 100) / 100.0
            for s in this.Sessions(pid) {
                try {
                    ComCall(5, s.Vol, "int", 0, "ptr", 0)               ; SetMute(false)
                    ComCall(3, s.Vol, "float", lvl, "ptr", 0)           ; SetMasterVolume
                }
                Logger.Info(Format("Emulator stream on '{}': state={} vol={:.0f}%->{:.0f}% muted={}"
                    , s.DeviceName, s.State, s.Volume * 100, lvl * 100, s.Mute))
                if !InStr(s.DeviceName, match)
                    Logger.Warn("Stream is still on '" s.DeviceName "' - restart Google TV once so QEMU reopens it on the TV.")
            }
        }
        return this.LastOk
    }

    static StatusText(pid := 0) {
        match := Config.Get("Audio", "TvDeviceMatch", "LG TV")
        devs := this.Devices()
        tv := "", def := ""
        for d in devs {
            if InStr(d.Name, match)
                tv := d
            if d.IsDefault
                def := d
        }
        s := "TV output:          " (tv ? tv.Name : "NOT FOUND (match '" match "')") "`n"
        s .= "Windows default:    " (def ? def.Name : "?") "   <- laptop / everything else`n"
        if !pid
            return s "Emulator:           not running`n"
        routed := ""
        try routed := this.GetAppDefault(pid)
        rn := "(none - follows Windows default)"
        for d in devs
            if (d.Id = routed)
                rn := d.Name
        s .= "Emulator route:     " rn "`n"
        sess := this.Sessions(pid)
        if !sess.Length
            s .= "Emulator streams:   none yet (nothing has played since start)`n"
        names := ["inactive", "active", "expired"]
        for x in sess
            s .= Format("Emulator stream:    {} | {} | vol {:.0f}% | {}`n", x.DeviceName, names[x.State + 1], x.Volume * 100, x.Mute ? "MUTED" : "unmuted")
        return s
    }

    ; ================= internals =================
    static _Id(pDev) {
        ComCall(5, pDev, "ptr*", &p := 0)                                ; IMMDevice::GetId
        s := StrGet(p, "UTF-16")
        DllCall("ole32\CoTaskMemFree", "ptr", p)
        return s
    }
    static _Name(pDev) {
        ComCall(4, pDev, "uint", 0, "ptr*", &pStore := 0)                ; OpenPropertyStore(STGM_READ)
        key := Buffer(20, 0)                                             ; PKEY_Device_FriendlyName
        DllCall("ole32\CLSIDFromString", "wstr", "{A45C254E-DF1C-4EFD-8020-67D146A850E0}", "ptr", key)
        NumPut("uint", 14, key, 16)
        pv := Buffer(24, 0)
        name := ""
        try {
            ComCall(5, pStore, "ptr", key, "ptr", pv)                    ; GetValue
            if (NumGet(pv, 0, "ushort") = 31)                            ; VT_LPWSTR
                name := StrGet(NumGet(pv, 8, "ptr"), "UTF-16")
        }
        DllCall("ole32\PropVariantClear", "ptr", pv)
        ObjRelease(pStore)
        return name
    }
    static _Guid(str) {
        b := Buffer(16, 0)
        DllCall("ole32\CLSIDFromString", "wstr", str, "ptr", b, "hresult")
        return b
    }
    static _Policy() {
        static pf := 0
        if pf
            return pf
        DllCall("combase\RoInitialize", "int", 0)                        ; ok if already initialised
        hCls := this._HStr("Windows.Media.Internal.AudioPolicyConfig")
        try {
            for iid in this.IID_PolicyFactories {
                hr := DllCall("combase\RoGetActivationFactory", "ptr", hCls, "ptr", this._Guid(iid), "ptr*", &p := 0, "int")
                if (hr >= 0 && p)
                    return pf := p
            }
        } finally {
            this._HStrFree(hCls)
        }
        throw Error("AudioPolicyConfig factory not available on this Windows build")
    }
    static _HStr(s) {
        DllCall("combase\WindowsCreateString", "wstr", s, "uint", StrLen(s), "ptr*", &h := 0, "hresult")
        return h
    }
    static _HStrFree(h) {
        if h
            DllCall("combase\WindowsDeleteString", "ptr", h)
    }
    static _HStrRead(h) {
        if !h
            return ""
        p := DllCall("combase\WindowsGetStringRawBuffer", "ptr", h, "uint*", &len := 0, "ptr")
        return StrGet(p, len, "UTF-16")
    }
}