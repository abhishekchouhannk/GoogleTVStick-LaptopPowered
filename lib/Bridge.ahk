; lib\Bridge.ahk - lifecycle + IPC for the Python remote bridge (bridge\gtv_remote_bridge.py)
;   AHK -> bridge : lines on the bridge's stdin (state / key / tap / releaseall / reload / quit).
;                   If the host dies the pipe breaks and the bridge exits; its Job kills it regardless.
;   bridge -> AHK : WM_COPYDATA (dwData 'GTVB'), tab-separated: hello/hid/key/special/link/battery/log/bye.
class Bridge {
    static Pid := 0
    static Job := ""
    static hIn := 0
    static Running := false
    static LinkState := "unknown"
    static Battery := ""
    static OwnedPaths := Map()
    static _inbox := []
    static _drainFn := ""
    static _watchFn := ""
    static _lastState := ""
    static _restarts := []

    static Enabled => Config.Bool("Bridge", "Enabled", true)
    static Script => A_ScriptDir "\bridge\gtv_remote_bridge.py"

    static PythonCmd {
        get {
            p := Trim(Config.Get("Bridge", "Python", ""))
            if (p = "") {
                venv := A_ScriptDir "\bridge\.venv\Scripts\python.exe"
                return FileExist(venv) ? '"' venv '"' : "python"
            }
            if FileExist(p)
                return '"' p '"'
            if FileExist(A_ScriptDir "\" p)
                return '"' A_ScriptDir "\" p '"'
            return p                                               ; e.g. "python" or "py -3" on PATH
        }
    }

    static Init() {
        this._drainFn := ObjBindMethod(this, "_Drain")
        this._watchFn := ObjBindMethod(this, "_Watch")
        OnMessage(0x004A, ObjBindMethod(this, "_OnCopyData"))     ; WM_COPYDATA
    }

    static Start(*) {
        if !(this.Enabled && Remote.Enabled) {
            Logger.Info("Remote bridge not started (disabled in config)")
            return false
        }
        if (this.Pid && ProcessExist(this.Pid))
            return true
        this._Cleanup()
        this.ReapOrphans()
        if !FileExist(this.Script) {
            Logger.Warn("Remote bridge script missing: " this.Script)
            return false
        }
        Sdk.AdbStartServer()                                       ; adb server stays OUTSIDE the bridge job
        logf := Logger.Dir "\bridge.log"
        if FileExist(logf)
            try FileMove(logf, Logger.Dir "\bridge.prev.log", true)
        cmd := this.PythonCmd ' -u "' this.Script '" --config "' Config.Path '" --ahk-hwnd ' A_ScriptHwnd
            . ' --adb "' Sdk.AdbExe '" --serial ' Emulator.Serial
        try this.Job := Job(true)
        catch as e
            Logger.Warn("Bridge job object failed: " e.Message)
        p := Proc.Spawn(cmd, A_ScriptDir "\bridge", logf, this.Job, true)
        if !p {
            Logger.Error("Could not start the remote bridge: " cmd)
            this.Job := ""
            return false
        }
        DllCall("CloseHandle", "ptr", p.Handle)
        this.Pid := p.Pid, this.hIn := p.StdIn
        Logger.Info("Remote bridge started (pid " p.Pid ")")
        SetTimer(this._watchFn, 500)
        return true
    }

    static Stop(timeoutMs := 3000) {
        SetTimer(this._watchFn, 0)
        if (this.Pid && ProcessExist(this.Pid)) {
            this.Send("quit")
            deadline := A_TickCount + timeoutMs
            while (ProcessExist(this.Pid) && A_TickCount < deadline)
                Sleep(50)
            Logger.Info("Remote bridge stopped" (ProcessExist(this.Pid) ? " (terminated)" : ""))
        }
        this._Cleanup()
    }

    static Restart(*) {
        this._restarts := []
        this.Stop()
        this.Start()
    }

    static Send(line) {
        if !this.hIn
            return false
        data := line "`n"
        n := StrPut(data, "UTF-8") - 1
        buf := Buffer(n + 1, 0)
        StrPut(data, buf, "UTF-8")
        w := 0
        if !DllCall("WriteFile", "ptr", this.hIn, "ptr", buf, "uint", n, "uint*", &w, "ptr", 0) {
            Logger.Warn("Bridge pipe write failed (" A_LastError ")")
            return false
        }
        return true
    }

    static Key(target, down) => this.Send("key " target " " (down ? 1 : 0))

    static Owns(path) => this.Running && path != "" && this.OwnedPaths.Has(StrLower(path))

    ; Python processes running our bridge script that this host doesn't own (diagnostic consoles excluded)
    static ReapOrphans() {
        snap := Proc.Snapshot()
        roots := []
        for p in snap
            if (RegExMatch(p.Name, "i)^(python|pythonw|py)[\d.]*\.exe$") && InStr(p.Cmd, "gtv_remote_bridge.py")
                && !InStr(p.Cmd, "--inspect") && p.Pid != this.Pid)
                roots.Push(p.Pid)
        if !roots.Length
            return
        all := Proc.WithDescendants(roots, snap)
        Logger.Warn("Killing orphaned remote bridge process(es): " Emulator._PidList(all))
        Proc.Kill(all)
        Sleep(300)
    }

    ; A visible console with live GATT/link/HID diagnostics (runs next to the real bridge)
    static OpenDiagnostics(*) {
        if !FileExist(this.Script)
            return MsgBox("Bridge script not found:`n" this.Script, "Google TV Host", "Icon! 0x40000")
        inner := this.PythonCmd ' -u "' this.Script '" --inspect --config "' Config.Path '"'
        Run(A_ComSpec ' /k "' inner '"', A_ScriptDir "\bridge")
    }

    ; ---------------- internals ----------------
    static _OnCopyData(wParam, lParam, msg, hwnd) {
        if (NumGet(lParam, 0, "uptr") != 0x47545642)              ; 'GTVB'
            return
        this._inbox.Push(StrGet(NumGet(lParam, 16, "ptr"), NumGet(lParam, 8, "uint"), "UTF-8"))
        SetTimer(this._drainFn, -1)                               ; reply to SendMessage immediately
        return 1
    }

    static _Drain() {
        while this._inbox.Length
            this._Handle(this._inbox.RemoveAt(1))
    }

    static _Handle(line) {
        f := StrSplit(line, "`t")
        g := (i) => (f.Length >= i ? f[i] : "")
        switch g(1) {
            case "hello":
                this.Running := true
                this._lastState := ""                             ; push state again
                Logger.Info("Remote bridge ready (v" g(2) ", pid " g(3) ")")
            case "bye":
                this.Running := false
            case "log":
                lvl := g(2)
                Logger.Write(lvl = "ERROR" ? "ERROR" : lvl = "WARN" ? "WARN " : "INFO ", "bridge: " g(3))
            case "hid":
                p := StrLower(g(2))
                if (g(3) = "open")
                    this.OwnedPaths[p] := g(4)
                else if this.OwnedPaths.Has(p)
                    this.OwnedPaths.Delete(p)
            case "link":
                this.LinkState := g(2)
            case "battery":
                this.Battery := g(2)
            case "key":
                Remote.NoteBridge(g(2), g(3) = "1", g(4), g(5), g(6), g(7))
            case "special":
                Remote.BridgeSpecial(g(2))
            case "pong":
                Logger.Info("Remote bridge: pong")
        }
    }

    static _Watch() {
        if (this.Pid && !ProcessExist(this.Pid)) {
            Logger.Warn("Remote bridge exited unexpectedly - see logs\bridge.prev.log after restart")
            this._Cleanup()
            now := A_TickCount, recent := []
            for t in this._restarts
                if (now - t < 600000)
                    recent.Push(t)
            this._restarts := recent
            if (recent.Length < 5) {
                this._restarts.Push(now)
                this.Start()
            } else {
                SetTimer(this._watchFn, 0)
                Logger.Error("Remote bridge keeps crashing - giving up (tray > Remote > Restart remote bridge)")
                try TrayTip("The remote bridge keeps crashing - see logs\bridge.log", "Google TV Host", "Iconx")
            }
            return
        }
        st := Format("state tv={} running={} serial={}", App.Mode = "tv" ? 1 : 0
            , Emulator.State = "running" ? 1 : 0, Emulator.Serial)
        if (st != this._lastState && this.Send(st))
            this._lastState := st
    }

    static _Cleanup() {
        if this.hIn {
            DllCall("CloseHandle", "ptr", this.hIn)               ; EOF on the bridge's stdin
            this.hIn := 0
        }
        if IsObject(this.Job) {
            this.Job.Terminate()                                  ; bridge + its adb shell client
            this.Job.Close()
        }
        this.Job := ""
        this.Pid := 0, this.Running := false, this.LinkState := "unknown", this.Battery := ""
        this.OwnedPaths := Map(), this._lastState := ""
    }
}