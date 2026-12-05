; lib\EmuConsole.ahk - minimal telnet client for the emulator console (127.0.0.1:<port>).
; Used for sub-millisecond key injection that needs no window focus.
class EmuConsole {
    static _sock := -1
    static _ok := false
    static _wsa := false

    static Port => Emulator.Port

    static Connect() {
        this.Close()
        if !this._wsa {
            wsa := Buffer(408, 0)
            if DllCall("ws2_32\WSAStartup", "ushort", 0x202, "ptr", wsa) != 0
                return false
            this._wsa := true
        }
        s := DllCall("ws2_32\socket", "int", 2, "int", 1, "int", 6, "ptr")
        if (s = -1 || s = 0)
            return false
        tmo := Buffer(4, 0), NumPut("uint", 3000, tmo)
        DllCall("ws2_32\setsockopt", "ptr", s, "int", 0xFFFF, "int", 0x1006, "ptr", tmo, "int", 4)   ; SO_RCVTIMEO
        sa := Buffer(16, 0)
        NumPut("ushort", 2, sa, 0)
        NumPut("ushort", DllCall("ws2_32\htons", "ushort", this.Port, "ushort"), sa, 2)
        NumPut("uint", 0x0100007F, sa, 4)                                                        ; 127.0.0.1
        if DllCall("ws2_32\connect", "ptr", s, "ptr", sa, "int", 16) != 0 {
            DllCall("ws2_32\closesocket", "ptr", s)
            Logger.Warn("Console: connect to 127.0.0.1:" this.Port " failed")
            return false
        }
        this._sock := s
        banner := this._ReadReply()
        if InStr(banner, "Authentication required") {
            tok := this._Token()
            if (tok = "") {
                Logger.Warn("Console: .emulator_console_auth_token not found")
                this.Close()
                return false
            }
            this._Write("auth " tok "`n")
            if !RegExMatch(this._ReadReply(), "m)^OK") {
                Logger.Warn("Console: authentication rejected")
                this.Close()
                return false
            }
        }
        nb := Buffer(4, 0), NumPut("uint", 1, nb)
        DllCall("ws2_32\ioctlsocket", "ptr", s, "uint", 0x8004667E, "ptr", nb)                   ; FIONBIO
        this._ok := true
        Logger.Info("Console: connected on port " this.Port)
        return true
    }

    static Send(cmd) {
        if (!this._ok && !this.Connect())
            return false
        this._Drain()
        if !this._Write(cmd "`n") {
            this.Close()
            if (!this.Connect() || !this._Write(cmd "`n"))
                return false
        }
        return true
    }

    static Close() {
        if (this._sock != -1) {
            DllCall("ws2_32\closesocket", "ptr", this._sock)
            this._sock := -1
        }
        this._ok := false
    }

    static _Write(s) {
        n := StrPut(s, "UTF-8")
        buf := Buffer(n, 0)
        StrPut(s, buf, "UTF-8")
        sent := DllCall("ws2_32\send", "ptr", this._sock, "ptr", buf, "int", n - 1, "int", 0, "int")
        return (sent = n - 1)
    }
    static _ReadReply() {
        out := "", buf := Buffer(4096, 0)
        Loop 20 {
            n := DllCall("ws2_32\recv", "ptr", this._sock, "ptr", buf, "int", 4096, "int", 0, "int")
            if (n <= 0)
                break
            out .= StrGet(buf, n, "UTF-8")
            if RegExMatch(out, "m)^(OK|KO)\b")
                break
        }
        return out
    }
    static _Drain() {
        buf := Buffer(4096, 0)
        Loop 8 {
            if (DllCall("ws2_32\recv", "ptr", this._sock, "ptr", buf, "int", 4096, "int", 0, "int") <= 0)
                break
        }
    }
    static _Token() {
        for dir in [EnvGet("ANDROID_EMULATOR_HOME"), EnvGet("USERPROFILE"), EnvGet("ANDROID_USER_HOME")] {
            if (dir = "")
                continue
            f := RTrim(dir, "\") "\.emulator_console_auth_token"
            if FileExist(f)
                return Trim(FileRead(f), " `t`r`n")
        }
        return ""
    }
}