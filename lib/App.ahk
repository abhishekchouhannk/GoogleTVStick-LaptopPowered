; Orchestration: TV mode / Monitor mode, tray, hotkeys, audio hooks.
class App {
    static Mode := "monitor"            ; tv | monitor
    static _gen := 0
    static _restartTimes := []
    static _resnapFn := ""
    static _audioFn := ""
    static _hkDefaults := Map()

    static Init() {
        this._resnapFn := ObjBindMethod(this, "Resnap")
        this._audioFn := ObjBindMethod(this, "_AudioTick")
        Emulator.OnExited := ObjBindMethod(this, "_OnEmulatorExited")
        Guard.Init()
        this._InitHotkeys()
        this.RefreshTray()
        OnExit(ObjBindMethod(this, "_OnScriptExit"))
        OnMessage(0x007E, ObjBindMethod(this, "_OnDisplayChange"))
    }

    ; ================= TV mode =================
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
        this.Mode := "tv"
        Loader.Show(mon)
        Guard.Enable(mon)
        this.RefreshTray()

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

        ; route audio BEFORE the guest starts playing anything
        if Config.Bool("Audio", "RouteOnStart", true) {
            try Audio.RouteTv(Emulator.Pid)
            catch as e
                Logger.Warn("Audio routing failed: " e.Message)
        }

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

    ; ================= Monitor mode =================
    static Stop(keepLoader := false) {
        ++this._gen
        SetTimer(this._audioFn, 0)
        if (!Emulator.IsAlive() && Emulator.State = "starting") {
            if (h := Emulator.WaitMain(60, () => false))
                Emulator.Attach(h)
        }
        if Emulator.IsAlive() {
            if IsObject(Emulator.Mon)
                Loader.Show(Emulator.Mon)
            this.RefreshTray()
            ok := Emulator.Shutdown(Config.Int("Shutdown", "GracefulTimeoutSec", 90))
            Logger.Info("Google TV shut down (clean=" ok ")")
        } else {
            Emulator._Cleanup()
        }
        if !keepLoader {
            Loader.Hide()
            Guard.Disable()
            this.Mode := "monitor"
        }
        this.RefreshTray()
    }

    static StopAndExit() {
        this.Stop()
        ExitApp()
    }

    static Restart() {
        this.Stop(true)
        this.Start()
    }

    static ColdRestart() {
        Emulator.NextColdBoot := true
        this.Restart()
    }

