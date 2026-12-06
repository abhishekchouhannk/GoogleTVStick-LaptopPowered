; lib\Bridge.ahk - lifecycle of the Python remote bridge (started/stopped/reaped with the host)
class Bridge {
    static Job := ""
    static Pid := 0
    static Status := Map()
    static _watchFn := ""
    static _restarts := []

    static Enabled => Config.Bool("Bridge", "Enabled", true) && Remote.Enabled
        && StrLower(Trim(Config.Get("Remote", "Backend", "bridge"))) = "bridge"
    static Script => A_ScriptDir "\bridge\remote_bridge.py"
    static MapFile => A_ScriptDir "\bridge\mapping.json"
    static LogFile => Logger.Dir "\bridge.log"

    static Init() {
        this._watchFn := ObjBindMethod(this, "_Watch")
        if this.Enabled
            this.Start()
    }

    static IsRunning() => this.Pid && ProcessExist(this.Pid)

    static Start() {
        if this.IsRunning()
            return true
        if !FileExist(this.Script) {
            Logger.Warn("Bridge script missing: " this.Script)
            return false
        }
        Remote.ExportMapping(this.MapFile)
        this.Job := ""
        try this.Job := Job(true)                                   ; dies with the host, whatever happens
        catch as e
            Logger.Warn("Bridge job: " e.Message)
        cmd := this._Command("--bridge")
        p := Proc.Spawn(cmd, A_ScriptDir "\bridge", this.LogFile, this.Job)
        if !p {
            Logger.Error("Bridge could not start - is Python on PATH? ([Bridge] Python=" Config.Get("Bridge", "Python", "python") ")")
            try TrayTip("Remote bridge could not start (Python not found?). See logs\bridge.log", "Google TV Host", "Icon!")
            return false
        }
        DllCall("CloseHandle", "ptr", p.Handle)
        this.Pid := p.Pid
        this.Status := Map()
        Logger.Info("Bridge started (pid " p.Pid "): " cmd)
        SetTimer(this._watchFn, 3000)
        return true
    }

    static Stop() {
        SetTimer(this._watchFn, 0)
        if this.IsRunning() {
            Logger.Info("Stopping bridge (pid " this.Pid ")")
            try ProcessClose(this.Pid)
            Sleep(150)
        }
        if IsObject(this.Job) {
            this.Job.Terminate()                                     ; python + its adb shell
            this.Job.Close()
        }
        this.Job := "", this.Pid := 0
        this.Status := Map()
    }

    static Restart(*) {
        this.Stop()
        if this.Enabled
            this.Start()
    }

    static RunDiagnostics(*) {
        Run(A_ComSpec ' /k ' this._Command("--diag --raw"), A_ScriptDir "\bridge")
    }

    static OnStatus(fields) {
        Loop fields.Length - 1 {
            kv := fields[A_Index + 1]
            if (p := InStr(kv, "="))
                this.Status[SubStr(kv, 1, p - 1)] := SubStr(kv, p + 1)
        }
        this.Status["at"] := A_TickCount
    }

    static StatusLine() {
        if !this.Enabled
            return "Bridge: off (Backend=" Config.Get("Remote", "Backend", "bridge") ")"
        if !this.IsRunning()
            return "Bridge: NOT RUNNING (see logs\bridge.log)"
        s := "Bridge: running (pid " this.Pid ")"
        for k in ["hid", "ble", "battery", "adb"]
            if this.Status.Has(k)
                s .= "  " k "=" this.Status[k]
        if (!this.Status.Has("at") || A_TickCount - this.Status["at"] > 20000)
            s .= "  (no heartbeat yet)"
        return s
    }

    ; --- internals ---
    static _Command(mode) {
        py := Trim(Config.Get("Bridge", "Python", "python"))
        ids := Remote.Ids()
        cmd := py ' -u "' this.Script '" ' mode
            . ' --hwnd ' A_ScriptHwnd
            . ' --adb "' Sdk.AdbExe '" --serial ' Emulator.Serial
            . ' --map "' this.MapFile '"'
            . ' --vid ' ids[1] ' --pid ' ids[2]
            . ' --name "' Config.Get("Remote", "DeviceMatch", "Chromecast") '"'
            . ' --battery-interval ' Config.Int("Bridge", "BatteryIntervalSec", 8)
        if !Config.Bool("Bridge", "KeepAlive", true)
            cmd .= " --no-keepalive"
        return cmd
    }

    static _Watch() {
        if !this.Enabled || this.IsRunning()
            return
        now := A_TickCount, recent := []
        for t in this._restarts
            if (now - t < 600000)
                recent.Push(t)
        this._restarts := recent
        if (recent.Length >= 5) {
            Logger.Error("Bridge keeps dying - giving up (see logs\bridge.log)")
            SetTimer(this._watchFn, 0)
            return
        }
        this._restarts.Push(now)
        Logger.Warn("Bridge exited - restarting")
        this.Pid := 0
        this.Start()
    }
}