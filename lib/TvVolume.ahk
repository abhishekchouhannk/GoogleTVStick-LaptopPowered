; lib\TvVolume.ahk - remote volume/mute acts on the LG's HDMI audio endpoint only (never the laptop),
; plus a small on-TV OSD. Google TV's own volume is fixed in this image, so "guest" mode is optional.
class TvVolume {
    static _osd := ""
    static _txt := ""
    static _hideFn := ""

    static Mode => StrLower(Trim(Config.Get("Remote", "VolumeMode", "endpoint")))

    static Step(dir) {
        if (this.Mode = "guest")
            return EmuConsole.Tap(dir > 0 ? "KEY_VOLUMEUP" : "KEY_VOLUMEDOWN")
        if (this.Mode != "endpoint")
            return
        ep := this._Endpoint()
        if !IsObject(ep)
            return this.Osd("TV audio device not found")
        v := 0.0
        ComCall(9, ep, "float*", &v)                                       ; GetMasterVolumeLevelScalar
        v := Max(0.0, Min(1.0, v + dir * Config.Int("Remote", "VolumeStepPct", 4) / 100))
        ComCall(7, ep, "float", v, "ptr", 0)                               ; SetMasterVolumeLevelScalar
        if (dir > 0)
            ComCall(14, ep, "int", 0, "ptr", 0)                            ; volume up also unmutes
        this.Osd("TV volume  " Round(v * 100) "%")
    }

    static ToggleMute() {
        if (this.Mode = "guest")
            return EmuConsole.Tap("KEY_MUTE")
        if (this.Mode != "endpoint")
            return
        ep := this._Endpoint()
        if !IsObject(ep)
            return
        m := 0
        ComCall(15, ep, "int*", &m)                                        ; GetMute
        ComCall(14, ep, "int", m ? 0 : 1, "ptr", 0)                        ; SetMute
        this.Osd(m ? "TV sound on" : "TV muted")
    }

    static Osd(text) {
        if !Config.Bool("Remote", "ShowTvOsd", true) || Emulator.State != "running" || !IsObject(Emulator.Mon)
            return
        if !this._osd {
            g := Gui("-Caption +ToolWindow +AlwaysOnTop -DPIScale +E0x08000020", "GoogleTVHost OSD")  ; no-activate, click-through
            g.BackColor := "202124"
            g.MarginX := 0, g.MarginY := 0
            g.SetFont("s16 cFFFFFF", "Segoe UI")
            this._txt := g.AddText("x0 y0 w380 h56 Center 0x200 Background202124", "")
            this._osd := g
            this._hideFn := ObjBindMethod(this, "_Hide")
        }
        m := Emulator.Mon, w := 380, h := 56
        this._txt.Text := text
        this._osd.Show(Format("x{} y{} w{} h{} NoActivate", m.Left + (m.Width - w) // 2, m.Bottom - h - m.Height // 12, w, h))
        W32.SetPos(this._osd.Hwnd, W32.HWND_TOPMOST, 0, 0, 0, 0, 0x0013)
        SetTimer(this._hideFn, -1500)
    }

    static _Hide(*) {
        if this._osd
            this._osd.Hide()
    }

    static _Endpoint() {
        dev := AudioRouting.FindTvDevice()
        if !IsObject(dev)
            return ""
        p := 0, pv := 0
        try {
            ComCall(5, CoreAudio.Enumerator(), "wstr", dev.Id, "ptr*", &p)             ; GetDevice
            d := ComValue(13, p)
            ComCall(3, d, "ptr", CoreAudio.Guid("{5CDF2C82-841E-4546-9722-0CF74078229A}"), "uint", 23, "ptr", 0, "ptr*", &pv)
            return ComValue(13, pv)                                                    ; IAudioEndpointVolume
        }
        return ""
    }
}