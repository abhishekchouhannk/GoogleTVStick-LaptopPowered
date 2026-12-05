#Requires AutoHotkey v2.0

; lib\Isolation.ahk - makes the LG behave like a separate device while Google TV owns it.
class Isolation {
    static Active := false
    static TvFocused := false        ; true only after the focus hotkey handed the keyboard to the TV
    static LastWork := 0             ; last foreground window on the Windows side
    static Tv := ""                  ; monitor object
    static _r := ""                  ; TV rect {L,T,R,B}
    static _trap := true
    static _ourPid := DllCall("GetCurrentProcessId", "uint")
    static _evHooks := []
    static _evCb := 0
    static _mouseHook := 0
    static _mouseCb := 0
    static _sweepFn := ""
    static _tries := Map()
    static _hiddenTaskbars := []
    static _revertAt := 0
    static _revertBurst := 0

    ; Shell / system surfaces that must never be moved
    static ShellClasses := Map(
        "Progman", 1, "WorkerW", 1, "Shell_TrayWnd", 1, "Shell_SecondaryTrayWnd", 1,
        "Windows.UI.Core.CoreWindow", 1, "XamlExplorerHostIslandWindow", 1, "MultitaskingViewFrame", 1,
        "ForegroundStaging", 1, "#32768", 1, "tooltips_class32", 1, "NotifyIconOverflowWindow", 1,
        "TopLevelWindowForOverflowXamlIsland", 1, "Shell_InputSwitchTopLevelWindow", 1,
        "EdgeUiInputTopWndClass", 1, "EdgeUiInputWndClass", 1, "SysShadow", 1, "Xaml_WindowedPopupClass", 1
    )

    static Enable(mon) {
        this.SetMonitor(mon)
        if this.Active
            return
        this.Active := true
        this.TvFocused := false
        this._trap := Config.Bool("Isolation", "TrapSystemKeysInTv", true)
        fg := W32.Foreground()
        if this._IsWorkWindow(fg)
            this.LastWork := fg
        if !this._evCb
            this._evCb := CallbackCreate(ObjBindMethod(this, "_OnEvent"), , 7)
        ; FOREGROUND, MOVESIZEEND, MINIMIZEEND, OBJECT_SHOW - all processes except ours
        for ev in [0x0003, 0x000B, 0x0017, 0x8002]
            this._evHooks.Push(DllCall("SetWinEventHook", "uint", ev, "uint", ev, "ptr", 0
                , "ptr", this._evCb, "uint", 0, "uint", 0, "uint", 0x0002, "ptr"))
        if Config.Bool("Isolation", "FenceMouse", true)
            this._FenceOn()
        if Config.Bool("Isolation", "HideTaskbarOnTv", true)
            this._HideTvTaskbar()
        this._ParkCursor()
        if !this._sweepFn
            this._sweepFn := ObjBindMethod(this, "Sweep")
        SetTimer(this._sweepFn, 500)
        this.Sweep()
        Logger.Info("Isolation ON (TV: " mon.Name ")")
    }

    static Disable() {
        if !this.Active
            return
        this.Active := false
        this.TvFocused := false
        SetTimer(this._sweepFn, 0)
        for h in this._evHooks
            DllCall("UnhookWinEvent", "ptr", h)
        this._evHooks := []
        this._FenceOff()
        this.KeepAwake(false)
        this._RestoreTaskbars()
        Logger.Info("Isolation OFF")
    }

    static SetMonitor(mon) {
        this.Tv := mon
        this._r := {L: mon.Left, T: mon.Top, R: mon.Right, B: mon.Bottom}
        if this.Active {
            this._RestoreTaskbars()
            if Config.Bool("Isolation", "HideTaskbarOnTv", true)
                this._HideTvTaskbar()
            this._ParkCursor()
        }
    }

    static KeepAwake(on) {
        if (on && Config.Bool("Isolation", "KeepAwake", true))
            DllCall("SetThreadExecutionState", "uint", 0x80000003)   ; CONTINUOUS | DISPLAY | SYSTEM
        else
            DllCall("SetThreadExecutionState", "uint", 0x80000000)   ; CONTINUOUS (release)
    }

    ; ---------- the ONE cross-environment action ----------
    static ToggleFocus(*) {
        if !(this.Active && Emulator.State = "running" && W32.IsWindow(Emulator.Main))
            return
        if (W32.Foreground() = Emulator.Main) {
            this.TvFocused := false
            Emulator.SetActivatable(false)
            this._ActivateWork()
            this._Osd("Keyboard -> Windows")
        } else {
            fg := W32.Foreground()
            if this._IsWorkWindow(fg)
                this.LastWork := fg
            this.TvFocused := true
            Emulator.SetActivatable(true)
            Emulator.Focus()
            this._Osd("Keyboard -> Google TV   (" App.KeyName(Config.Get("Hotkeys", "FocusToggle", "^!t")) " to return)")
        }
    }

