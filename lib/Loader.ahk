; Black full-screen cover for boot/shutdown (4 pulsing dots), which then
; turns into a black backdrop *behind* the emulator so the TV never shows Windows.
class Loader {
    static Gui := ""
    static Hwnd := 0
    static Dots := []
    static Colors := ["4285F4", "EA4335", "FBBC05", "34A853"]
    static DimColors := []
    static MsgCtrl := ""
    static _step := 0
    static _animFn := ""

    static Show(mon, msg := "") {
        if !this.Gui
            this._Build()
        W32.DpiAware()
        w := mon.Width, h := mon.Height
        d := Max(40, h // 18), gap := d // 3
        x0 := (w - (4 * d + 3 * gap)) // 2, y0 := (h - d) // 2
        fs := Max(12, Round(d * 0.42))
        for i, c in this.Dots {
            c.SetFont("s" fs)
            c.Move(x0 + (i - 1) * (d + gap), y0, d, d)
            c.Visible := true
        }
        this.MsgCtrl.Move(w // 10, y0 + 2 * d, w * 8 // 10, d * 2)
        this.MsgCtrl.Text := msg
        this.MsgCtrl.Visible := (msg != "")
        this.Gui.Opt("+AlwaysOnTop")
        this.Gui.Show(Format("x{} y{} w{} h{} NoActivate", mon.Left, mon.Top, w, h))
        try WinSetTransparent("Off", this.Hwnd)
        this.RaiseAbove()
        SetTimer(this._animFn, 160)
    }

    static RaiseAbove() {
        if this.Hwnd
            W32.SetPos(this.Hwnd, W32.HWND_TOPMOST, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010) ; NOSIZE|NOMOVE|NOACTIVATE
    }

    ; Fade out to reveal the emulator, then stay as an opaque black backdrop beneath it.
    static FadeToBackdrop(ms := 450, belowHwnd := 0) {
        if !this.Gui
            return
        steps := 15
        Loop steps {
            WinSetTransparent(Round(255 * (1 - A_Index / steps)), this.Hwnd)
            Sleep(ms // steps)
        }
        this._AsBackdrop(belowHwnd)
    }

    static Backdrop(mon, belowHwnd := 0) {
        if !this.Gui
            this._Build()
        this._HideContent()
        this.Gui.Opt("-AlwaysOnTop")
        this.Gui.Show(Format("x{} y{} w{} h{} NoActivate", mon.Left, mon.Top, mon.Width, mon.Height))
        this._AsBackdrop(belowHwnd)
    }

    static Hide() {
        if !this.Gui
            return
        SetTimer(this._animFn, 0)
        this.Gui.Hide()
    }

    ; --- internals ---
    static _Build() {
        W32.DpiAware()
        g := Gui("-Caption +ToolWindow +AlwaysOnTop -DPIScale +E0x08000000", "GoogleTVHost") ; WS_EX_NOACTIVATE
        g.BackColor := "000000"
        g.MarginX := 0, g.MarginY := 0
        g.SetFont("s28", "Segoe UI")
        this.Dots := [], this.DimColors := []
        for col in this.Colors {
            this.Dots.Push(g.AddText("x0 y0 w60 h60 Center 0x200 Background000000 c" col, Chr(0x25CF)))
            this.DimColors.Push(this._Dim(col))
        }
        g.SetFont("s14 c9AA0A6", "Segoe UI")
        this.MsgCtrl := g.AddText("x0 y0 w100 h80 Center Background000000", "")
        this.Gui := g
        this.Hwnd := g.Hwnd
        this._animFn := ObjBindMethod(this, "_Tick")
    }
    static _AsBackdrop(belowHwnd) {
        this._HideContent()
        this.Gui.Opt("-AlwaysOnTop")                 ; drop below the (topmost) emulator
        if belowHwnd                                 ; non-topmost emulator: tuck in right under it
            W32.SetPos(this.Hwnd, belowHwnd, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010)
        try WinSetTransparent("Off", this.Hwnd)
    }
    static _HideContent() {
        SetTimer(this._animFn, 0)
        for c in this.Dots
            c.Visible := false
        this.MsgCtrl.Visible := false
    }
    static _Tick() {
        this._step := Mod(this._step + 1, 4)
        for i, c in this.Dots
            c.SetFont("c" ((i - 1 = this._step) ? this.Colors[i] : this.DimColors[i]))
    }
    static _Dim(hex, f := 0.28) {
        v := Integer("0x" hex)
        return Format("{:02X}{:02X}{:02X}", Round(((v >> 16) & 0xFF) * f), Round(((v >> 8) & 0xFF) * f), Round((v & 0xFF) * f))
    }
}