; lib\Emulator.ahk - emulator process + window management
class Emulator {
    static Avd := "GoogleTV"
    static Port := 5554
    static Serial := "emulator-5554"
    static Main := 0
    static Pid := 0
    static Mon := ""
    static State := "stopped"            ; stopped | starting | running | stopping
    static OnExited := ""
    static Detached := true
    static Activatable := false
    static Job := ""                     ; Job object owning the emulator process tree
    static LastError := ""

    static _launcherPid := 0
    static _launchAt := 0
    static _hooks := []
    static _hookCb := 0
    static _watchFn := ""
    static _sweepFn := ""
    static _snapFn := ""
    static _restoreFn := ""
    static _moved := Map()
    static _studio := Map()
    static _fixCount := 0
    static _fixSince := 0
    static _fillWarned := false

    static KeepOnTop => Config.Bool("Display", "KeepOnTop", true)
    static HideChrome => Config.Bool("Display", "HideEmulatorChrome", true)
    static TitleRegex => "^Android Emulator - \Q" this.Avd "\E:" this.Port "\b"

    static Init() {
        this.Avd := Config.Get("Emulator", "AvdName", "GoogleTV")
        this.Port := Config.Int("Emulator", "ConsolePort", 5554)
        this.Serial := "emulator-" this.Port
        this._watchFn := ObjBindMethod(this, "_Watchdog")
        this._sweepFn := ObjBindMethod(this, "SweepAux")
        this._snapFn := ObjBindMethod(this, "Snap")
        this._restoreFn := ObjBindMethod(this, "_RestoreFromMinimize")
        if !DirExist(Sdk.AvdDir(this.Avd))
            throw Error("AVD '" this.Avd "' not found in " Sdk.AvdHome "`nRun setup\Setup-GoogleTV-AVD.ps1 first.")
    }

    ; ================= launch =================
    ; Clean slate before launching: adopt/kill leftovers, remove stale locks, start adb outside our job.
    ; Returns the HWND of an already-running instance if one shows up (caller attaches).
    static PrepareLaunch() {
        left := this.FindAvdProcesses()
        if left.Length {
            Logger.Warn("Found " left.Length " leftover emulator process(es) for '" this.Avd "' - waiting briefly for a window")
            deadline := A_TickCount + 6000
            while (A_TickCount < deadline) {
                if (h := this.FindMain())
                    return h
                Sleep(250)
            }
            Logger.Warn("No window - killing leftovers: " this._PidList(left))
            Proc.Kill(left)
            Sleep(700)
        }
        this._ClearLocks()
        Sdk.AdbStartServer()
        return 0
    }

    static EnsureAvdConfig() {
        sec := ""
        try sec := IniRead(Config.Path, "AvdConfig")
        if (sec = "")
            return
        f := Sdk.AvdDir(this.Avd) "\config.ini"
        if !FileExist(f)
            return
        txt := FileRead(f)
        changed := []
        for line in StrSplit(sec, "`n", "`r") {
            if !RegExMatch(line, "^\s*([^;=\s][^=]*?)\s*=\s*(.*?)\s*$", &m)
                continue
            k := m[1], v := m[2]
            re := "m)^\Q" k "\E\s*=([^\r\n]*)"
            if RegExMatch(txt, re, &cur) {
                if (Trim(cur[1]) == v)
                    continue
                txt := RegExReplace(txt, re, k "=" v)
            } else {
                txt := RTrim(txt, "`r`n") "`n" k "=" v "`n"
            }
            changed.Push(k "=" v)
        }
        if !changed.Length
            return
        try {
            FileCopy(f, f ".bak", true)
            fo := FileOpen(f, "w", "UTF-8-RAW"), fo.Write(txt), fo.Close()
            s := ""
            for c in changed
                s .= c " "
            Logger.Info("AVD config updated: " s "(next boot is a one-time cold boot)")
        } catch as e {
            Logger.Warn("Could not update AVD config: " e.Message)
        }
    }

