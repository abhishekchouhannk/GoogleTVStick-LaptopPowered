; lib\Audio.ahk - Windows Core Audio via raw COM (no external tools).
;   CoreAudio   : endpoints, default device (get/set), per-process sessions, volume, peak meter
;   AudioPolicy : per-app output device (same API Windows Settings > Volume mixer uses)

class CoreAudio {
    static CLSID_Enum := "{BCDE0395-E52F-467C-8E3D-C4579291692E}"
    static IID_Enum := "{A95664D2-9614-4F35-A746-DE8DB63617E6}"

    static Enumerator() => ComObject(this.CLSID_Enum, this.IID_Enum)

    static Guid(str) {
        buf := Buffer(16, 0)
        DllCall("ole32\CLSIDFromString", "wstr", str, "ptr", buf, "hresult")
        return buf
    }

    ; Active render endpoints -> Array of {Id, Name}
    static RenderDevices() {
        out := []
        for d in this._Devices()
            out.Push({Id: d.Id, Name: d.Name})
        return out
    }

    ; role: 0 = console, 1 = multimedia, 2 = communications
    static DefaultRenderId(role := 1) {
        p := 0
        try ComCall(4, this.Enumerator(), "int", 0, "int", role, "ptr*", &p)
        catch
            return ""
        return this._DeviceId(ComValue(13, p))
    }

    ; Sets the *system* default output for one role (IPolicyConfig::SetDefaultEndpoint)
    static SetDefaultRender(id, role) {
        pc := ComObject("{870AF99C-171D-4F9E-AF0D-E63DF40C2BC9}", "{F8679F50-850A-41CF-9C72-430F290290C8}")
        ComCall(13, pc, "wstr", id, "int", role)
    }

    ; All audio sessions (on any active render device) owned by the given PIDs.
    ; pidSet: Map(pid, true) -> Array of {Pid, DeviceId, Device, State, Volume, Muted, Peak, Vol}
    static SessionsFor(pidSet) {
        out := []
        iidMgr2 := this.Guid("{77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F}")
        for d in this._Devices() {
            pMgr := 0
            try ComCall(3, d.Dev, "ptr", iidMgr2, "uint", 23, "ptr", 0, "ptr*", &pMgr)   ; IMMDevice::Activate
            catch
                continue
            mgr := ComValue(13, pMgr)
            pEnum := 0
            ComCall(5, mgr, "ptr*", &pEnum)                    ; GetSessionEnumerator
            sessions := ComValue(13, pEnum)
            cnt := 0
            ComCall(3, sessions, "int*", &cnt)
            Loop cnt {
                pCtl := 0
                ComCall(4, sessions, "int", A_Index - 1, "ptr*", &pCtl)
                ctl := ComValue(13, pCtl)
                try {
                    ctl2 := ComObjQuery(ctl, "{BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D}")
                    pid := 0
                    ComCall(14, ctl2, "uint*", &pid)               ; GetProcessId
                    if !pidSet.Has(pid)
                        continue
                    state := 0
                    ComCall(3, ctl, "int*", &state)                ; GetState
                    vol := ComObjQuery(ctl, "{87CE5498-68D6-44E5-9215-6DA47EF883D8}")
                    lvl := 0.0, mute := 0
                    ComCall(4, vol, "float*", &lvl)                ; GetMasterVolume
                    ComCall(6, vol, "int*", &mute)                 ; GetMute
                    peak := 0.0
                    try {
                        meter := ComObjQuery(ctl, "{C02216F6-8C67-4B5B-9D00-D008E73E0064}")
                        ComCall(3, meter, "float*", &peak)         ; GetPeakValue
                    }
                    out.Push({Pid: pid, DeviceId: d.Id, Device: d.Name, State: state
                        , Volume: lvl, Muted: mute, Peak: peak, Vol: vol})
                }
            }
        }
        return out
    }

    static SetSessionVolume(session, level := 1.0, mute := false) {
        ComCall(3, session.Vol, "float", level, "ptr", 0)      ; SetMasterVolume
        ComCall(5, session.Vol, "int", mute ? 1 : 0, "ptr", 0) ; SetMute
    }

