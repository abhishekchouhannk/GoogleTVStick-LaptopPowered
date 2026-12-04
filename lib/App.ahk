; lib\App.ahk - orchestration: modes, lifecycle, tray, hotkeys
class App {
    static Mode := "tv"                ; "tv" (Independent TV) | "monitor" (TV is a normal display)
    static _gen := 0
    static _restartTimes := []
    static _resnapFn := ""
    static _tray := ""
    static _modeMenu := ""
    static _labels := Map()

    static Init() {
        this.Mode := (StrLower(Trim(Config.Get("General", "Mode", "tv"))) = "monitor") ? "monitor" : "tv"
        this._resnapFn := ObjBindMethod(this, "Resnap")
        Emulator.OnExited := ObjBindMethod(this, "_OnEmulatorExited")
        this._InitTray()
        this._InitHotkeys()
        OnExit(ObjBindMethod(this, "_OnScriptExit"))
        OnMessage(0x007E, ObjBindMethod(this, "_OnDisplayChange"))   ; WM_DISPLAYCHANGE
        SetTimer(ObjBindMethod(this, "RefreshTray"), 1500)
        this.RefreshTray()
        Logger.Info("Mode: " this.Mode)
    }

    ; ================= modes =================
    static SetMode(mode) {
        if (mode = this.Mode) {
            if (mode = "tv" && Emulator.State = "stopped")
                this.Start()
            return
        }
        this.Mode := mode
        Config.Set("General", "Mode", mode)
        Logger.Info("Mode -> " mode)
        if (mode = "monitor") {
            this.Stop()                                   ; saves snapshot, then releases the TV
            try TrayTip("The LG TV is now a normal extended display.", "Google TV Host", "Iconi")
        } else {
            this.Start()
        }
        this.RefreshTray()
    }
    static ToggleMode(*) => this.SetMode(this.Mode = "tv" ? "monitor" : "tv")

