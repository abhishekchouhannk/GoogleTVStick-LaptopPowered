; Orchestration + tray + hotkeys. Future steps (audio, display switching, remote,
; settings UI) plug in here.
class App {
    static _gen := 0                 ; bumps on every Start/Stop -> cancels stale flows
    static _restartTimes := []
    static _resnapFn := ""

    static Init() {
        this._resnapFn := ObjBindMethod(this, "Resnap")
        Emulator.OnExited := ObjBindMethod(this, "_OnEmulatorExited")
        this._InitTray()
        this._InitHotkeys()
        OnExit(ObjBindMethod(this, "_OnScriptExit"))
        OnMessage(0x007E, ObjBindMethod(this, "_OnDisplayChange"))   ; WM_DISPLAYCHANGE
    }

    static Start() {
        if (Emulator.State = "starting")
            return
        if (Emulator.State = "running")
            return this.Resnap()
        gen := ++this._gen
        cancelled := () => gen != App._gen

        mon := Monitors.FindTv()
        if !mon {
            Logger.Error("TV display not found")
            MsgBox("Couldn't find the TV (TvMatch=" Config.Get("Display", "TvMatch", "") ").`n`n"
                . "Connected displays:`n" Monitors.Describe(), "Google TV Host", "Icon! 0x40000")
            return
        }
        Logger.Info(Format("TV: #{} '{}' {}x{} at {},{}", mon.Index, mon.Name, mon.Width, mon.Height, mon.Left, mon.Top))
        Emulator.Mon := mon
        Emulator.State := "starting"
        Loader.Show(mon)

        if (hwnd := Emulator.FindMain()) {
            Logger.Info("Emulator already running - attaching")
        } else {
            Emulator.PrePosition(mon)
            Emulator.Launch()
            hwnd := Emulator.WaitMain(Config.Int("Emulator", "WindowTimeoutSec", 90), cancelled)
        }
        if cancelled()
            return
        if !hwnd
            return this._Fail("The emulator window never appeared. See logs\emulator.log.")
        Emulator.Attach(hwnd)

        booted := Emulator.WaitBoot(Config.Int("Emulator", "BootTimeoutSec", 240), cancelled)
        if cancelled()
            return
        if !booted {
            if !Emulator.IsAlive()
                return this._Fail("Google TV stopped while booting. See logs\emulator.log.")
            Logger.Warn("Boot not confirmed before timeout - revealing anyway")
        }
        Emulator.PostBoot()
        Sleep(Config.Int("Loader", "SettleMs", 1200))
        if cancelled()
            return
        this._Reveal()
    }

    static Stop(exitAfter := false, keepLoader := false) {
        ++this._gen
        if (!Emulator.IsAlive() && Emulator.State = "starting") {
            if (h := Emulator.WaitMain(60, () => false))  ; stopped mid-launch: wait for the window
                Emulator.Attach(h)
        }
        if Emulator.IsAlive() {
            if IsObject(Emulator.Mon)
                Loader.Show(Emulator.Mon)
            ok := Emulator.Shutdown(Config.Int("Shutdown", "GracefulTimeoutSec", 90))
            Logger.Info("Google TV shut down (clean=" ok ")")
        } else {
            Emulator._Cleanup()
        }
        if exitAfter
            ExitApp()
        if !keepLoader
            Loader.Hide()
    }

    static Restart() {
        this.Stop(false, true)
        this.Start()
    }

    static Resnap() {
        if (Emulator.State != "running" && Emulator.State != "starting")
            return
        if (mon := Monitors.FindTv())
            Emulator.Mon := mon
        Emulator.Snap()
        Emulator.SweepAux()
        if (Emulator.State = "running") {
            Loader.Backdrop(Emulator.Mon, Emulator.KeepOnTop ? 0 : Emulator.Main)
            Emulator.Focus()
            SetTimer(() => Emulator.VerifyFill(), -1000)
        }
    }

    static ShowDisplays() {
        txt := Monitors.Describe()
        tv := Monitors.FindTv()
        txt .= "`nTvMatch='" Config.Get("Display", "TvMatch", "") "'  ->  " (tv ? "#" tv.Index " " tv.Name : "NO MATCH")
        A_Clipboard := txt
        MsgBox(txt "`n`n(copied to clipboard)", "Google TV Host - displays", "0x40000")
    }

