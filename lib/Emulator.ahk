class Emulator {
    static Avd := "GoogleTV"
    static Port := 5554
    static Serial := "emulator-5554"
    static Main := 0
    static Pid := 0
    static Mon := ""
    static State := "stopped"          ; stopped | starting | running | stopping
    static OnExited := ""
    static NextColdBoot := false

    static _launcherPid := 0
    static _hook := 0
    static _hookCb := 0
    static _watchFn := ""
    static _sweepFn := ""
    static _moved := Map()
    static _fixCount := 0
    static _fixSince := 0
    static _fillWarned := false

    static KeepOnTop => Config.Bool("Display", "KeepOnTop", true)
    static HideChrome => Config.Bool("Display", "HideEmulatorChrome", true)
    static Composited => StrLower(Config.Get("Display", "FillMode", "exact")) = "composited"
    static Tol => this.Composited ? 4 : 1
    static TitleRegex => "^Android Emulator - \Q" this.Avd "\E:" this.Port "\b"

    static Init() {
        this.Avd := Config.Get("Emulator", "AvdName", "GoogleTV")
        this.Port := Config.Int("Emulator", "ConsolePort", 5554)
        this.Serial := "emulator-" this.Port
        this._watchFn := ObjBindMethod(this, "_Watchdog")
        this._sweepFn := ObjBindMethod(this, "SweepAux")
        if !DirExist(Sdk.AvdDir(this.Avd))
            throw Error("AVD '" this.Avd "' not found in " Sdk.AvdHome "`nRun setup\Setup-GoogleTV-AVD.ps1 first.")
    }

    ; The rectangle the emulator window should occupy.
    ; composited: 2x1 px smaller -> not "exactly fullscreen" -> DWM composes it (v-synced).
    static TargetRect() {
        m := this.Mon
        if this.Composited
            return {Left: m.Left, Top: m.Top, Width: m.Width - 2, Height: m.Height - 1}
        return {Left: m.Left, Top: m.Top, Width: m.Width, Height: m.Height}
    }

    ; ================= lifecycle =================
    static Launch() {
        if Config.Bool("Emulator", "DisableQtDpiScaling", true) {
            EnvSet("QT_ENABLE_HIGHDPI_SCALING", "0")
            EnvSet("QT_AUTO_SCREEN_SCALE_FACTOR", "0")
            EnvSet("QT_SCALE_FACTOR", "1")
        }
        args := "-avd " this.Avd " -port " this.Port
            . " -gpu " Config.Get("Emulator", "GpuMode", "host")
            . " -no-boot-anim -netdelay none -netspeed full"
            . " -camera-back none -camera-front none"
        if (Config.Bool("Emulator", "ForceColdBoot", false) || this.NextColdBoot)
            args .= " -no-snapshot-load"
        this.NextColdBoot := false
        if ((extra := Trim(Config.Get("Emulator", "ExtraArgs", ""))) != "")
            args .= " " extra
        logFile := Logger.Dir "\emulator.log"
        Logger.Info("Launching emulator: " args)
        Run(A_ComSpec ' /c ""' Sdk.EmulatorExe '" ' args ' > "' logFile '" 2>&1"', Sdk.Root "\emulator", "Hide", &pid)
        this._launcherPid := pid
    }

    static PrePosition(mon) {
        f := Sdk.AvdDir(this.Avd) "\emulator-user.ini"
        try {
            txt := FileExist(f) ? FileRead(f) : ""
            txt := this._SetKv(txt, "window.x", mon.Left)
            txt := this._SetKv(txt, "window.y", mon.Top)
            fo := FileOpen(f, "w", "UTF-8-RAW"), fo.Write(txt), fo.Close()
        } catch as e {
            Logger.Warn("Could not pre-position window: " e.Message)
        }
    }

    static WaitMain(timeoutSec, cancelled) {
        deadline := A_TickCount + timeoutSec * 1000
        while (A_TickCount < deadline) {
            if cancelled()
                return 0
            if (h := this.FindMain())
                return h
            if (this._launcherPid && !ProcessExist(this._launcherPid) && !ProcessExist("qemu-system-x86_64.exe")) {
                Logger.Error("Emulator exited during launch. Tail of emulator.log:`n" this.LogTail())
                return 0
            }
            Sleep(250)
        }
        return 0
    }

    static FindMain() {
        old := A_DetectHiddenWindows
        A_DetectHiddenWindows := true
        best := 0, bestScore := -1
        for h in WinGetList() {
            if !RegExMatch(W32.Title(h), this.TitleRegex)
                continue
            r := W32.Rect(h)
            score := (r.R - r.L) * (r.B - r.T) + (W32.IsVisible(h) ? 1 << 40 : 0)
            if (score > bestScore)
                best := h, bestScore := score
        }
        A_DetectHiddenWindows := old
        return best
    }

    static Attach(hwnd) {
        this.Main := hwnd
        this.Pid := W32.Pid(hwnd)
        this._moved := Map()
        this._fillWarned := false
        Logger.Info(Format("Attached to emulator window 0x{:X} (pid {})", hwnd, this.Pid))
        this._InstallHook()
        if !W32.IsVisible(hwnd)
            W32.ShowWin(hwnd, 8)
        this.Snap()
        this.SweepAux()
        SetTimer(this._watchFn, 1000)
    }

    static WaitBoot(timeoutSec, cancelled) {
        deadline := A_TickCount + timeoutSec * 1000
        Sdk.RunCapture('"' Sdk.AdbExe '" start-server', 20000)
        while (A_TickCount < deadline) {
            if cancelled() || !this.IsAlive()
                return false
            if (this.Shell("getprop sys.boot_completed", 5000) = "1")
                return true
            Sleep(1000)
        }
        return false
    }

    static PostBoot() {
        keys := "224"                                   ; KEYCODE_WAKEUP
        if Config.Bool("Emulator", "GoHomeOnStart", true)
            keys .= " 3"                                ; KEYCODE_HOME
        this.Shell("input keyevent " keys, 10000)
        this.EnsureGuestVolume()
    }

    ; Android media volume -> max, so the TV's own volume is the only volume control.
    static EnsureGuestVolume() {
        if !Config.Bool("Audio", "GuestVolumeMax", true)
            return
        info := this.Shell("cmd media_session volume --stream 3 --get", 10000)
        max := 15
        if RegExMatch(info, "range \[\d+\.\.(\d+)\]", &m)
            max := Integer(m[1])
        this.Shell("cmd media_session volume --stream 3 --set " max, 10000)
        Logger.Info("Guest media volume -> " max " (" info ")")
    }

    static SaveSnapshot() => this.Console("avd snapshot save default_boot", 120000)

    static Shutdown(timeoutSec := 90) {
        if !this.IsAlive()
            return this._Cleanup(true)
        this.State := "stopping"
        SetTimer(this._watchFn, 0)
        Logger.Info("Graceful shutdown: WM_CLOSE (saves Quick Boot snapshot)")
        this.Shell("input keyevent 127", 5000)          ; MEDIA_PAUSE
        if W32.IsWindow(this.Main)
            W32.Post(this.Main, 0x0010)
        if this._WaitExit(timeoutSec)
            return this._Cleanup(true)
        Logger.Warn("Window close timed out; 'adb emu kill'")
        this.Console("kill", 15000)
        if this._WaitExit(30)
            return this._Cleanup(true)
        Logger.Error("Force-terminating emulator (next start will cold-boot)")
        try ProcessClose(this.Pid)
        this._WaitExit(10)
        return this._Cleanup(false)
    }

    static IsAlive() {
        if (this.Pid && ProcessExist(this.Pid))
            return true
        if (h := this.FindMain()) {
            this.Main := h, this.Pid := W32.Pid(h)
            return true
        }
        return false
    }

    ; ================= window shaping =================
    static Snap() {
        h := this.Main
        if !W32.IsWindow(h) || !IsObject(this.Mon)
            return false
        W32.DpiAware()
        t := this.TargetRect()
        if W32.IsIconic(h)
            W32.ShowWin(h, 9)
        st := W32.GetStyle(h)
        if (st & 0x01000000)
            W32.ShowWin(h, 9), st := W32.GetStyle(h)
        newSt := st & ~(0x00C00000 | 0x00040000 | 0x00080000 | 0x00020000 | 0x00010000)
        ex := W32.GetExStyle(h)
        newEx := ex & ~(0x00000001 | 0x00000100 | 0x00000200 | 0x00020000)
        if (newSt != st)
            W32.SetStyle(h, newSt)
        if (newEx != ex)
            W32.SetExStyle(h, newEx)
        after := (this.State = "running" && this.KeepOnTop) ? W32.HWND_TOPMOST : W32.HWND_NOTOPMOST
        W32.SetPos(h, after, t.Left, t.Top, t.Width, t.Height, 0x0010 | 0x0020 | 0x0040)
        W32.NoRoundCorners(h)
        return true
    }

    static Focus() {
        if !W32.IsWindow(this.Main)
            return false
        try WinActivate(this.Main)
        return DllCall("GetForegroundWindow", "ptr") = this.Main
    }

    static SweepAux() {
        if !this.Pid
            return
        for h in this._ProcessWindows()
            if (h != this.Main)
                this._HandleAux(h)
    }

    static VerifyFill() {
        if (this.State != "running") || !W32.IsWindow(this.Main)
            return
        t := this.TargetRect(), tol := this.Tol + 1
        if !(sub := this._RenderChild()) {
            Logger.Info("Render surface 'subWin' not found - fill check skipped")
            return
        }
        c := W32.Rect(sub)
        cw := c.R - c.L, ch := c.B - c.T
        if (Abs(cw - t.Width) <= tol && Abs(ch - t.Height) <= tol && Abs(c.L - t.Left) <= tol && Abs(c.T - t.Top) <= tol) {
            Logger.Info(Format("Display fill OK: {}x{} ({})", cw, ch, this.Composited ? "composited" : "exact"))
            return true
        }
        hint := (cw < t.Width || ch < t.Height)
            ? "Letterboxed: 16:9 TV mode (not 4096x2160), 100% scale, no taskbar on the TV."
            : "Oversized/zoomed: set the TV to 100% scale."
        Logger.Warn(Format("Render surface {}x{} at ({},{}) vs target {}x{} at ({},{}). {}"
            , cw, ch, c.L, c.T, t.Width, t.Height, t.Left, t.Top, hint))
        if !this._fillWarned {
            this._fillWarned := true
            try TrayTip("Google TV isn't filling the TV exactly - see logs\host.log", "Google TV Host", "Icon!")
        }
        return false
    }

    ; ================= adb =================
    static Shell(cmd, timeoutMs := 15000) => Sdk.RunCapture('"' Sdk.AdbExe '" -s ' this.Serial ' shell ' cmd, timeoutMs)
    static Console(cmd, timeoutMs := 15000) => Sdk.RunCapture('"' Sdk.AdbExe '" -s ' this.Serial ' emu ' cmd, timeoutMs)
    static LogTail(n := 15) {
        try {
            lines := StrSplit(RTrim(FileRead(Logger.Dir "\emulator.log"), "`r`n"), "`n", "`r")
            s := "", start := Max(1, lines.Length - n + 1)
            Loop lines.Length - start + 1
                s .= lines[start + A_Index - 1] "`n"
            return s
        }
        return ""
    }

    ; ================= internals =================
    static _Watchdog() {
        if (this.State != "starting" && this.State != "running")
            return
        if !W32.IsWindow(this.Main) {
            if (h := this.FindMain()) {
                Logger.Info("Emulator window re-created; re-attaching")
                return this.Attach(h)
            }
            if (this.Pid && ProcessExist(this.Pid))
                return
            Logger.Warn("Emulator exited unexpectedly")
            this._Cleanup()
            if this.OnExited
                this.OnExited.Call()
            return
        }
        this.SweepAux()
        if (this.State = "starting") {
            if !this._GeometryOk() || (W32.GetExStyle(this.Main) & 0x8)
                this.Snap()
            return
        }
        if !this._GeometryOk() {
            if (A_TickCount - this._fixSince > 60000)
                this._fixSince := A_TickCount, this._fixCount := 0
            this._fixCount++
            if (this._fixCount <= 5) {
                Logger.Info("Emulator window drifted; re-snapping")
                this.Snap()
            } else if (this._fixCount = 6) {
                Logger.Warn("Emulator keeps resizing itself; pausing re-snap for 60 s.")
            }
        } else if (this.KeepOnTop && !(W32.GetExStyle(this.Main) & 0x8)) {
            this.Snap()
        }
    }

    static _GeometryOk() {
        r := W32.Rect(this.Main), t := this.TargetRect(), tol := this.Tol
        return !W32.IsIconic(this.Main) && W32.IsVisible(this.Main)
            && Abs(r.L - t.Left) <= tol && Abs(r.T - t.Top) <= tol
            && Abs((r.R - r.L) - t.Width) <= tol && Abs((r.B - r.T) - t.Height) <= tol
    }

    static _HandleAux(h) {
        if (h = this.Main) || !W32.IsWindow(h) || !W32.IsVisible(h)
            return
        if (W32.GetExStyle(h) & 0x80) {
            if (this.HideChrome && this.State != "stopping")
                W32.ShowWin(h, 0)
            return
        }
        if this._moved.Has(h)
            return
        this._moved[h] := true
        title := W32.Title(h)
        Logger.Warn("Emulator dialog '" title "' moved to the laptop display")
        MonitorGetWorkArea(MonitorGetPrimary(), &l, &t, &r, &b)
        rc := W32.Rect(h), w := rc.R - rc.L, hh := rc.B - rc.T
        W32.SetPos(h, W32.HWND_TOPMOST, l + (r - l - w) // 2, t + (b - t - hh) // 2, 0, 0, 0x0001 | 0x0010)
        try TrayTip("Emulator dialog: " title "`nMoved to your laptop screen.", "Google TV Host", "Iconi")
    }

    static _InstallHook() {
        this._RemoveHook()
        if !this.Pid
            return
        if !this._hookCb
            this._hookCb := CallbackCreate(ObjBindMethod(this, "_OnWinEvent"), , 7)
        this._hook := DllCall("SetWinEventHook", "uint", 0x8002, "uint", 0x8002, "ptr", 0
            , "ptr", this._hookCb, "uint", this.Pid, "uint", 0, "uint", 0, "ptr")
    }
    static _RemoveHook() {
        if this._hook
            DllCall("UnhookWinEvent", "ptr", this._hook), this._hook := 0
    }
    static _OnWinEvent(hHook, event, hwnd, idObject, idChild, idThread, time) {
        if (idObject != 0 || idChild != 0 || !hwnd || hwnd = this.Main)
            return
        if (W32.Root(hwnd) != hwnd)
            return
        this._HandleAux(hwnd)
        SetTimer(this._sweepFn, -150)
    }
    static _ProcessWindows() {
        old := A_DetectHiddenWindows
        A_DetectHiddenWindows := true
        list := []
        try list := WinGetList("ahk_pid " this.Pid)
        A_DetectHiddenWindows := old
        return list
    }
    static _RenderChild() {
        old := A_DetectHiddenWindows
        A_DetectHiddenWindows := true
        found := 0
        try {
            for h in WinGetControlsHwnd(this.Main)
                if (W32.ClassName(h) = "subWin") {
                    found := h
                    break
                }
        }
        A_DetectHiddenWindows := old
        return found
    }
    static _WaitExit(sec) {
        deadline := A_TickCount + sec * 1000
        while (A_TickCount < deadline) {
            if !ProcessExist(this.Pid)
                return true
            Sleep(250)
        }
        return !ProcessExist(this.Pid)
    }
    static _Cleanup(result := true) {
        SetTimer(this._watchFn, 0)
        this._RemoveHook()
        this.Main := 0, this.Pid := 0
        this.State := "stopped"
        return result
    }
    static _SetKv(txt, key, val) {
        re := "m)^\Q" key "\E\s*=[^\r\n]*"
        if RegExMatch(txt, re)
            return RegExReplace(txt, re, key " = " val)
        if (txt != "" && !RegExMatch(txt, "\n$"))
            txt .= "`n"
        return txt key " = " val "`n"
    }
}