    ; ================= lifecycle =================
    static Start(*) {
        if (this.Mode != "tv")
            return this.SetMode("tv")
        if (Emulator.State = "running")
            return this.Resnap()
        if (Emulator.State != "stopped")
            return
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
        Emulator.Activatable := false
        Emulator.State := "starting"
        this.RefreshTray()
        Loader.Show(mon)
        Isolation.Enable(mon)
        Isolation.KeepAwake(true)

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
        AudioRouting.Start()                              ; route as early as possible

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

    static Stop(exitAfter := false) {
        ++this._gen                                       ; cancels any Start() in progress
        if (Emulator.State = "starting" && !Emulator.IsAlive()) {
            if (h := Emulator.WaitMain(60, () => false))
                Emulator.Attach(h)
        }
        AudioRouting.Stop()
        if Emulator.IsAlive() {
            if IsObject(Emulator.Mon)
                Loader.Show(Emulator.Mon)
            if (this.Mode = "monitor" && Config.Bool("Audio", "ResetRoutingInMonitorMode", false))
                AudioRouting.ClearRoute()
            Emulator.Activatable := false
            ok := Emulator.Shutdown(Config.Int("Shutdown", "GracefulTimeoutSec", 90))
            Logger.Info("Google TV shut down (clean=" ok ")")
        } else {
            Emulator._Cleanup()
        }
        if exitAfter
            ExitApp()
        if (this.Mode = "tv" && IsObject(Emulator.Mon)) {
            Loader.Backdrop(Emulator.Mon)                 ; black TV = "stick switched off"
            Loader.RaiseAbove()
            Isolation.KeepAwake(false)
        } else {
            Loader.Hide()
            Isolation.Disable()
        }
        this.RefreshTray()
    }

    static StartStop(*) {
        if (Emulator.State = "running" || Emulator.State = "starting")
            this.Stop()
        else
            this.Start()
    }

    static Restart(*) {
        if (this.Mode != "tv")
            return
        this.Stop()
        this.Start()
    }

    static Resnap(*) {
        if (this.Mode != "tv")
            return
        if (mon := Monitors.FindTv()) {
            Emulator.Mon := mon
            if Isolation.Active
                Isolation.SetMonitor(mon)
        }
        if (Emulator.State != "running" && Emulator.State != "starting")
            return
        Emulator.Snap()
        Emulator.SweepAux()
        if (Emulator.State = "running") {
            Loader.Backdrop(Emulator.Mon, Emulator.KeepOnTop ? 0 : Emulator.Main)
            SetTimer(() => Emulator.VerifyFill(), -1000)
        }
        Isolation.Sweep()
    }

    static ShowAudioStatus(*) {
        txt := ""
        try txt := AudioRouting.Status()
        catch as e
            txt := "Audio status failed: " e.Message
        MsgBox(txt, "Google TV Host - audio", "0x40000")
    }

    static ShowDisplays(*) {
        txt := Monitors.Describe()
        tv := Monitors.FindTv()
        txt .= "`nTvMatch='" Config.Get("Display", "TvMatch", "") "'  ->  " (tv ? "#" tv.Index " " tv.Name : "NO MATCH")
        A_Clipboard := txt
        MsgBox(txt "`n`n(copied to clipboard)", "Google TV Host - displays", "0x40000")
    }

    ; "^!+g" -> "Ctrl+Alt+Shift+G"
    static KeyName(k) {
        s := ""
        while (StrLen(k) > 1 && InStr("^!+#*~$<>", SubStr(k, 1, 1))) {
            c := SubStr(k, 1, 1), k := SubStr(k, 2)
            s .= (c = "^") ? "Ctrl+" : (c = "!") ? "Alt+" : (c = "+") ? "Shift+" : (c = "#") ? "Win+" : ""
        }
        return s StrUpper(k)
    }

    ; ================= internals =================
    static _Reveal() {
        Emulator.State := "running"
        Emulator.Snap()                                   ; topmost now, still under the loader
        Loader.RaiseAbove()
        Loader.FadeToBackdrop(Config.Int("Loader", "FadeMs", 450), Emulator.KeepOnTop ? 0 : Emulator.Main)
        if Config.Bool("Isolation", "FocusTvOnStart", false)
            Isolation.ToggleFocus()
        SetTimer(() => Emulator.VerifyFill(), -1500)
        AudioRouting.Tick()
        this.RefreshTray()
        Logger.Info("Google TV is up")
    }

    static _Fail(msg) {
        Logger.Error(msg)
        if IsObject(Emulator.Mon)
            Loader.Show(Emulator.Mon, msg "`nUse the tray menu (Restart) to retry.")
        try TrayTip(msg, "Google TV Host", "Iconx")
        if !(Emulator.IsAlive() && W32.IsWindow(Emulator.Main))
            Emulator._Cleanup()
        this.RefreshTray()
    }

    static _OnEmulatorExited() {
        AudioRouting.Stop()
        if (this.Mode != "tv")
            return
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
        if ((reason = "Shutdown" || reason = "Logoff") && Emulator.IsAlive()) {
            h := Loader.Hwnd ? Loader.Hwnd : A_ScriptHwnd
            DllCall("ShutdownBlockReasonCreate", "ptr", h, "wstr", "Saving Google TV state...")
            Emulator.Shutdown(45)
            DllCall("ShutdownBlockReasonDestroy", "ptr", h)
        }
        AudioRouting.Stop()
        Isolation.Disable()
        Emulator._RemoveHook()
        return 0
    }

    static _OnDisplayChange(*) {
        SetTimer(this._resnapFn, -2000)
    }

    static _Hint(name, def) {
        k := Config.Get("Hotkeys", name, def)
        return (k = "") ? "" : "`t" this.KeyName(k)
    }

    static _InitTray() {
        L := this._labels
        L["header"]  := "Google TV: stopped"
        L["modeTv"]  := "Independent TV (Google TV owns the LG)"
        L["modeMon"] := "TV as a normal monitor"
        L["start"]   := "Start Google TV" this._Hint("StartStop", "^!+g")
        L["stop"]    := "Stop Google TV (save state)" this._Hint("StartStop", "^!+g")
        L["restart"] := "Restart Google TV" this._Hint("Restart", "^!+r")
        L["resnap"]  := "Re-snap to TV" this._Hint("Resnap", "^!+s")
        L["focus"]   := "Switch keyboard: TV / Windows" this._Hint("FocusToggle", "^!t")

        A_IconTip := "Google TV Host"
        m := A_TrayMenu
        m.Delete()
        m.Add(L["header"], (*) => 0)
        m.Disable(L["header"])
        m.Add()
        mm := Menu()
        mm.Add(L["modeTv"], (*) => App.SetMode("tv"), "Radio")
        mm.Add(L["modeMon"], (*) => App.SetMode("monitor"), "Radio")
        m.Add("Mode" this._Hint("Mode", "^!+m"), mm)
        m.Add()
        m.Add(L["start"], (*) => App.Start())
        m.Add(L["stop"], (*) => App.Stop())
        m.Add(L["restart"], (*) => App.Restart())
        m.Add(L["resnap"], (*) => App.Resnap())
        m.Add(L["focus"], (*) => Isolation.ToggleFocus())
        m.Add()
        am := Menu()
        am.Add("Audio status..." this._Hint("AudioStatus", "^!+a"), (*) => App.ShowAudioStatus())
        am.Add("Re-apply TV routing now", (*) => AudioRouting.Tick())
        am.Add("Unmute + 100% emulator stream", (*) => AudioRouting.FixSession())
        am.Add("Reset emulator routing to Windows default", (*) => AudioRouting.ClearRoute())
        am.Add("Open Windows volume mixer", (*) => Run("ms-settings:apps-volume"))
        m.Add("Audio", am)
        tm := Menu()
        tm.Add("List displays...", (*) => App.ShowDisplays())
        tm.Add("Open logs folder", (*) => Run(Logger.Dir))
        tm.Add("Edit config.ini", (*) => Run('notepad.exe "' Config.Path '"'))
        tm.Add("Reload host (Google TV keeps running)", (*) => Reload())
        m.Add("Tools", tm)
        m.Add()
        m.Add("Shut down Google TV && exit" this._Hint("ShutdownExit", "^!+q"), (*) => App.Stop(true))
        m.Default := L["resnap"]
        this._tray := m, this._modeMenu := mm
    }

    static RefreshTray(*) {
        if !this._tray
            return
        L := this._labels, m := this._tray, st := Emulator.State
        hdr := "Google TV: " st (this.Mode = "monitor" ? "  |  TV = normal monitor" : "")
        if (hdr != L["header"]) {
            try m.Rename(L["header"], hdr)
            L["header"] := hdr
        }
        if (this.Mode = "tv") {
            this._modeMenu.Check(L["modeTv"]), this._modeMenu.Uncheck(L["modeMon"])
        } else {
            this._modeMenu.Check(L["modeMon"]), this._modeMenu.Uncheck(L["modeTv"])
        }
        running := (st = "running")
        for id in ["stop", "restart", "resnap", "focus"] {
            if running
                m.Enable(L[id])
            else
                m.Disable(L[id])
        }
        if (st = "stopped")
            m.Enable(L["start"])
        else
            m.Disable(L["start"])
        A_IconTip := "Google TV Host`n" hdr
    }

    static _InitHotkeys() {
        ; 1) The single cross-environment key - works from both sides.
        k := Config.Get("Hotkeys", "FocusToggle", "^!t")
        if (k != "")
            this._Bind(k, (*) => Isolation.ToggleFocus())
        ; 2) Management keys - Windows side only (never while the TV has the keyboard).
        HotIf((*) => !Isolation.TrapKeys())
        binds := Map(
            "StartStop",    ["^!+g", (*) => App.StartStop()],
            "Restart",      ["^!+r", (*) => App.Restart()],
            "Resnap",       ["^!+s", (*) => App.Resnap()],
            "Mode",         ["^!+m", (*) => App.ToggleMode()],
            "AudioStatus",  ["^!+a", (*) => App.ShowAudioStatus()],
            "ShutdownExit", ["^!+q", (*) => App.Stop(true)]
        )
        for name, b in binds {
            k := Config.Get("Hotkeys", name, b[1])
            if (k != "")
                this._Bind(k, b[2])
        }
        HotIf()
    }

    static _Bind(key, fn) {
        try Hotkey(key, fn)
        catch as e
            Logger.Warn("Bad hotkey '" key "': " e.Message)
    }
}