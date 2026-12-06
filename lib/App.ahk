; lib\App.ahk - orchestration: serialized operations, modes, displays, tray, hotkeys
class App {
    static Mode := "tv"
    static _gen := 0
    static _busy := false
    static _pending := ""
    static _waitingForDisplay := false
    static _restartTimes := []
    static _dispFn := ""
    static _tray := ""
    static _modeMenu := ""
    static _displayMenu := ""
    static _remoteMenu := ""
    static _dispSig := ""
    static _labels := Map()

    static Init() {
        this.Mode := (StrLower(Trim(Config.Get("General", "Mode", "tv"))) = "monitor") ? "monitor" : "tv"
        Emulator.OnExited := ObjBindMethod(this, "_OnEmulatorExited")
        this._dispFn := ObjBindMethod(this, "_CheckDisplays")
        this._InitTray()
        this._InitHotkeys()
        Remote.Init()
        Bridge.Init()                                                  ; [bridge]
        OnExit(ObjBindMethod(this, "_OnScriptExit"))
        OnMessage(0x007E, ObjBindMethod(this, "_OnDisplayChange"))
        SetTimer(ObjBindMethod(this, "RefreshTray"), 1500)
        this.RefreshTray()
        Logger.Info("Mode: " this.Mode)
        if (this.Mode = "monitor")
            SetTimer(() => App.Request("cleanup"), -300)
    }

    static IsBusy() => this._busy

    ; ================= operation queue =================
    static Request(op, *) {
        op := StrLower(op)
        if this._busy {
            if (Emulator.State = "starting" && op != "start")
                ++this._gen
            if (this._pending != op)
                Logger.Info("Queued: " op)
            this._pending := op
            return
        }
        this._busy := true
        this.RefreshTray()
        try {
            while (op != "") {
                Logger.Info("> " op)
                try this._Do(op)
                catch as e
                    Logger.Error("Operation '" op "' failed: " e.Message " (" e.What ", line " e.Line ")")
                op := this._pending, this._pending := ""
            }
        } finally {
            this._busy := false
            this.RefreshTray()
        }
    }

    static _Do(op) {
        switch op {
            case "start":      this._Start(false)
            case "cold":       this._Stop(), this._Start(true)
            case "stop":       this._Stop()
            case "restart":    this._Stop(), this._Start(false)
            case "startstop":  (Emulator.State = "stopped") ? this._Start(false) : this._Stop()
            case "tv":         this._SetMode("tv")
            case "monitor":    this._SetMode("monitor")
            case "togglemode": this._SetMode(this.Mode = "tv" ? "monitor" : "tv")
            case "cleanup":    this._CleanupLeftovers()
            case "exit":       this._Stop(), ExitApp()
        }
    }

