; The boundary between the "stick" (TV) and the work environment (laptop + monitor).
;  * ONE hotkey swaps keyboard focus TV <-> previously active work window
;  * while the TV has focus: Win, Alt+Tab, Ctrl+Esc do nothing (no Start menu on the TV)
;  * the mouse pointer is fenced out of the TV
;  * normal windows that land on the TV are evicted to the laptop screen
;  * no display-off / idle lock while the TV runs
class Guard {
    static Enabled := false
    static Tv := ""
    static _work := []
    static _prev := 0
    static _mouseFn := ""
    static _evictFn := ""

    static Init() {
        this._mouseFn := ObjBindMethod(this, "_MouseTick")
        this._evictFn := ObjBindMethod(this, "_EvictTick")
        if Config.Bool("Isolation", "BlockWinKeyWhenTvFocused", true) {
            HotIf((*) => Guard.TvFocused())
            for k in ["*LWin", "*RWin", "!Tab", "!+Tab", "^!Tab", "!Escape", "^Escape"]
                try Hotkey(k, (*) => 0)
            HotIf()
        }
    }

    static Enable(tvMon) {
        this.Tv := tvMon
        this._work := []
        for m in Monitors.List()
            if (m.Index != tvMon.Index)
                this._work.Push(m)
        this.Enabled := true
        if Config.Bool("Isolation", "KeepAwake", true)
            DllCall("SetThreadExecutionState", "uint", 0x80000003)      ; CONTINUOUS|SYSTEM|DISPLAY
        if Config.Bool("Isolation", "MouseGuard", true)
            SetTimer(this._mouseFn, 25)
        if Config.Bool("Isolation", "EvictWindowsFromTv", true)
            SetTimer(this._evictFn, 1000)
        Logger.Info("Isolation guard ON")
    }

    static Disable() {
        if !this.Enabled
            return
        this.Enabled := false
        SetTimer(this._mouseFn, 0), SetTimer(this._evictFn, 0)
        DllCall("SetThreadExecutionState", "uint", 0x80000000)
        Logger.Info("Isolation guard OFF (TV is a normal display)")
    }

    static TvFocused() => this.Enabled && Emulator.Main && (DllCall("GetForegroundWindow", "ptr") = Emulator.Main)

    ; ---- the single bridge ----
    static ToggleFocus() {
        if !W32.IsWindow(Emulator.Main) {
            TrayTip("Google TV isn't running.", "Google TV Host", "Icon!")
            return
        }
        fg := DllCall("GetForegroundWindow", "ptr")
        if (fg = Emulator.Main) {
            this._ActivateWork()
        } else {
            this._prev := fg
            if Emulator.Focus()
                Logger.Info("Focus -> Google TV")
            else
                Logger.Warn("Could not give the emulator focus")
        }
    }

    ; ---- internals ----
    static _ActivateWork() {
        h := this._prev
        if !(h && W32.IsWindow(h) && W32.IsVisible(h) && !this._OnTv(h))
            h := this._FindWorkWindow()
        try {
            if h
                WinActivate(h)
            else
                WinActivate("ahk_class Shell_TrayWnd")
        }
        Logger.Info("Focus -> work environment")
    }
    static _FindWorkWindow() {
        for h in WinGetList() {
            if (h = Emulator.Main || h = Loader.Hwnd || this._OnTv(h))
                continue
            if !(W32.GetStyle(h) & 0x00C00000) || (W32.GetExStyle(h) & 0x80) || (W32.Title(h) = "")
                continue
            return h
        }
        return 0
    }
    static _OnTv(h) {
        if !IsObject(this.Tv)
            return false
        rc := W32.Rect(h), r := this.Tv
        cx := (rc.L + rc.R) // 2, cy := (rc.T + rc.B) // 2
        return (cx >= r.Left && cx < r.Right && cy >= r.Top && cy < r.Bottom)
    }

    static _MouseTick() {
        if !IsObject(this.Tv) || !this._work.Length
            return
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "ptr", pt)
        x := NumGet(pt, 0, "int"), y := NumGet(pt, 4, "int")
        r := this.Tv
        if (x < r.Left || x >= r.Right || y < r.Top || y >= r.Bottom)
            return
        best := "", bestD := 1.0e18                                      ; nearest point on a work display
        for m in this._work {
            cx := Min(Max(x, m.Left), m.Right - 1), cy := Min(Max(y, m.Top), m.Bottom - 1)
            d := (cx - x) ** 2 + (cy - y) ** 2
            if (d < bestD)
                best := {X: cx, Y: cy}, bestD := d
        }
        if best
            DllCall("SetCursorPos", "int", best.X, "int", best.Y)
    }

    static _EvictTick() {
        if !this.Enabled || !IsObject(this.Tv)
            return
        for h in WinGetList() {
            if (h = Emulator.Main || h = Loader.Hwnd)
                continue
            if (Emulator.Pid && W32.Pid(h) = Emulator.Pid)
                continue
            if !(W32.GetStyle(h) & 0x00C00000) || (W32.GetExStyle(h) & 0x80) || (W32.Title(h) = "")
                continue                                                 ; only normal captioned app windows
            if this._OnTv(h)
                this._MoveToWork(h)
        }
    }
    static _MoveToWork(h) {
        target := this._work.Length ? this._work[1].Index : MonitorGetPrimary()
        MonitorGetWorkArea(target, &l, &t, &r, &b)
        if W32.IsIconic(h) || (W32.GetStyle(h) & 0x01000000)
            W32.ShowWin(h, 9)
        rc := W32.Rect(h), w := rc.R - rc.L, hh := rc.B - rc.T
        W32.SetPos(h, 0, l + (r - l - w) // 2, t + (b - t - hh) // 2, 0, 0, 0x0001 | 0x0004 | 0x0010) ; NOSIZE|NOZORDER|NOACTIVATE
        Logger.Info("Evicted '" W32.Title(h) "' from the TV")
    }
}