    static Launch(cold := false) {
        this.EnsureAvdConfig()
        if Config.Bool("Emulator", "DisableQtDpiScaling", true) {
            EnvSet("QT_ENABLE_HIGHDPI_SCALING", "0")
            EnvSet("QT_AUTO_SCREEN_SCALE_FACTOR", "0")
            EnvSet("QT_SCALE_FACTOR", "1")
        }
        args := "-avd " this.Avd " -port " this.Port
            . " -gpu " Config.Get("Emulator", "GpuMode", "host")
            . " -no-boot-anim -netdelay none -netspeed full"
            . " -camera-back none -camera-front none"
        if cold
            args .= " -no-snapshot-load"
        if ((extra := Trim(Config.Get("Emulator", "ExtraArgs", ""))) != "")
            args .= " " extra
        this.Job := ""                                       ; closes any previous (empty) job
        try this.Job := Job(Config.Bool("Cleanup", "KillEmulatorIfHostDies", true))
        catch as e
            Logger.Warn("No job object (" e.Message ") - orphan protection reduced")
        p := Proc.Spawn('"' Sdk.EmulatorExe '" ' args, Sdk.Root "\emulator", Logger.Dir "\emulator.log", this.Job)
        if !p
            return false
        DllCall("CloseHandle", "ptr", p.Handle)
        this._launcherPid := p.Pid
        this._launchAt := A_TickCount
        Logger.Info((cold ? "COLD BOOT - " : "") "Launched emulator (pid " p.Pid "): " args)
        return true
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

    ; Waits for the window. Fails fast ONLY when every launched process is gone.
    static WaitMain(timeoutSec, cancelled) {
        deadline := A_TickCount + timeoutSec * 1000
        this.LastError := ""
        while (A_TickCount < deadline) {
            if cancelled()
                return 0
            if (h := this.FindMain())
                return h
            if (A_TickCount - this._launchAt > 4000 && !this._LaunchAlive()) {
                this.LastError := this.LogTail(20)
                Logger.Error("Emulator exited during launch. Tail of emulator.log:`n" this.LastError)
                return 0
            }
            Sleep(250)
        }
        this.LastError := "no window after " timeoutSec " s"
        Logger.Error("Emulator window did not appear within " timeoutSec " s")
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
        if (best && this._StudioOwned(W32.Pid(best)))
            return 0
        return best
    }

    static Attach(hwnd) {
        this.Main := hwnd
        this.Pid := W32.Pid(hwnd)
        this._moved := Map()
        this._fillWarned := false
        Logger.Info(Format("Attached to emulator window 0x{:X} (pid {}, class {})", hwnd, this.Pid, W32.ClassName(hwnd)))
        this._AdoptIntoJob()
        this._InstallHook()
        this._TuneProcess(this.Pid)
        if !W32.IsVisible(hwnd)
            W32.ShowWin(hwnd, 8)
        this.Snap()
        this.SweepAux()
        SetTimer(this._watchFn, 1000)
    }

    static WaitBoot(timeoutSec, cancelled) {
        deadline := A_TickCount + timeoutSec * 1000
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
        keys := "224"
        if Config.Bool("Emulator", "GoHomeOnStart", true)
            keys .= " 3"
        this.Shell("input keyevent " keys, 10000)
    }

    ; ================= shutdown & cleanup =================
    ; Graceful (snapshot-saving) close, then make sure NOTHING of this AVD is left behind.
    static Shutdown(timeoutSec := 90) {
        if !this.IsAlive() {
            this.Reap(1500)
            return this._Cleanup(true)
        }
        this.State := "stopping"
        SetTimer(this._watchFn, 0)
        if !W32.IsWindow(this.Main) {                           ; stopped while still launching
            h := 0, deadline := A_TickCount + 20000
            while (A_TickCount < deadline && this._LaunchAlive()) {
                if (h := this.FindMain())
                    break
                Sleep(250)
            }
            if h
                this.Main := h, this.Pid := W32.Pid(h)
        }
        clean := false
        if W32.IsWindow(this.Main) {
            Logger.Info("Graceful shutdown: closing emulator window (saves Quick Boot snapshot)")
            this.Shell("input keyevent 127", 3000)              ; pause media first
            W32.Post(this.Main, 0x0010)                         ; WM_CLOSE == the emulator's X button
            clean := this._WaitPidExit(timeoutSec)
            if !clean {
                Logger.Warn("Window close timed out; sending console 'kill'")
                this.Console("kill", 10000)
                clean := this._WaitPidExit(20)
            }
        } else {
            Logger.Warn("Emulator has no window - terminating its processes")
        }
        this.Reap(clean ? 4000 : 500)
        return this._Cleanup(clean)
    }

    ; Lets helpers exit, then kills whatever remains (job + orphans of this AVD) and removes stale locks.
    static Reap(waitMs := 3000) {
        if IsObject(this.Job) {
            deadline := A_TickCount + waitMs
            while (this.Job.ActiveCount() > 0 && A_TickCount < deadline)
                Sleep(200)
            if ((n := this.Job.ActiveCount()) > 0) {
                Logger.Warn("Terminating " n " leftover emulator process(es) in the host job")
                this.Job.Terminate()
                Sleep(300)
            }
        }
        left := this.FindAvdProcesses()
        if left.Length {
            Logger.Warn("Killing orphaned emulator process(es): " this._PidList(left))
            Proc.Kill(left)
            Sleep(500)
        }
        if !this.FindAvdProcesses().Length
            this._ClearLocks()
        EmuConsole.Close()
    }

    ; Hide immediately + stop the watchdog (used when the TV display disappears).
    static Hold() {
        SetTimer(this._watchFn, 0)
        if W32.IsWindow(this.Main)
            W32.ShowWin(this.Main, 0)
    }

    ; Host reload: keep Google TV running, the new instance re-adopts it.
    static DetachForReload() {
        if IsObject(this.Job)
            this.Job.SetKillOnClose(false)
    }

    static CloseJob() {
        if IsObject(this.Job)
            this.Job.Close()
        this.Job := ""
    }

    static IsAlive() {
        if (this.Pid && ProcessExist(this.Pid))
            return true
        if (h := this.FindMain()) {
            this.Main := h, this.Pid := W32.Pid(h)
            return true
        }
        return IsObject(this.Job) && this.Job.ActiveCount() > 0
    }

    ; emulator.exe / qemu-system-*.exe for THIS AVD (+ descendants). Android Studio's instances are left alone.
    static FindAvdProcesses() {
        snap := Proc.Snapshot()
        re := "i)(?:^|\s)-avd\s+`"?\Q" this.Avd "\E`"?(?:\s|$)"
        roots := []
        for p in snap {
            if !RegExMatch(p.Name, "i)^(emulator|qemu-system-[\w-]+)\.exe$") || !RegExMatch(p.Cmd, re)
                continue
            if Proc.HasAncestor(p.Pid, snap, "i)^studio(64)?\.exe$")
                continue
            roots.Push(p.Pid)
        }
        return Proc.WithDescendants(roots, snap)
    }

    ; ================= window shaping =================
    static Snap(*) {
        h := this.Main, m := this.Mon
        if !W32.IsWindow(h) || !IsObject(m)
            return false
        W32.DpiAware()
        if W32.IsIconic(h)
            W32.ShowWin(h, 4)
        st := W32.GetStyle(h)
        if (st & 0x01000000)
            W32.ShowWin(h, 9), st := W32.GetStyle(h)
        newSt := st & ~(0x00C00000 | 0x00040000 | 0x00080000 | 0x00020000 | 0x00010000)
        if (newSt != st)
            W32.SetStyle(h, newSt)
        this._ApplyExStyle(h)
        after := (this.State = "running" && this.KeepOnTop) ? W32.HWND_TOPMOST : W32.HWND_NOTOPMOST
        W32.SetPos(h, after, m.Left, m.Top, m.Width, m.Height, 0x0010 | 0x0020 | 0x0040)
        W32.NoRoundCorners(h)
        return true
    }

    static SetActivatable(on) {
        this.Activatable := on
        if W32.IsWindow(this.Main)
            this._ApplyExStyle(this.Main)
    }

    static Focus() {
        try WinActivate(this.Main)
    }

    static SweepAux(*) {
        if !this.Pid
            return
        for h in this._ProcessWindows()
            if (h != this.Main)
                this._HandleAux(h)
    }

    static VerifyFill() {
        if (this.State != "running") || !W32.IsWindow(this.Main)
            return
        m := this.Mon
        if !(sub := this._RenderChild()) {
            Logger.Info("Render surface (class 'subWin') not found - fill check skipped")
            return
        }
        c := W32.Rect(sub)
        cw := c.R - c.L, ch := c.B - c.T
        if (Abs(cw - m.Width) <= 2 && Abs(ch - m.Height) <= 2 && Abs(c.L - m.Left) <= 2 && Abs(c.T - m.Top) <= 2) {
            Logger.Info(Format("Display fill OK: {}x{}", cw, ch))
            return true
        }
        hint := (cw < m.Width || ch < m.Height)
            ? "Letterboxed: use a 16:9 TV mode (not 4096x2160), 100% scale, no taskbar on the TV."
            : "Oversized/zoomed: set the TV to 100% scale in Windows display settings."
        Logger.Warn(Format("Render surface {}x{} at ({},{}) vs TV {}x{} at ({},{}). {}"
            , cw, ch, c.L, c.T, m.Width, m.Height, m.Left, m.Top, hint))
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
            SetTimer(this._watchFn, 0)
            this.Reap(2000)
            this._Cleanup(false)
            if this.OnExited
                this.OnExited.Call()
            return
        }
        this._ApplyExStyle(this.Main)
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
                Logger.Warn("Emulator keeps resizing itself; pausing re-snap for 60 s")
            }
        } else if (this.KeepOnTop && !(W32.GetExStyle(this.Main) & 0x8)) {
            this.Snap()
        }
    }

    static _GeometryOk() {
        r := W32.Rect(this.Main), m := this.Mon
        return !W32.IsIconic(this.Main) && W32.IsVisible(this.Main)
            && Abs(r.L - m.Left) <= 1 && Abs(r.T - m.Top) <= 1
            && Abs(r.R - m.Right) <= 1 && Abs(r.B - m.Bottom) <= 1
    }

    static _ApplyExStyle(h) {
        ex := W32.GetExStyle(h)
        want := ex & ~(0x00000001 | 0x00000100 | 0x00000200 | 0x00020000)
        if this.Detached
            want := (want | 0x00000080) & ~0x00040000
        want := this.Activatable ? (want & ~0x08000000) : (want | 0x08000000)
        want := Config.Bool("Display", "ForceDwmComposition", true) ? (want | 0x00080000) : (want & ~0x00080000)
        if (want = ex)
            return
        W32.SetExStyle(h, want)
        if (want & 0x00080000)
            W32.SetLayeredOpaque(h)
        if ((want & 0x80) && !(ex & 0x80))
            this._DeleteTaskbarTab(h)
        Logger.Info(Format("Emulator ex-style 0x{:X} -> 0x{:X}", ex, want))
    }

    static _DeleteTaskbarTab(h) {
        try {
            tb := ComObject("{56FDF344-FD6D-11d0-958A-006097C9A090}", "{56FDF342-FD6D-11d0-958A-006097C9A090}")
            ComCall(3, tb)
            ComCall(5, tb, "ptr", h)
        }
    }

    static _RestoreFromMinimize(*) {
        if W32.IsWindow(this.Main) && W32.IsIconic(this.Main) {
            W32.ShowWin(this.Main, 4)
            Logger.Info("Emulator was minimized (Win+D / Win+M?) - restored")
        }
        this.Snap()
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
        Logger.Warn("Emulator dialog '" title "' (" W32.ClassName(h) ") moved to primary display")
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
        for ev in [0x8002, 0x0016]
            this._hooks.Push(DllCall("SetWinEventHook", "uint", ev, "uint", ev, "ptr", 0
                , "ptr", this._hookCb, "uint", this.Pid, "uint", 0, "uint", 0, "ptr"))
    }
    static _RemoveHook() {
        for h in this._hooks
            DllCall("UnhookWinEvent", "ptr", h)
        this._hooks := []
    }
    static _OnWinEvent(hHook, event, hwnd, idObject, idChild, idThread, time) {
        if (idObject != 0 || idChild != 0 || !hwnd)
            return
        if (event = 0x0016) {
            if (hwnd = this.Main && this.State = "running")
                SetTimer(this._restoreFn, -60)
            return
        }
        if (hwnd = this.Main || W32.Root(hwnd) != hwnd)
            return
        this._HandleAux(hwnd)
        SetTimer(this._sweepFn, -150)
    }

    static _AdoptIntoJob() {
        try {
            if !IsObject(this.Job)
                this.Job := Job(Config.Bool("Cleanup", "KillEmulatorIfHostDies", true))
            if !this.Job.Contains(this.Pid) {
                ok := this.Job.AssignPid(this.Pid)
                Logger.Info("Emulator process adopted into host job: " (ok ? "ok" : "failed (" A_LastError ")"))
            }
        } catch as e {
            Logger.Warn("Job setup failed: " e.Message)
        }
    }

    static _TuneProcess(pid) {
        if Config.Bool("Performance", "DisablePowerThrottling", true) {
            h := DllCall("OpenProcess", "uint", 0x0200, "int", 0, "uint", pid, "ptr")
            if h {
                st := Buffer(12, 0)
                NumPut("uint", 1, st, 0), NumPut("uint", 1, st, 4), NumPut("uint", 0, st, 8)
                ok := DllCall("SetProcessInformation", "ptr", h, "int", 4, "ptr", st, "uint", 12)
                DllCall("CloseHandle", "ptr", h)
                Logger.Info("Power throttling (EcoQoS) disabled for emulator: " (ok ? "ok" : "failed"))
            }
        }
        pri := Trim(Config.Get("Performance", "Priority", "AboveNormal"))
        if (pri != "")
            try ProcessSetPriority(pri, pid)
    }

    static _StudioOwned(pid) {
        if !this._studio.Has(pid) {
            this._studio[pid] := Proc.HasAncestor(pid, Proc.Snapshot(), "i)^studio(64)?\.exe$")
            if this._studio[pid]
                Logger.Warn("An Android Studio instance is running AVD '" this.Avd "' - the host will not touch it")
        }
        return this._studio[pid]
    }

    static _LaunchAlive() {
        if (IsObject(this.Job) && this.Job.ActiveCount() > 0)
            return true
        if (this._launcherPid && ProcessExist(this._launcherPid))
            return true
        return ProcessExist("qemu-system-x86_64.exe") != 0
    }

    static _WaitPidExit(sec) {
        deadline := A_TickCount + sec * 1000
        while (A_TickCount < deadline) {
            if !this._PrimaryAlive()
                return true
            Sleep(250)
        }
        return !this._PrimaryAlive()
    }
    static _PrimaryAlive() => this.Pid ? ProcessExist(this.Pid) : (IsObject(this.Job) && this.Job.ActiveCount() > 0)

    static _ClearLocks() {
        dir := Sdk.AvdDir(this.Avd)
        if !DirExist(dir)
            return
        n := 0
        Loop Files dir "\*.lock", "FDR" {
            try {
                if InStr(A_LoopFileAttrib, "D")
                    DirDelete(A_LoopFilePath, true)
                else
                    FileDelete(A_LoopFilePath)
                n++
            }
        }
        if n
            Logger.Info("Removed " n " stale AVD lock file(s)")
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
    static _Cleanup(result := true) {
        SetTimer(this._watchFn, 0)
        this._RemoveHook()
        this.Main := 0, this.Pid := 0, this._launcherPid := 0
        this.Activatable := false
        this.State := "stopped"
        this.CloseJob()
        EmuConsole.Close()
        return result
    }
    static _PidList(pids) {
        s := ""
        for p in pids
            s .= (s = "" ? "" : ", ") p
        return s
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