    ; --- internals ---
    static _Devices() {
        out := []
        pColl := 0
        ComCall(3, this.Enumerator(), "int", 0, "uint", 1, "ptr*", &pColl)   ; eRender, DEVICE_STATE_ACTIVE
        coll := ComValue(13, pColl)
        n := 0
        ComCall(3, coll, "uint*", &n)
        Loop n {
            pDev := 0
            ComCall(4, coll, "uint", A_Index - 1, "ptr*", &pDev)
            dev := ComValue(13, pDev)
            out.Push({Dev: dev, Id: this._DeviceId(dev), Name: this._FriendlyName(dev)})
        }
        return out
    }
    static _DeviceId(dev) {
        p := 0
        ComCall(5, dev, "ptr*", &p)
        s := StrGet(p, "UTF-16")
        DllCall("ole32\CoTaskMemFree", "ptr", p)
        return s
    }
    static _FriendlyName(dev) {
        ps := 0
        ComCall(4, dev, "uint", 0, "ptr*", &ps)                ; OpenPropertyStore(STGM_READ)
        store := ComValue(13, ps)
        key := Buffer(20, 0)                                   ; PKEY_Device_FriendlyName
        DllCall("ole32\CLSIDFromString", "wstr", "{A45C254E-DF1C-4EFD-8020-67D146A850E0}", "ptr", key)
        NumPut("uint", 14, key, 16)
        pv := Buffer(24, 0)
        ComCall(5, store, "ptr", key, "ptr", pv)
        name := (NumGet(pv, 0, "ushort") = 31) ? StrGet(NumGet(pv, 8, "ptr"), "UTF-16") : ""   ; VT_LPWSTR
        DllCall("ole32\PropVariantClear", "ptr", pv)
        return name
    }
    ; IAudioEndpointVolume for one render endpoint (by MMDevice id)
    static EndpointVolume(id) {
        p := 0
        ComCall(5, this.Enumerator(), "wstr", id, "ptr*", &p)          ; GetDevice
        dev := ComValue(13, p)
        pv := 0
        ComCall(3, dev, "ptr", this.Guid("{5CDF2C82-841E-4546-9722-0CF74078229A}"), "uint", 23, "ptr", 0, "ptr*", &pv)
        return ComValue(13, pv)
    }
    static GetVolume(ev) {
        v := 0.0
        ComCall(9, ev, "float*", &v)                                   ; GetMasterVolumeLevelScalar
        return v
    }
    static SetVolume(ev, v) => ComCall(7, ev, "float", v, "ptr", 0)    ; SetMasterVolumeLevelScalar
    static GetMute(ev) {
        m := 0
        ComCall(15, ev, "int*", &m)
        return m
    }
    static SetMute(ev, m) => ComCall(14, ev, "int", m ? 1 : 0, "ptr", 0)
}

; Per-application default output device. Undocumented WinRT factory
; "Windows.Media.Internal.AudioPolicyConfig" (used by Windows Settings, EarTrumpet, SoundSwitch).
; The choice is persisted by Windows per executable, so it survives emulator restarts.
class AudioPolicy {
    static _f := 0
    static RENDER_IFACE := "#{e6327cad-dcec-4949-ae8a-991e976a79d2}"

    static Factory() {
        if this._f
            return this._f
        DllCall("combase\RoInitialize", "int", 0, "int")        ; S_FALSE if COM already up - fine
        name := "Windows.Media.Internal.AudioPolicyConfig"
        hs := 0
        DllCall("combase\WindowsCreateString", "wstr", name, "uint", StrLen(name), "ptr*", &hs, "int")
        ; Win10 21H2+/Win11 IID first, then the older one
        for iid in ["{ab3d4648-e242-459f-b02f-541c70306324}", "{2a59116d-6c4f-45e0-a74f-707e3fef9258}"] {
            f := 0
            if (DllCall("combase\RoGetActivationFactory", "ptr", hs, "ptr", CoreAudio.Guid(iid), "ptr*", &f, "int") = 0 && f) {
                this._f := f
                break
            }
        }
        DllCall("combase\WindowsDeleteString", "ptr", hs)
        if !this._f
            throw Error("Per-app audio routing API is not available on this Windows build")
        return this._f
    }

    ; mmDeviceId = "{0.0.0.00000000}.{guid}" (from CoreAudio). "" = reset to system default.
    static SetForPid(pid, mmDeviceId) {
        f := this.Factory()
        hs := 0
        if (mmDeviceId != "") {
            full := "\\?\SWD#MMDEVAPI#" mmDeviceId this.RENDER_IFACE
            DllCall("combase\WindowsCreateString", "wstr", full, "uint", StrLen(full), "ptr*", &hs, "int")
        }
        try {
            ComCall(25, f, "uint", pid, "int", 0, "int", 0, "ptr", hs)   ; SetPersistedDefaultAudioEndpoint(eRender, eConsole)
            ComCall(25, f, "uint", pid, "int", 0, "int", 1, "ptr", hs)   ; ... eMultimedia
        } finally {
            if hs
                DllCall("combase\WindowsDeleteString", "ptr", hs)
        }
    }

    ; -> "{0.0.0.00000000}.{guid}" or "" when the app follows the system default
    static GetForPid(pid) {
        f := this.Factory(), hs := 0
        ComCall(26, f, "uint", pid, "int", 0, "int", 1, "ptr*", &hs)    ; GetPersistedDefaultAudioEndpoint
        if !hs
            return ""
        len := 0
        p := DllCall("combase\WindowsGetStringRawBuffer", "ptr", hs, "uint*", &len, "ptr")
        s := StrGet(p, len, "UTF-16")
        DllCall("combase\WindowsDeleteString", "ptr", hs)
        return RegExMatch(s, "i)MMDEVAPI#(\{[^#]+)#", &m) ? m[1] : s
    }
}