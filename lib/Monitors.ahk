; Finds the TV by name, never the laptop panel ("Internal Display").
class Monitors {
    static Override := ""            ; "\\.\DISPLAYn" picked from the tray (session only)

    static List() {
        W32.DpiAware()
        names := this._WmiFriendlyNames()
        dc := this._DisplayConfig()
        primary := MonitorGetPrimary()
        out := [], anyInternal := false
        Loop MonitorGetCount() {
            MonitorGet(A_Index, &l, &t, &r, &b)
            dev := MonitorGetName(A_Index)
            info := this._DeviceInfo(dev)
            d := dc.Has(dev) ? dc[dev] : ""
            name := IsObject(d) ? d.Friendly : ""
            if (name = "" && (key := this._InstanceKey(info.Id)) != "") {
                for inst, fname in names {
                    if InStr(inst, key) {
                        name := fname
                        break
                    }
                }
            }
            internal := (IsObject(d) && d.Internal) || RegExMatch(name, "i)internal")
            if internal
                name := "Internal Display", anyInternal := true
            if (name = "")
                name := info.Desc
            out.Push({Index: A_Index, Device: dev, Name: name, HwId: info.Id, Internal: internal
                , Left: l, Top: t, Right: r, Bottom: b, Width: r - l, Height: b - t
                , Primary: (A_Index = primary)})
        }
        ; Safety net: if the panel couldn't be identified, treat the primary display as the laptop.
        if (!anyInternal)
            for m in out
                if m.Primary
                    m.Internal := true
        return out
    }

    ; Displays Google TV may use: never the laptop panel, and nothing at all if only one display exists.
    static Candidates(list := "") {
        list := IsObject(list) ? list : this.List()
        out := []
        if (list.Length < 2)
            return out
        for m in list
            if !m.Internal
                out.Push(m)
        return out
    }

    static FindTv() {
        cands := this.Candidates()
        if (this.Override != "")
            for m in cands
                if (m.Device = this.Override)
                    return m
        idx := Config.Int("Display", "TvMonitorIndex", 0)
        if (idx >= 1)
            for m in cands
                if (m.Index = idx)
                    return m
        match := Trim(Config.Get("Display", "TvMatch", ""))
        if (match != "")
            for m in cands
                if InStr(m.Name, match) || InStr(m.HwId, match) || (m.Device = match)
                    return m
        return ""
    }

    static Describe() {
        s := ""
        for m in this.List()
            s .= Format("#{1}  {2}{3}{4}`n     {5}  {6}x{7} at ({8},{9})`n     {10}`n"
                , m.Index, m.Name, m.Primary ? "  [primary]" : "", m.Internal ? "  [laptop - never used]" : ""
                , m.Device, m.Width, m.Height, m.Left, m.Top, m.HwId)
        return s
    }

    ; --- internals ---
    ; QueryDisplayConfig: GDI name -> {Friendly, Tech, Internal}. Internal = laptop panel (eDP/UDI/internal).
    static _DisplayConfig() {
        res := Map()
        np := 0, nm := 0
        if DllCall("GetDisplayConfigBufferSizes", "uint", 2, "uint*", &np, "uint*", &nm) != 0
            return res
        paths := Buffer(72 * Max(np, 1), 0), modes := Buffer(64 * Max(nm, 1), 0)
        if DllCall("QueryDisplayConfig", "uint", 2, "uint*", &np, "ptr", paths, "uint*", &nm, "ptr", modes, "ptr", 0) != 0
            return res
        Loop np {
            p := (A_Index - 1) * 72
            src := Buffer(84, 0)                                     ; DISPLAYCONFIG_SOURCE_DEVICE_NAME
            NumPut("int", 1, src, 0), NumPut("uint", 84, src, 4)
            NumPut("int64", NumGet(paths, p, "int64"), src, 8)
            NumPut("uint", NumGet(paths, p + 8, "uint"), src, 16)
            if DllCall("DisplayConfigGetDeviceInfo", "ptr", src) != 0
                continue
            gdi := StrGet(src.Ptr + 20, 32, "UTF-16")
            tgt := Buffer(420, 0)                                    ; DISPLAYCONFIG_TARGET_DEVICE_NAME
            NumPut("int", 2, tgt, 0), NumPut("uint", 420, tgt, 4)
            NumPut("int64", NumGet(paths, p + 20, "int64"), tgt, 8)
            NumPut("uint", NumGet(paths, p + 28, "uint"), tgt, 16)
            friendly := "", tech := NumGet(paths, p + 36, "uint")
            if (DllCall("DisplayConfigGetDeviceInfo", "ptr", tgt) = 0) {
                friendly := StrGet(tgt.Ptr + 36, 64, "UTF-16")
                tech := NumGet(tgt, 24, "uint")
            }
            internal := (tech = 0x80000000 || tech = 11 || tech = 13)   ; INTERNAL / DP_EMBEDDED / UDI_EMBEDDED
            res[gdi] := {Friendly: friendly, Tech: tech, Internal: internal}
        }
        return res
    }
    static _DeviceInfo(adapterDevice) {
        dd := Buffer(840, 0)
        best := {Id: "", Desc: ""}
        i := 0
        Loop {
            NumPut("UInt", 840, dd, 0)
            if !DllCall("EnumDisplayDevicesW", "str", adapterDevice, "uint", i, "ptr", dd, "uint", 1)
                break
            flags := NumGet(dd, 324, "UInt")
            cur := {Id: StrGet(dd.Ptr + 328, 128, "UTF-16"), Desc: StrGet(dd.Ptr + 68, 128, "UTF-16")}
            if (best.Id = "" || (flags & 0x1))
                best := cur
            if (flags & 0x1)
                break
            i++
        }
        return best
    }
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