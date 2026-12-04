; lib\Win32.ahk - thin Win32 wrappers (raw HWNDs: work across processes and for hidden windows)
class W32 {
    static HWND_TOPMOST => -1
    static HWND_NOTOPMOST => -2

    static DpiAware() => DllCall("SetThreadDpiAwarenessContext", "ptr", -4, "ptr")  ; PER_MONITOR_AWARE_V2
    static IsWindow(h) => h && DllCall("IsWindow", "ptr", h)
    static IsVisible(h) => DllCall("IsWindowVisible", "ptr", h)
    static IsIconic(h) => DllCall("IsIconic", "ptr", h)
    static IsZoomed(h) => DllCall("IsZoomed", "ptr", h)
    static Foreground() => DllCall("GetForegroundWindow", "ptr")
    static ShowWin(h, cmd) => DllCall("ShowWindow", "ptr", h, "int", cmd)
    static GetStyle(h) => DllCall("GetWindowLongPtrW", "ptr", h, "int", -16, "ptr")
    static SetStyle(h, v) => DllCall("SetWindowLongPtrW", "ptr", h, "int", -16, "ptr", v, "ptr")
    static GetExStyle(h) => DllCall("GetWindowLongPtrW", "ptr", h, "int", -20, "ptr")
    static SetExStyle(h, v) => DllCall("SetWindowLongPtrW", "ptr", h, "int", -20, "ptr", v, "ptr")
    static SetPos(h, after, x, y, w, hh, flags) => DllCall("SetWindowPos", "ptr", h, "ptr", after
        , "int", x, "int", y, "int", w, "int", hh, "uint", flags)
    static Post(h, msg, wp := 0, lp := 0) => DllCall("PostMessageW", "ptr", h, "uint", msg, "ptr", wp, "ptr", lp)
    static Root(h) => DllCall("GetAncestor", "ptr", h, "uint", 2, "ptr")   ; GA_ROOT
    static SetLayeredOpaque(h) => DllCall("SetLayeredWindowAttributes", "ptr", h, "uint", 0, "uchar", 255, "uint", 2)

    static Pid(h) {
        pid := 0
        DllCall("GetWindowThreadProcessId", "ptr", h, "uint*", &pid)
        return pid
    }
    static ClassName(h) {
        buf := Buffer(512, 0)
        DllCall("GetClassNameW", "ptr", h, "ptr", buf, "int", 256)
        return StrGet(buf, "UTF-16")
    }
    static Title(h) {
        len := DllCall("GetWindowTextLengthW", "ptr", h)
        buf := Buffer((len + 1) * 2, 0)
        DllCall("GetWindowTextW", "ptr", h, "ptr", buf, "int", len + 1)
        return StrGet(buf, "UTF-16")
    }
    static Rect(h) {
        rc := Buffer(16, 0)
        DllCall("GetWindowRect", "ptr", h, "ptr", rc)
        return {L: NumGet(rc, 0, "int"), T: NumGet(rc, 4, "int"), R: NumGet(rc, 8, "int"), B: NumGet(rc, 12, "int")}
    }
    ; Visible bounds (excludes Win10/11 invisible resize borders)
    static FrameRect(h) {
        rc := Buffer(16, 0)
        if DllCall("dwmapi\DwmGetWindowAttribute", "ptr", h, "uint", 9, "ptr", rc, "uint", 16) != 0
            return this.Rect(h)
        return {L: NumGet(rc, 0, "int"), T: NumGet(rc, 4, "int"), R: NumGet(rc, 8, "int"), B: NumGet(rc, 12, "int")}
    }
    static IsCloaked(h) {
        c := 0
        DllCall("dwmapi\DwmGetWindowAttribute", "ptr", h, "uint", 14, "uint*", &c, "uint", 4)
        return c != 0
    }
    static Overlap(a, b) {
        return {W: Max(0, Min(a.R, b.R) - Max(a.L, b.L)), H: Max(0, Min(a.B, b.B) - Max(a.T, b.T))}
    }
    static NoRoundCorners(h) {
        pref := 1   ; DWMWCP_DONOTROUND
        DllCall("dwmapi\DwmSetWindowAttribute", "ptr", h, "uint", 33, "int*", &pref, "uint", 4)
    }
}