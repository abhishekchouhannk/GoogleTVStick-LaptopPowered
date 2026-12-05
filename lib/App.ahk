; lib\App.ahk - orchestration: modes, lifecycle, displays, tray, hotkeys
class App {
    static Mode := "tv"
    static _gen := 0
    static _restartTimes := []
    static _tray := ""
    static _modeMenu := ""
    static _dispMenu := ""
    static _remoteMenu := ""
    static _labels := Map()
    static _lostDisplay := false

    static Init() {
        this.Mode := (StrLower(Trim(Config.Get("General", "Mode", "tv"))) = "monitor") ? "monitor" : "tv"
        Emulator.OnExited := ObjBindMethod(this, "_OnEmulatorExited")
        this._InitTray()
        this._InitHotkeys()
        OnExit(ObjBindMethod(this, "_OnScriptExit"))
        OnMessage(0x007E, ObjBindMethod(this, "_OnDisplayChange"))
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
        Remote.Update()
        if (mode = "monitor") {
            this.Stop()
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
            Logger.Error("No usable TV display (the built-in panel is never used)")
            MsgBox("No external display to use as the TV.`n`nConnected displays:`n" Monitors.Describe()
                . "`nPick one under tray > TV display, or plug the TV in.", "Google TV Host", "Icon! 0x40000")
            return
        }
        this._lostDisplay := false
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
            hwnd := Emulator.WaitMain(Config.Int("Emulator", "WindowTimeoutSec", 120), cancelled)
            if (!hwnd && !cancelled()) {                ; one automatic retry after a full cleanup
                Logger.Warn("Launch failed - cleaning up and retrying once")
                Emulator.KillAvdProcesses()
                Emulator.WaitAvdGone(10)
                Emulator.CleanStaleLocks()
                Emulator.Launch()
                hwnd := Emulator.WaitMain(Config.Int("Emulator", "WindowTimeoutSec", 120), cancelled)
            }
        }
        if cancelled()
            return
        if !hwnd
            return this._Fail("The emulator did not start. See logs\emulator.log.")
        Emulator.Attach(hwnd)
        AudioRouting.Start()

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
        ++this._gen
        Remote.ReleaseAll()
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
            Emulator.CleanStaleLocks()
            Emulator._Cleanup()
        }
        if exitAfter
            ExitApp()
        if (this.Mode = "tv" && IsObject(Emulator.Mon)) {
            Loader.Backdrop(Emulator.Mon)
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

    ; Saves the current state, then boots fresh (fixes a wedged app / crackling audio)
    static ColdBoot(*) {
        if (this.Mode != "tv")
            return
        Emulator.ColdBootNext := true
        Logger.Info("Cold boot requested")
        if (Emulator.State = "stopped")
            this.Start()
        else
            this.Restart()
    }

    static Resnap(*) {
        if (this.Mode != "tv")
            return
        mon := Monitors.FindTv()
        if !mon {
            if (Emulator.State = "running" || Emulator.State = "starting" || Isolation.Active)
                this._DisplayLost()
            return
        }
        Emulator.Mon := mon
        if Isolation.Active
            Isolation.SetMonitor(mon)
        if (Emulator.State != "running" && Emulator.State != "starting") {
            if (Isolation.Active) {
                Loader.Backdrop(mon)
                Loader.RaiseAbove()
            }
            return
        }
        Emulator.Snap()
        Emulator.SweepAux()
        if (Emulator.State = "running") {
            Loader.Backdrop(mon, Emulator.KeepOnTop ? 0 : Emulator.Main)
            SetTimer(() => Emulator.VerifyFill(), -1000)
        }
        Isolation.Sweep()
    }

    ; ================= displays =================
    static SelectDisplay(id) {
        Config.Set("Display", "TvOverride", id)
        Logger.Info("TV display override -> " (id = "" ? "auto" : id))
        this._RebuildDisplayMenu()
        this.Resnap()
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
        txt .= "`nTV display -> " (tv ? "#" tv.Index " " tv.Name : "NONE (no eligible external display)")
        A_Clipboard := txt
        MsgBox(txt "`n`n(copied to clipboard)", "Google TV Host - displays", "0x40000")
    }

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
        Emulator.Snap()
        Loader.RaiseAbove()
        Loader.FadeToBackdrop(Config.Int("Loader", "FadeMs", 450), Emulator.KeepOnTop ? 0 : Emulator.Main)
        if Config.Bool("Isolation", "FocusTvOnStart", false)
            Isolation.ToggleFocus()
        SetTimer(() => Emulator.VerifyFill(), -1500)
        AudioRouting.Tick()
        Remote.Update()
        this.RefreshTray()
        Logger.Info("Google TV is up")
    }

    static _Fail(msg) {
        Logger.Error(msg)
        if IsObject(Emulator.Mon)
            Loader.Show(Emulator.Mon, msg "`nUse the tray menu (Restart / Cold boot) to retry.")
        try TrayTip(msg, "Google TV Host", "Iconx")
        if !Emulator.Main {                              ; nothing usable came up: leave no orphans behind
            Emulator.KillAvdProcesses()
            Emulator.WaitAvdGone(10)
            Emulator.CleanStaleLocks()
            Emulator._Cleanup()
        }
        this.RefreshTray()
    }

    static _DisplayLost() {
        Logger.Warn("TV display lost - stopping Google TV (state will be saved). Nothing is shown on the laptop.")
        this._lostDisplay := true
        Isolation.Disable()
        Loader.Hide()
        if W32.IsWindow(Emulator.Main)
            W32.ShowWin(Emulator.Main, 0)                ; keep the TV window off the laptop while it saves
        Emulator.Mon := ""
        try TrayTip("TV display disconnected. Google TV is shutting down (state saved).`nIt resumes when a display comes back.", "Google TV Host", "Icon!")
        SetTimer(() => App.Stop(), -10)
    }

    static _OnDisplayChange(*) {
        SetTimer(ObjBindMethod(this, "_AfterDisplayChange"), -1500)
    }
    static _AfterDisplayChange() {
        this._RebuildDisplayMenu()
        if (this.Mode != "tv")
            return
        if (Emulator.State = "stopped" && !Isolation.Active) {
            if (this._lostDisplay && Monitors.FindTv() && Config.Bool("General", "AutoStart", true))
                this.Start()
            return
        }
        this.Resnap()
    }

    static _OnEmulatorExited() {
        AudioRouting.Stop()
        Remote.ReleaseAll()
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
            if IsObject(Emulator.Mon)
                Loader.Show(Emulator.Mon)
            SetTimer(() => App.Start(), -3000)
        } else {
            this._Fail("Google TV stopped unexpectedly.")
        }
    }

    ; Every exit (except reload / second instance) leaves NO emulator or adb process behind.
    static _OnScriptExit(reason, code) {
        keep := (reason = "Reload" || reason = "Single") && Config.Bool("General", "KeepEmulatorOnReload", true)
        Logger.Info("Host exiting (" reason ")" (keep ? " - leaving Google TV running" : ""))
        Remote.Shutdown()
        if (!keep && Emulator.IsAlive()) {
            h := Loader.Hwnd ? Loader.Hwnd : A_ScriptHwnd
            DllCall("ShutdownBlockReasonCreate", "ptr", h, "wstr", "Saving Google TV state...")
            Emulator.Shutdown((reason = "Shutdown" || reason = "Logoff") ? 45 : 90)
            DllCall("ShutdownBlockReasonDestroy", "ptr", h)
        }
        if (!keep && Config.Bool("General", "KillAdbServerOnExit", true))
            Sdk.RunCapture('"' Sdk.AdbExe '" kill-server', 10000)
        EmuConsole.Close()
        AudioRouting.Stop()
        Isolation.Disable()
        Emulator._RemoveHook()
        return 0
    }

    static _Hint(name, def) {
        k := Config.Get("Hotkeys", name, def)
        return (k = "") ? "" : "`t" this.KeyName(k)
    }
    static _DisplayItem(id) {
        return (*) => App.SelectDisplay(id)
    }

    static _RebuildDisplayMenu() {
        dm := this._dispMenu
        if !dm
            return
        dm.Delete()
        override := Trim(Config.Get("Display", "TvOverride", ""))
        auto := "Auto  (match '" Config.Get("Display", "TvMatch", "LG TV") "')"
        dm.Add(auto, this._DisplayItem(""), "Radio")
        if (override = "")
            dm.Check(auto)
        any := false
        for m in Monitors.List() {
            if m.Internal
                continue                                     ; the laptop panel is never offered
            any := true
            id := m.HwId != "" ? m.HwId : m.Device
            label := Format("{}  ({}x{}) #{}{}", m.Name, m.Width, m.Height, m.Index, m.Primary ? "  [primary]" : "")
            dm.Add(label, this._DisplayItem(id), "Radio")
            if (override != "" && override = id)
                dm.Check(label)
        }
        if !any {
            dm.Add("(no external display connected)", (*) => 0)
            dm.Disable("(no external display connected)")
        }
        dm.Add()
        dm.Add("Re-scan displays", (*) => App._RebuildDisplayMenu())
        dm.Add("List displays...", (*) => App.ShowDisplays())
    }

    static _InitTray() {
        L := this._labels
        L["header"]   := "Google TV: stopped"
        L["modeTv"]   := "Independent TV (Google TV owns the TV)"
        L["modeMon"]  := "TV as a normal monitor"
        L["start"]    := "Start Google TV" this._Hint("StartStop", "^!+g")
        L["stop"]     := "Stop Google TV (save state)" this._Hint("StartStop", "^!+g")
        L["restart"]  := "Restart Google TV" this._Hint("Restart", "^!+r")
        L["cold"]     := "Cold boot Google TV (fresh boot, state is still saved first)" this._Hint("ColdBoot", "^!+c")
        L["resnap"]   := "Re-snap to TV" this._Hint("Resnap", "^!+s")
        L["focus"]    := "Switch keyboard: TV / Windows" this._Hint("FocusToggle", "^!t")
        L["rEnabled"] := "Remote enabled"
        L["rAll"]     := "Inspector: show ALL keyboards"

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
        this._dispMenu := Menu()
        m.Add("TV display", this._dispMenu)
        m.Add()
        m.Add(L["start"], (*) => App.Start())
        m.Add(L["stop"], (*) => App.Stop())
        m.Add(L["restart"], (*) => App.Restart())
        m.Add(L["cold"], (*) => App.ColdBoot())
        m.Add(L["resnap"], (*) => App.Resnap())
        m.Add(L["focus"], (*) => Isolation.ToggleFocus())
        m.Add()
        rm := Menu()
        rm.Add(L["rEnabled"], (*) => Remote.SetEnabled(!Remote.Enabled))
        rm.Add("Inspect last keys...", (*) => Remote.Inspect())
        rm.Add(L["rAll"], (*) => (Remote.InspectAll := !Remote.InspectAll))
        rm.Add("List input devices...", (*) => Remote.ListDevices())
        rm.Add("Re-scan devices", (*) => Remote.Rescan())
        rm.Add("Test: send DPAD_RIGHT to Google TV", (*) => Remote.Test())
        m.Add("Remote", rm)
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
        this._tray := m, this._modeMenu := mm, this._remoteMenu := rm
        this._RebuildDisplayMenu()
    }

    static RefreshTray(*) {
        if !this._tray
            return
        L := this._labels, m := this._tray, st := Emulator.State
        hdr := "Google TV: " st (this.Mode = "monitor" ? "  |  TV = normal monitor" : "")
            . (Remote.Present ? "  |  remote" : "")
        if (hdr != L["header"]) {
            try m.Rename(L["header"], hdr)
            L["header"] := hdr
        }
        if (this.Mode = "tv")
            this._modeMenu.Check(L["modeTv"]), this._modeMenu.Uncheck(L["modeMon"])
        else
            this._modeMenu.Check(L["modeMon"]), this._modeMenu.Uncheck(L["modeTv"])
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
        if (st = "stopped" || running)
            m.Enable(L["cold"])
        else
            m.Disable(L["cold"])
        rm := this._remoteMenu
        if Remote.Enabled
            rm.Check(L["rEnabled"])
        else
            rm.Uncheck(L["rEnabled"])
        if Remote.InspectAll
            rm.Check(L["rAll"])
        else
            rm.Uncheck(L["rAll"])
        Remote.Update()
        A_IconTip := "Google TV Host`n" hdr
    }

    static _InitHotkeys() {
        k := Config.Get("Hotkeys", "FocusToggle", "^!t")
        if (k != "")
            this._Bind(k, (*) => Isolation.ToggleFocus())
        HotIf((*) => !Isolation.TrapKeys())
        binds := Map(
            "StartStop",    ["^!+g", (*) => App.StartStop()],
            "Restart",      ["^!+r", (*) => App.Restart()],
            "ColdBoot",     ["^!+c", (*) => App.ColdBoot()],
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