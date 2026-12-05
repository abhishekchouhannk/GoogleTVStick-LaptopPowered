; lib\EmuConsole.ahk - persistent, non-blocking link to the emulator console (127.0.0.1:<ConsolePort>).
; "event send EV_KEY:<code>:<0|1>" types straight into the VM's virtual keyboard: no Windows focus involved.
class EmuConsole {
    static s := -1
    static _wsa := false
    static _pid := 0
    static _lastFail := 0
    static _busy := false

    static Connected => this.s != -1

    static Key(code, down) => this.Send("event send EV_KEY:" code ":" (down ? 1 : 0))
    static Tap(code) => this.Send("event send EV_KEY:" code ":1 EV_KEY:" code ":0")
    static Warm(*) => this._Ensure()

    static Reconnect(*) {
        this.Close()
        this._lastFail := 0
        ok := this._Ensure()
        TrayTip("Emulator console " (ok ? "connected." : "NOT reachable (is Google TV running?)"), "Google TV Host", ok ? "Iconi" : "Icon!")
    }

    static Send(line) {
        if !this._Ensure()
            return false
        this._Drain()                                 ; also detects a console the emulator closed
        if (this.s = -1 && !this._Ensure())
            return false
        if this._SendRaw(line "`r`n")
            return true
        this.Close()
        return this._Ensure() && this._SendRaw(line "`r`n")
    }

    static Close() {
        if (this.s != -1) {
            DllCall("ws2_32\closesocket", "ptr", this.s)
            this.s := -1
        }
    }

    ; --- internals ---
    static _Ensure() {
        if (this.s != -1 && this._pid = Emulator.Pid)
            return true
        this.Close()
        if (this._busy || !Emulator.Pid || (Emulator.State != "running" && Emulator.State != "starting"))
            return false
        if (A_TickCount - this._lastFail < 1500)
            return false
        ok := false
        this._busy := true
        try
            ok := this._Connect()
        finally
            this._busy := false
        if ok
            this._pid := Emulator.Pid
        else
            this._lastFail := A_TickCount
        return ok
    }

    static _Connect() {
        if !this._wsa {
            wsa := Buffer(408, 0)
            if DllCall("ws2_32\WSAStartup", "ushort", 0x0202, "ptr", wsa, "int")
                return false
            this._wsa := true
        }
        s := DllCall("ws2_32\socket", "int", 2, "int", 1, "int", 6, "ptr")
        if (s = -1)
            return false
        nb := Buffer(4, 0)
        NumPut("uint", 1, nb)
        DllCall("ws2_32\ioctlsocket", "ptr", s, "uint", 0x8004667E, "ptr", nb)   ; FIONBIO - never freeze the script
        addr := Buffer(16, 0)
        NumPut("ushort", 2, addr, 0)
        NumPut("ushort", DllCall("ws2_32\htons", "ushort", Emulator.Port, "ushort"), addr, 2)
        NumPut("uint", 0x0100007F, addr, 4)                                        ; 127.0.0.1
        DllCall("ws2_32\connect", "ptr", s, "ptr", addr, "int", 16)
        st := 0, deadline := A_TickCount + 3000
        while (A_TickCount < deadline && !(st := this._ConnState(s)))
            Sleep(15)
        if (st != 1) {
            DllCall("ws2_32\closesocket", "ptr", s)
            return false
        }
        this.s := s
        banner := this._ReadUntil(2000)
        tokFile := EnvGet("USERPROFILE") "\.emulator_console_auth_token"
        tok := FileExist(tokFile) ? Trim(FileRead(tokFile), " `t`r`n") : ""
        if (tok != "" && InStr(banner, "auth")) {
            this._SendRaw("auth " tok "`r`n")
            r := this._ReadUntil(2000)
            if !InStr(r, "OK") {
                Logger.Warn("Emulator console auth failed: " Trim(r, " `r`n"))
                this.Close()
                return false
            }
        }
        Logger.Info("Emulator console connected (port " Emulator.Port ")")
        return true
    }

    static _ConnState(s) {                            ; 1 connected, -1 failed, 0 pending
        w := Buffer(16, 0), e := Buffer(16, 0), tv := Buffer(8, 0)
        NumPut("uint", 1, w, 0), NumPut("ptr", s, w, 8)
        NumPut("uint", 1, e, 0), NumPut("ptr", s, e, 8)
        if (DllCall("ws2_32\select", "int", 0, "ptr", 0, "ptr", w, "ptr", e, "ptr", tv, "int") <= 0)
            return 0
        if NumGet(e, 0, "uint")
            return -1
        return NumGet(w, 0, "uint") ? 1 : 0
    }

    static _SendRaw(text) {
        if (this.s = -1)
            return false
        n := StrPut(text, "UTF-8") - 1
        b := Buffer(n + 1, 0)
        StrPut(text, b, "UTF-8")
        return DllCall("ws2_32\send", "ptr", this.s, "ptr", b, "int", n, "int", 0, "int") = n
    }

    static _ReadUntil(ms) {
        out := "", deadline := A_TickCount + ms
        while (A_TickCount < deadline && this.s != -1) {
            out .= this._Drain(false)
            if (InStr(out, "OK`r`n") || InStr(out, "KO"))
                break
            Sleep(15)
        }
        return out
    }

    static _Drain(logKo := true) {
        if (this.s = -1)
            return ""
        buf := Buffer(4096), out := ""
        loop {
            r := DllCall("ws2_32\recv", "ptr", this.s, "ptr", buf, "int", 4096, "int", 0, "int")
            if (r > 0) {
                out .= StrGet(buf, r, "UTF-8")
                continue
            }
            if (r = 0 || DllCall("ws2_32\WSAGetLastError", "int") != 10035)   ; 10035 = WSAEWOULDBLOCK
                this.Close()
            break
        }
        if (logKo && InStr(out, "KO"))
            Logger.Warn("Emulator console: " Trim(out, " `r`n"))
        return out
    }
}