    ; ================= lifecycle =================
    static _Start(cold := false) {
        if (this.Mode != "tv") {
            this.Mode := "tv"
            Config.Set("General", "Mode", "tv")
        }
        if (Emulator.State = "running")
            return this.Resnap()
        if (Emulator.State != "stopped")
            return
        gen := ++this._gen
        cancelled := () => gen != App._gen

        mon := Monitors.FindTv()
        if (!IsObject(mon) || mon.Internal) {
            this._waitingForDisplay := true
            msg := Monitors.Candidates().Length
                ? "TV display not found. Pick one in tray > TV display (Google TV starts automatically when the TV returns)."
                : "No external display connected - Google TV never runs on the laptop screen. It starts when a TV is connected."
            Logger.Warn(msg)
            try TrayTip(msg, "Google TV Host", "Icon!")
            return
        }
        this._waitingForDisplay := false
        Logger.Info(Format("TV: #{} '{}' {}x{} at {},{}", mon.Index, mon.Name, mon.Width, mon.Height, mon.Left, mon.Top))
        Emulator.Mon := mon
        Emulator.Activatable := false
        Emulator.State := "starting"
        this.RefreshTray()
        Loader.Show(mon)
        Isolation.Enable(mon)
        Isolation.KeepAwake(true)

        hwnd := cold ? 0 : Emulator.FindMain()
        attempts := Max(1, Config.Int("Emulator", "LaunchAttempts", 2))
        if hwnd {
            Logger.Info("Emulator already running - attaching")
        } else {
            Loop attempts {
                if (hwnd := Emulator.PrepareLaunch())
                    break
                if cancelled()
                    return
                Emulator.PrePosition(mon)
                if Emulator.Launch(cold || Config.Bool("Emulator", "ForceColdBoot", false))
                    hwnd := Emulator.WaitMain(Config.Int("Emulator", "WindowTimeoutSec", 150), cancelled)
                if (hwnd || cancelled())
                    break
                Logger.Warn("Launch attempt " A_Index "/" attempts " failed - cleaning up" (A_Index < attempts ? " and retrying" : ""))
                Emulator.Reap(1000)
            }
        }
        if cancelled()
            return
        if !hwnd
            return this._Fail("Google TV could not start (" attempts " attempts). See logs\emulator.log.")
        Emulator.Attach(hwnd)
        AudioRouting.Start()

        booted := Emulator.WaitBoot(Config.Int("Emulator", "BootTimeoutSec", 300), cancelled)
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

    static _Stop() {
        ++this._gen
        lost := this._waitingForDisplay
        AudioRouting.Stop()
        Remote.ReleaseAll()
        if Emulator.IsAlive() {
            if (!lost && IsObject(Emulator.Mon))
                Loader.Show(Emulator.Mon)
            if (this.Mode = "monitor" && Config.Bool("Audio", "ResetRoutingInMonitorMode", false))
                AudioRouting.ClearRoute()
            Emulator.Activatable := false
            ok := Emulator.Shutdown(Config.Int("Shutdown", "GracefulTimeoutSec", 90))
            Logger.Info("Google TV shut down (clean=" ok ")")
        } else {
            Emulator.Reap(500)
            Emulator._Cleanup()
        }
        if (this.Mode = "tv" && !lost && IsObject(Emulator.Mon)) {
            Loader.Backdrop(Emulator.Mon)
            Loader.RaiseAbove()
            Isolation.KeepAwake(false)
        } else {
            Loader.Hide()
            Isolation.Disable()
        }
    }

    static _SetMode(mode) {
        if (mode = this.Mode) {
            if (mode = "tv" && Emulator.State = "stopped")
                this._Start(false)
            return
        }
        this.Mode := mode
        Config.Set("General", "Mode", mode)
        Logger.Info("Mode -> " mode)
        if (mode = "monitor") {
            this._Stop()
            try TrayTip("The TV is now a normal extended display.", "Google TV Host", "Iconi")
        } else {
            this._Start(false)
        }
    }

    static _CleanupLeftovers() {
        if Emulator.IsAlive() {
            Logger.Warn("Monitor mode: a Google TV instance is still running - shutting it down")
            Emulator.Shutdown(Config.Int("Shutdown", "GracefulTimeoutSec", 90))
        } else {
            Emulator.Reap(500)
        }
        Emulator._Cleanup()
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

    static PickDisplay(device, *) {
        Monitors.Override := device
        Logger.Info("TV display: " (device = "" ? "automatic (TvMatch)" : device))
        this._BuildDisplayMenu(true)
        if (this.Mode != "tv")
            return
        if (Emulator.State = "running" || Emulator.State = "starting")
            this.Resnap()
        else
            this.Request("start")
    }

    static ShowAudioStatus(*) {
        txt := ""
        try txt := AudioRouting.Status()
        catch as e
            txt := "Audio status failed: " e.Message
        MsgBox(txt, "Google TV Host - audio", "0x40000")
    }

    static ShowBridgeStatus(*) {                                       ; [bridge]
        MsgBox(Remote.Status() "`n`nBridge log: " Bridge.LogFile, "Google TV Host - remote bridge", "0x40000")
    }

    static ShowLastRemoteKey(*) {
        ev := Remote.LastRemote
        if !IsObject(ev)
            return MsgBox("No remote button seen yet.`n`n" Remote.Status(), "Google TV Host - remote", "0x40000")
        MsgBox(Format("Last remote key ({1})`n`nToken:    {2}`nDetails:  {3}`nMapped:   {4}`nDevice:   {5}"
            , ev.Time, ev.Token, ev.Details, ev.Mapped, ev.Device), "Google TV Host - remote", "0x40000")
    }

    static ShowDisplays(*) {
        txt := Monitors.Describe()
        tv := Monitors.FindTv()
        txt .= "`nGoogle TV display  ->  " (IsObject(tv) ? "#" tv.Index " " tv.Name : "NONE")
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
        this.RefreshTray()
        Logger.Info("Google TV is up")
    }

    static _Fail(msg) {
        Logger.Error(msg)
        if IsObject(Emulator.Mon)
            Loader.Show(Emulator.Mon, msg "`nUse the tray menu (Restart / Cold boot) to retry.")
        try TrayTip(msg, "Google TV Host", "Iconx")
        Emulator.Reap(500)
        Emulator._Cleanup(false)
    }

    static _OnEmulatorExited() {
        AudioRouting.Stop()
        Remote.ReleaseAll()
        if (this.Mode != "tv" || this._waitingForDisplay)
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
            SetTimer(() => App.Request("start"), -3000)
        } else {
            this._Fail("Google TV stopped unexpectedly.")
        }
    }

    static _OnScriptExit(reason, code) {
        keep := (reason = "Reload" || reason = "Single")
        ++this._gen
        try Bridge.Stop()                                              ; [bridge] always; the next instance starts its own
        if keep {
            Emulator.DetachForReload()
            Logger.Info("Host " reason ": leaving Google TV running for the new instance")
        } else {
            h := Loader.Hwnd ? Loader.Hwnd : A_ScriptHwnd
            sys := (reason = "Shutdown" || reason = "Logoff")
            if sys
                DllCall("ShutdownBlockReasonCreate", "ptr", h, "wstr", "Saving Google TV state...")
            if Emulator.IsAlive() {
                Logger.Info("Host exiting (" reason ") - shutting Google TV down")
                try Remote.ReleaseAll()
                try Emulator.Shutdown(Config.Int("Cleanup", "ExitShutdownTimeoutSec", 60))
            } else {
                try Emulator.Reap(500)
            }
            if sys
                DllCall("ShutdownBlockReasonDestroy", "ptr", h)
        }
        try EmuConsole.Close()
        try AudioRouting.Stop()
        try Isolation.Disable()
        try Emulator._RemoveHook()
        if !keep {
            if Config.Bool("Cleanup", "KillAdbServerOnExit", true)
                try Sdk.AdbKillServer()
            Emulator.CloseJob()
            Logger.Info("Host exited cleanly")
        }
        return 0
    }

    static _OnDisplayChange(*) {
        SetTimer(this._dispFn, -500)
    }

    static _CheckDisplays() {
        this._BuildDisplayMenu(true)
        if (this.Mode != "tv")
            return
        mon := Monitors.FindTv()
        st := Emulator.State
        if (st = "running" || st = "starting") {
            if !IsObject(mon) {
                Logger.Warn("TV display disappeared - stopping Google TV (resumes when it returns)")
                this._waitingForDisplay := true
                Emulator.Hold()
                Loader.Hide()
                Isolation.Disable()
                this.Request("stop")
                return
            }
            this.Resnap()
        } else if (st = "stopped" && this._waitingForDisplay && IsObject(mon)) {
            Logger.Info("TV display available - starting Google TV")
            this.Request("start")
        }
    }

    static _BuildDisplayMenu(force := false) {
        if !this._displayMenu
            return
        list := Monitors.List()
        sig := Monitors.Override "|"
        for m in list
            sig .= m.Device m.Name m.Left m.Top m.Width m.Height m.Internal "|"
        if (!force && sig = this._dispSig)
            return
        this._dispSig := sig
        dm := this._displayMenu
        dm.Delete()
        auto := "Automatic: '" Config.Get("Display", "TvMatch", "LG TV") "'"
        dm.Add(auto, (*) => App.PickDisplay(""), "Radio")
        if (Monitors.Override = "")
            dm.Check(auto)
        dm.Add()
        solo := list.Length < 2
        for m in list {
            label := StrReplace(m.Name, "&", "&&") "   " m.Width "x" m.Height "   [" m.Device "]"
            if (m.Internal || solo) {
                label .= "   - laptop screen, never used"
                dm.Add(label, (*) => 0)
                dm.Disable(label)
            } else {
                dm.Add(label, ObjBindMethod(App, "PickDisplay", m.Device), "Radio")
                if (Monitors.Override = m.Device)
                    dm.Check(label)
            }
        }
    }

    static _Hint(name, def) {
        k := Config.Get("Hotkeys", name, def)
        return (k = "") ? "" : "`t" this.KeyName(k)
    }

    static _InitTray() {
        L := this._labels
        L["header"]   := "Google TV: stopped"
        L["modeTv"]   := "Independent TV (Google TV owns the TV)"
        L["modeMon"]  := "TV as a normal monitor"
        L["start"]    := "Start Google TV" this._Hint("StartStop", "^!+g")
        L["stop"]     := "Stop Google TV (save state)" this._Hint("StartStop", "^!+g")
        L["restart"]  := "Restart Google TV" this._Hint("Restart", "^!+r")
        L["cold"]     := "Cold boot Google TV (fresh OS boot)" this._Hint("ColdBoot", "^!+c")
        L["resnap"]   := "Re-snap to TV" this._Hint("Resnap", "^!+s")
        L["focus"]    := "Switch keyboard: TV / Windows" this._Hint("FocusToggle", "^!t")
        L["remoteOn"] := "Remote input enabled"

        A_IconTip := "Google TV Host"
        m := A_TrayMenu
        m.Delete()
        m.Add(L["header"], (*) => 0)
        m.Disable(L["header"])
        m.Add()
        mm := Menu()
        mm.Add(L["modeTv"], (*) => App.Request("tv"), "Radio")
        mm.Add(L["modeMon"], (*) => App.Request("monitor"), "Radio")
        m.Add("Mode" this._Hint("Mode", "^!+m"), mm)
        dm := Menu()
        m.Add("TV display", dm)
        m.Add()
        m.Add(L["start"], (*) => App.Request("start"))
        m.Add(L["stop"], (*) => App.Request("stop"))
        m.Add(L["restart"], (*) => App.Request("restart"))
        m.Add(L["cold"], (*) => App.Request("cold"))
        m.Add(L["resnap"], (*) => App.Resnap())
        m.Add(L["focus"], (*) => Isolation.ToggleFocus())
        m.Add()
        rm := Menu()
        rm.Add("Inspect remote keys (tokens, scan codes, mapping)...", (*) => RemoteInspector.Show())
        rm.Add("Show last remote key", (*) => App.ShowLastRemoteKey())
        rm.Add()
        for k in ["Home", "Back", "Select", "Up", "Down"]
            rm.Add("Test on TV: " k, ObjBindMethod(Remote, "Test", k))
        rm.Add()
        rm.Add("Bridge status...", (*) => App.ShowBridgeStatus())                      ; [bridge]
        rm.Add("Restart bridge", (*) => Bridge.Restart())                              ; [bridge]
        rm.Add("Run remote diagnostics (console window)...", (*) => Bridge.RunDiagnostics())   ; [bridge]
        rm.Add("Open bridge log", (*) => Run('notepad.exe "' Bridge.LogFile '"'))      ; [bridge]
        rm.Add(L["remoteOn"], (*) => Remote.SetEnabled(!Remote.Enabled))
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
        m.Add("Shut down Google TV && exit" this._Hint("ShutdownExit", "^!+q"), (*) => App.Request("exit"))
        m.Default := L["resnap"]
        this._tray := m, this._modeMenu := mm, this._displayMenu := dm, this._remoteMenu := rm
        this._BuildDisplayMenu(true)
    }

    static RefreshTray(*) {
        if !this._tray
            return
        L := this._labels, m := this._tray, st := Emulator.State
        hdr := "Google TV: " st (this._busy ? " (busy)" : "") (this.Mode = "monitor" ? "  |  TV = normal monitor" : "")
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
        for id in ["restart", "resnap", "focus"] {
            if running
                m.Enable(L[id])
            else
                m.Disable(L[id])
        }
        if (st = "stopped")
            m.Enable(L["start"]), m.Disable(L["stop"])
        else
            m.Disable(L["start"]), m.Enable(L["stop"])
        if (st = "stopping")
            m.Disable(L["cold"])
        else
            m.Enable(L["cold"])
        if Remote.Enabled
            this._remoteMenu.Check(L["remoteOn"])
        else
            this._remoteMenu.Uncheck(L["remoteOn"])
        br := !Remote.Enabled ? "off" : (Bridge.Enabled ? (Bridge.IsRunning() ? "bridge ok" : "bridge DOWN") : "rawinput")   ; [bridge]
        A_IconTip := SubStr("Google TV Host`n" hdr "`nRemote: " br
            . (Bridge.Status.Has("ble") ? " / link " Bridge.Status["ble"] : ""), 1, 127)
    }

    static _InitHotkeys() {
        k := Config.Get("Hotkeys", "FocusToggle", "^!t")
        if (k != "")
            this._Bind(k, (*) => Isolation.ToggleFocus())
        HotIf((*) => !Isolation.TrapKeys())
        binds := Map(
            "StartStop",    ["^!+g", (*) => App.Request("startstop")],
            "Restart",      ["^!+r", (*) => App.Request("restart")],
            "ColdBoot",     ["^!+c", (*) => App.Request("cold")],
            "Resnap",       ["^!+s", (*) => App.Resnap()],
            "Mode",         ["^!+m", (*) => App.Request("togglemode")],
            "AudioStatus",  ["^!+a", (*) => App.ShowAudioStatus()],
            "ShutdownExit", ["^!+q", (*) => App.Request("exit")]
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