; Finds monitors by their EDID friendly name (e.g. "LG TV RVU") - stable across
; reboots, unlike "Display 2" numbering.
class Monitors {
    static List() {
        W32.DpiAware()
        names := this._WmiFriendlyNames()
        primary := MonitorGetPrimary()
        out := []
        Loop MonitorGetCount() {
            MonitorGet(A_Index, &l, &t, &r, &b)
            dev := MonitorGetName(A_Index)               ; \\.\DISPLAYn
            info := this._DeviceInfo(dev)
            name := ""
            if ((key := this._InstanceKey(info.Id)) != "") {
                for inst, fname in names {
                    if InStr(inst, key) {
                        name := fname
                        break
                    }
                }
            }
            if (name = "")
                name := info.Desc
            out.Push({Index: A_Index, Device: dev, Name: name, HwId: info.Id
                , Left: l, Top: t, Right: r, Bottom: b, Width: r - l, Height: b - t
                , Primary: (A_Index = primary)})
        }
        return out
    }

    static FindTv() {
        list := this.List()
        idx := Config.Int("Display", "TvMonitorIndex", 0)
        if (idx >= 1 && idx <= list.Length)
            return list[idx]
        match := Trim(Config.Get("Display", "TvMatch", ""))
        if (match != "")
            for m in list
                if InStr(m.Name, match) || InStr(m.HwId, match) || (m.Device = match)
                    return m
        return ""
    }

    static Describe() {
        s := ""
        for m in this.List()
            s .= Format("#{1}  {2}{3}`n     {4}  {5}x{6} at ({7},{8})`n     {9}`n"
                , m.Index, m.Name, m.Primary ? "  [primary]" : "", m.Device
                , m.Width, m.Height, m.Left, m.Top, m.HwId)
        return s
    }

    ; --- internals ---
    static _DeviceInfo(adapterDevice) {
        dd := Buffer(840, 0)                    ; DISPLAY_DEVICEW
        best := {Id: "", Desc: ""}
        i := 0
        Loop {
            NumPut("UInt", 840, dd, 0)
            if !DllCall("EnumDisplayDevicesW", "str", adapterDevice, "uint", i, "ptr", dd, "uint", 1) ; EDD_GET_DEVICE_INTERFACE_NAME
                break
            flags := NumGet(dd, 324, "UInt")
            cur := {Id: StrGet(dd.Ptr + 328, 128, "UTF-16"), Desc: StrGet(dd.Ptr + 68, 128, "UTF-16")}
            if (best.Id = "" || (flags & 0x1))
                best := cur
            if (flags & 0x1)                    ; DISPLAY_DEVICE_ACTIVE
                break
            i++
        }
        return best
    }
    ; "\\?\DISPLAY#GSM5B09#5&abc&0&UID4352#{guid}"  ->  "gsm5b09\5&abc&0&uid4352"
    static _InstanceKey(id) {
        p := StrSplit(id, "#")
        return (p.Length >= 3) ? StrLower(p[2] "\" p[3]) : ""
    }
    static _WmiFriendlyNames() {
        names := Map()
        try {
            wmi := ComObjGet("winmgmts:{impersonationLevel=impersonate}!\\.\root\wmi")
            for mon in wmi.ExecQuery("SELECT InstanceName, UserFriendlyName FROM WmiMonitorID") {
                n := ""
                try {
                    for ch in mon.UserFriendlyName
                        if ch
                            n .= Chr(ch)
                }
                names[StrLower(mon.InstanceName)] := n
            }
        }
        return names
    }
}