    static SaveState() {
        if (Emulator.State != "running")
            return
        TrayTip("Saving Google TV state (video pauses a few seconds)...", "Google TV Host", "Iconi")
        r := Emulator.SaveSnapshot()
        Logger.Info("Snapshot save: " r)
        TrayTip(InStr(r, "OK") ? "State saved." : "Snapshot save returned: " r, "Google TV Host", "Iconi")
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
            SetTimer(() => Emulator.VerifyFill(), -1000)
        }
    }

    ; ================= audio =================
    static RouteAudio() {
        if !Emulator.Pid {
            TrayTip("Google TV isn't running.", "Google TV Host", "Icon!")
            return
        }
        try {
            ok := Audio.RouteTv(Emulator.Pid, true)
            TrayTip(ok ? "Emulator audio -> TV (verified)." : "Route set but NOT verified - see logs\host.log", "Google TV Host", "Iconi")
        } catch as e {
            TrayTip("Audio routing failed: " e.Message, "Google TV Host", "Iconx")
        }
    }
    static AudioStatus() {
        txt := ""
        try txt := Audio.StatusText(Emulator.Pid)
        catch as e
            txt := "Audio query failed: " e.Message
        A_Clipboard := txt
        MsgBox(txt "`n(copied to clipboard)", "Google TV Host - audio", "0x40000")
    }
    static _AudioTick() {                       ; retry routing while the TV device was missing
        if (Emulator.State = "running" && Emulator.Pid && !Audio.LastOk)
            try Audio.RouteTv(Emulator.Pid, true)
    }

    static ShowDisplays() {
        txt := Monitors.Describe()
        tv := Monitors.FindTv()
        txt .= "`nTvMatch='" Config.Get("Display", "TvMatch", "") "'  ->  " (tv ? "#" tv.Index " " tv.Name : "NO MATCH")
        A_Clipboard := txt
        MsgBox(txt "`n`n(copied to clipboard)", "Google TV Host - displays", "0x40000")
    }

    ; ================= tray =================
    static RefreshTray() {
        st := Emulator.State
        m := A_TrayMenu
        m.Delete()
        m.Add("Google TV: " st "   (" this.Mode " mode)", (*) => 0)
        m.Disable("Google TV: " st "   (" this.Mode " mode)")
        m.Add()
        m.Add("Switch focus  TV <-> work`t" this._Hk("FocusToggle"), (*) => Guard.ToggleFocus())
        m.Add()
        if (st = "stopped") {
            m.Add("TV mode - start Google TV`t" this._Hk("StartTv"), (*) => App.Start())
        } else {
            m.Add("Monitor mode - shut down Google TV`t" this._Hk("StopTv"), (*) => App.Stop())
            m.Add("Restart Google TV`t" this._Hk("Restart"), (*) => App.Restart())
            m.Add("Cold restart (ignore snapshot)", (*) => App.ColdRestart())
            m.Add("Save state now", (*) => App.SaveState())
            m.Add("Re-snap to TV`t" this._Hk("Resnap"), (*) => App.Resnap())
        }
        m.Add()
        m.Add("Audio status...`t" this._Hk("AudioStatus"), (*) => App.AudioStatus())
        m.Add("Route emulator audio to TV now", (*) => App.RouteAudio())
        m.Add("Open Windows volume mixer", (*) => Run("ms-settings:apps-volume"))
        m.Add()
        m.Add("List displays...", (*) => App.ShowDisplays())
        m.Add("Open logs folder", (*) => Run(Logger.Dir))
        m.Add("Edit config.ini", (*) => Run('notepad.exe "' Config.Path '"'))
        m.Add()
        m.Add("Shut down Google TV && exit host", (*) => App.StopAndExit())
        m.Add("Exit host (leave emulator running)", (*) => ExitApp())
        A_IconTip := "Google TV Host - " st
    }

    ; ================= internals =================
    static _Reveal() {
        Emulator.State := "running"
        Emulator.Snap()
        Loader.RaiseAbove()
        Loader.FadeToBackdrop(Config.Int("Loader", "FadeMs", 450), Emulator.KeepOnTop ? 0 : Emulator.Main)
        if Config.Bool("Audio", "RouteOnStart", true) {
            try Audio.RouteTv(Emulator.Pid, true)
            catch as e
                Logger.Warn("Audio routing failed: " e.Message)
            SetTimer(this._audioFn, 20000)
        }
        ; Guard.ToggleFocusTo := ""   ; (reserved)
        Emulator.Focus()            ; boot with TV focus - the FocusToggle hotkey hands it back
        this.RefreshTray()
        SetTimer(() => Emulator.VerifyFill(), -1500)
        Logger.Info("Google TV is up (TV mode)")
    }

    static _Fail(msg) {
        Logger.Error(msg)
        if IsObject(Emulator.Mon)
            Loader.Show(Emulator.Mon, msg "`nUse the tray menu or the Restart hotkey to retry.")
        try TrayTip(msg, "Google TV Host", "Iconx")
        if !(Emulator.IsAlive() && W32.IsWindow(Emulator.Main))
            Emulator._Cleanup()
        this.RefreshTray()
    }

    static _OnEmulatorExited() {
        now := A_TickCount, recent := []
        for t in this._restartTimes
            if (now - t < 600000)
                recent.Push(t)
        this._restartTimes := recent
        this.RefreshTray()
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
        if ((reason = "Shutdown" || reason = "Logoff") && Emulator.IsAlive()) {
            h := Loader.Hwnd ? Loader.Hwnd : A_ScriptHwnd
            DllCall("ShutdownBlockReasonCreate", "ptr", h, "wstr", "Saving Google TV state...")
            Emulator.Shutdown(45)
            DllCall("ShutdownBlockReasonDestroy", "ptr", h)
        }
        Guard.Disable()
        Emulator._RemoveHook()
        return 0
    }

    static _OnDisplayChange(*) {
        SetTimer(this._resnapFn, -2000)
    }

    static _InitHotkeys() {
        defs := Map(
            "FocusToggle", ["^!+f", (*) => Guard.ToggleFocus()],
            "StartTv",     ["^!+t", (*) => App.Start()],
            "StopTv",      ["^!+q", (*) => App.Stop()],
            "Restart",     ["^!+r", (*) => App.Restart()],
            "Resnap",      ["^!+s", (*) => App.Resnap()],
            "AudioStatus", ["^!+a", (*) => App.AudioStatus()]
        )
        for name, d in defs {
            this._hkDefaults[name] := d[1]
            key := Config.Get("Hotkeys", name, d[1])
            if (key = "")
                continue
            try {
                Hotkey(key, d[2])
            } catch as e {
                Logger.Warn("Bad hotkey '" key "': " e.Message)
            }
        }
    }
    static _Hk(name) {                          ; "^!+f" -> "Ctrl+Alt+Shift+F"
        k := Config.Get("Hotkeys", name, this._hkDefaults.Has(name) ? this._hkDefaults[name] : "")
        if (k = "")
            return ""
        s := ""
        while (k != "" && InStr("^!+#", SubStr(k, 1, 1))) {
            c := SubStr(k, 1, 1), k := SubStr(k, 2)
            s .= (c = "^") ? "Ctrl+" : (c = "!") ? "Alt+" : (c = "+") ? "Shift+" : "Win+"
        }
        return s StrUpper(SubStr(k, 1, 1)) SubStr(k, 2)
    }
}