    ; ---------------- internals ----------------
    static _Reveal() {
        Emulator.State := "running"
        Emulator.Snap()                                 ; now topmost, still under the loader
        Loader.RaiseAbove()
        Loader.FadeToBackdrop(Config.Int("Loader", "FadeMs", 450), Emulator.KeepOnTop ? 0 : Emulator.Main)
        Emulator.Focus()
        if Config.Bool("Display", "ParkCursor", true)
            this._ParkCursor(Emulator.Mon)
        SetTimer(() => Emulator.VerifyFill(), -1500)
        Logger.Info("Google TV is up")
        ; >>> future hook: audio routing / remote mapping start here
    }

    static _Fail(msg) {
        Logger.Error(msg)
        if IsObject(Emulator.Mon)
            Loader.Show(Emulator.Mon, msg "`nUse the tray menu or the Restart hotkey to retry.")
        try TrayTip(msg, "Google TV Host", "Iconx")
        if !(Emulator.IsAlive() && W32.IsWindow(Emulator.Main))
            Emulator._Cleanup()
    }

    static _OnEmulatorExited() {
        now := A_TickCount, recent := []
        for t in this._restartTimes
            if (now - t < 600000)
                recent.Push(t)
        this._restartTimes := recent
        if (Config.Bool("General", "AutoRestart", true) && recent.Length < 3) {
            this._restartTimes.Push(now)
            Logger.Warn("Auto-restarting Google TV")
            Loader.Show(Emulator.Mon)
            SetTimer(() => App.Start(), -3000)
        } else {
            this._Fail("Google TV stopped unexpectedly.")
        }
    }

    static _OnScriptExit(reason, code) {
        ; Best effort only: always shut Google TV down (hotkey/tray) before shutting down Windows.
        if ((reason = "Shutdown" || reason = "Logoff") && Emulator.IsAlive()) {
            h := Loader.Hwnd ? Loader.Hwnd : A_ScriptHwnd
            DllCall("ShutdownBlockReasonCreate", "ptr", h, "wstr", "Saving Google TV state...")
            Emulator.Shutdown(45)
            DllCall("ShutdownBlockReasonDestroy", "ptr", h)
        }
        Emulator._RemoveHook()
        return 0
    }

    static _OnDisplayChange(*) {
        SetTimer(this._resnapFn, -2000)                 ; resolution/monitor change -> re-fit
    }

    static _ParkCursor(mon) {
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "ptr", pt)
        x := NumGet(pt, 0, "int"), y := NumGet(pt, 4, "int")
        if (x >= mon.Left && x < mon.Right && y >= mon.Top && y < mon.Bottom) {
            p := MonitorGetPrimary()
            if (p != mon.Index) {
                MonitorGet(p, &l, &t, &r, &b)
                DllCall("SetCursorPos", "int", (l + r) // 2, "int", (t + b) // 2)
            }
        }
    }

    static _InitTray() {
        A_IconTip := "Google TV Host"
        m := A_TrayMenu
        m.Delete()
        m.Add("Start Google TV", (*) => App.Start())
        m.Add("Re-snap to TV", (*) => App.Resnap())
        m.Add("Restart Google TV", (*) => App.Restart())
        m.Add()
        m.Add("List displays...", (*) => App.ShowDisplays())
        m.Add("Open logs folder", (*) => Run(Logger.Dir))
        m.Add("Edit config.ini", (*) => Run('notepad.exe "' Config.Path '"'))
        m.Add()
        m.Add("Shut down Google TV && exit", (*) => App.Stop(true))
        m.Add("Exit host (leave emulator running)", (*) => ExitApp())
        m.Default := "Re-snap to TV"
    }

    static _InitHotkeys() {
        binds := Map(
            "Shutdown", ["^!+q", (*) => App.Stop(true)],
            "Resnap",   ["^!+s", (*) => App.Resnap()],
            "Restart",  ["^!+r", (*) => App.Restart()]
        )
        for name, b in binds {
            key := Config.Get("Hotkeys", name, b[1])
            if (key = "")
                continue
            try {
                Hotkey(key, b[2])
            } catch as e {
                Logger.Warn("Bad hotkey '" key "': " e.Message)
            }
        }
    }
}