    ; Used by the #HotIf trap below and to scope the management hotkeys
    static TrapKeys(*) {
        return this.Active && this._trap && Emulator.Main && W32.Foreground() = Emulator.Main
    }
    static Swallow(*) => 0

    ; ---------- periodic guard ----------
    static Sweep(*) {
        if !this.Active
            return
        for h in WinGetList()
            if this._IsForeignOnTv(h)
                this._Evict(h)
        if Config.Bool("Isolation", "HideTaskbarOnTv", true)
            this._HideTvTaskbar()
    }

    ; ---------- internals ----------
    static _OnEvent(hHook, event, hwnd, idObject, idChild, idThread, time) {
        if (!this.Active || !hwnd || idObject != 0 || idChild != 0)
            return
        if (event = 0x0003)
            this._OnForeground(hwnd)
        if (W32.Root(hwnd) = hwnd && this._IsForeignOnTv(hwnd))
            this._Evict(hwnd)
    }

    static _OnForeground(h) {
        if (Emulator.Main && h = Emulator.Main) {
            if !this.TvFocused {
                now := A_TickCount
                this._revertBurst := (now - this._revertAt < 2000) ? this._revertBurst + 1 : 1
                this._revertAt := now
                if (this._revertBurst <= 5) {
                    Logger.Info("Blocked unsolicited activation of the TV window")
                    Emulator.SetActivatable(false)
                    this._ActivateWork()
                }
            }
            return
        }
        if this.TvFocused {                    ; user clicked back into Windows
            this.TvFocused := false
            Emulator.SetActivatable(false)
        }
        if this._IsWorkWindow(h)
            this.LastWork := h
    }

    static _ActivateWork() {
        h := this.LastWork
        if !(h && W32.IsWindow(h) && W32.IsVisible(h) && !W32.IsIconic(h) && !this._OnTvRect(h))
            h := this._NextWorkWindow()
        try {
            if h
                WinActivate(h)
            else
                WinActivate("ahk_class Shell_TrayWnd")
        }
    }

    static _NextWorkWindow() {
        for h in WinGetList()
            if this._IsWorkWindow(h)
                return h
        return 0
    }

    static _IsWorkWindow(h) {
        if (!h || !W32.IsWindow(h) || !W32.IsVisible(h) || W32.IsCloaked(h) || W32.Root(h) != h)
            return false
        pid := W32.Pid(h)
        if (pid = this._ourPid || (Emulator.Main && h = Emulator.Main))
            return false
        if (W32.GetExStyle(h) & 0x80)                      ; tool windows
            return false
        if this.ShellClasses.Has(W32.ClassName(h))
            return false
        return !this._OnTvRect(h)
    }

    static _IsForeignOnTv(h) {
        if !IsObject(this._r)
            return false
        if (!W32.IsVisible(h) || W32.IsIconic(h) || W32.IsCloaked(h))
            return false
        pid := W32.Pid(h)
        if (pid = this._ourPid || (Emulator.Pid && pid = Emulator.Pid))
            return false
        if (W32.GetExStyle(h) & 0x20)                      ; WS_EX_TRANSPARENT click-through overlays
            return false
        if this.ShellClasses.Has(W32.ClassName(h))
            return false
        fr := W32.FrameRect(h), r := this._r
        ov := W32.Overlap(fr, r)
        if (ov.W < 8 || ov.H < 8)
            return false
        ; desktop-wide overlays that contain the whole TV and more can't be "moved off" it
        if (fr.L <= r.L && fr.T <= r.T && fr.R >= r.R && fr.B >= r.B
            && ((fr.R - fr.L) > (r.R - r.L) + 16 || (fr.B - fr.T) > (r.B - r.T) + 16))
            return false
        return true
    }

    static _Evict(h) {
        now := A_TickCount
        rec := this._tries.Has(h) ? this._tries[h] : {n: 0, since: now}
        if (now - rec.since > 60000)
            rec := {n: 0, since: now}
        rec.n += 1
        this._tries[h] := rec
        if (rec.n > 5) {
            if (rec.n = 6)
                Logger.Warn("Window keeps returning to the TV; ignoring it for 60 s: '" W32.Title(h) "' (" W32.ClassName(h) ")")
            return
        }
        wasMax := W32.IsZoomed(h)
        if wasMax
            W32.ShowWin(h, 9)                               ; SW_RESTORE so it can be moved
        wr := W32.Rect(h), fr := W32.FrameRect(h)
        tgt := this._TargetMonitor(fr)
        MonitorGetWorkArea(tgt, &l, &t, &rr, &b)
        fw := Min(fr.R - fr.L, rr - l), fh := Min(fr.B - fr.T, b - t)
        ov := W32.Overlap(fr, this._r)
        if (ov.W * ov.H * 2 > (fr.R - fr.L) * (fr.B - fr.T)) {    ; mostly on the TV -> centre on target
            fx := l + (rr - l - fw) // 2, fy := t + (b - t - fh) // 2
        } else {                                                   ; peeking onto the TV -> nudge back
            fx := Max(l, Min(fr.L, rr - fw)), fy := Max(t, Min(fr.T, b - fh))
        }
        dl := fr.L - wr.L, dt := fr.T - wr.T, dr := wr.R - fr.R, db := wr.B - fr.B   ; invisible borders
        W32.SetPos(h, 0, fx - dl, fy - dt, fw + dl + dr, fh + dt + db, 0x0004 | 0x0010)  ; NOZORDER|NOACTIVATE
        if wasMax
            W32.ShowWin(h, 3)                               ; re-maximize on the target monitor
        Logger.Info("Moved '" W32.Title(h) "' (" W32.ClassName(h) ") off the TV -> monitor #" tgt)
    }

    ; Work monitor with the largest overlap; else primary (or first non-TV monitor)
    static _TargetMonitor(fr) {
        best := 0, bestA := 0
        Loop MonitorGetCount() {
            if (A_Index = this.Tv.Index)
                continue
            MonitorGet(A_Index, &l, &t, &r, &b)
            ov := W32.Overlap(fr, {L: l, T: t, R: r, B: b})
            if (ov.W * ov.H > bestA)
                best := A_Index, bestA := ov.W * ov.H
        }
        if best
            return best
        p := MonitorGetPrimary()
        if (p != this.Tv.Index)
            return p
        Loop MonitorGetCount()
            if (A_Index != this.Tv.Index)
                return A_Index
        return p
    }

    static _OnTvRect(h) {
        if !IsObject(this._r)
            return false
        fr := W32.FrameRect(h), r := this._r
        cx := (fr.L + fr.R) // 2, cy := (fr.T + fr.B) // 2
        return (cx >= r.L && cx < r.R && cy >= r.T && cy < r.B)
    }

    ; ---- mouse fence (WH_MOUSE_LL): the cursor can never enter the TV ----
    static _FenceOn() {
        if this._mouseHook
            return
        if !this._mouseCb
            this._mouseCb := CallbackCreate(ObjBindMethod(this, "_OnMouse"), "F", 3)
        this._mouseHook := DllCall("SetWindowsHookExW", "int", 14, "ptr", this._mouseCb
            , "ptr", DllCall("GetModuleHandleW", "ptr", 0, "ptr"), "uint", 0, "ptr")
        if !this._mouseHook
            Logger.Warn("Mouse fence hook failed")
    }
    static _FenceOff() {
        if this._mouseHook
            DllCall("UnhookWindowsHookEx", "ptr", this._mouseHook), this._mouseHook := 0
    }
    static _OnMouse(nCode, wParam, lParam) {
        if (nCode >= 0 && wParam = 0x200 && this.Active) {          ; WM_MOUSEMOVE
            x := NumGet(lParam, 0, "int"), y := NumGet(lParam, 4, "int"), r := this._r
            if (x >= r.L && x < r.R && y >= r.T && y < r.B)
                return 1                                            ; swallow the move
        }
        return DllCall("CallNextHookEx", "ptr", 0, "int", nCode, "ptr", wParam, "ptr", lParam, "ptr")
    }

    static _ParkCursor() {
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "ptr", pt)
        x := NumGet(pt, 0, "int"), y := NumGet(pt, 4, "int"), r := this._r
        if (x >= r.L && x < r.R && y >= r.T && y < r.B) {
            p := this._TargetMonitor({L: 0, T: 0, R: 0, B: 0})
            MonitorGet(p, &l, &t, &rr, &b)
            DllCall("SetCursorPos", "int", (l + rr) // 2, "int", (t + b) // 2)
        }
    }

    ; ---- taskbar that Windows may show on the TV ----
    static _HideTvTaskbar() {
        for h in WinGetList("ahk_class Shell_SecondaryTrayWnd") {
            if this._OnTvRect(h) {
                W32.ShowWin(h, 0)
                this._hiddenTaskbars.Push(h)
                Logger.Info("Hid the Windows taskbar on the TV")
            }
        }
    }
    static _RestoreTaskbars() {
        for h in this._hiddenTaskbars
            if W32.IsWindow(h)
                W32.ShowWin(h, 8)                            ; SW_SHOWNA
        this._hiddenTaskbars := []
    }

    ; Small on-screen note on the laptop/monitor side (never on the TV)
    static _Osd(text) {
        p := this._TargetMonitor({L: 0, T: 0, R: 0, B: 0})
        MonitorGetWorkArea(p, &l, &t, &r, &b)
        CoordMode("ToolTip", "Screen")
        ToolTip(text, l + (r - l) // 2 - 160, b - 80, 19)
        SetTimer(() => ToolTip(, , , 19), -1800)
    }
}

; ---- While the TV has the keyboard, Windows-level shortcuts can't pull you out ----
#HotIf Isolation.TrapKeys()
*LWin::Isolation.Swallow()
*RWin::Isolation.Swallow()
!Tab::Isolation.Swallow()
!+Tab::Isolation.Swallow()
!Esc::Isolation.Swallow()
^Esc::Isolation.Swallow()
!F4::Isolation.Swallow()
!Space::Isolation.Swallow()
^+Esc::Isolation.Swallow()
#HotIf