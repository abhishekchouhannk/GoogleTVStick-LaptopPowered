; lib\Monitors.ahk - monitors via the DisplayConfig API: EDID friendly names + "is this the built-in panel?"
class Monitors {
    ; LVDS, DisplayPort embedded, UDI embedded, INTERNAL
    static INTERNAL_TECH := Map(6, 1, 11, 1, 13, 1, 2147483648, 1)

    static List() {
        W32.DpiAware()
        info := this._DisplayConfig()
        primary := MonitorGetPrimary()
        out := []
        Loop MonitorGetCount() {
            MonitorGet(A_Index, &l, &t, &r, &b)
            dev := MonitorGetName(A_Index)
            d := info.Has(dev) ? info[dev] : {Name: "", Path: "", Tech: -1, Internal: false}
            name := d.Name
            if (name = "")
                name := d.Internal ? "Internal Display" : "Display " A_Index
            out.Push({Index: A_Index, Device: dev, Name: name, HwId: d.Path, Internal: d.Internal, Tech: d.Tech
                , Left: l, Top: t, Right: r, Bottom: b, Width: r - l, Height: b - t, Primary: (A_Index = primary)})
        }
        return out
    }

    static Externals() {
        out := []
        for m in this.List()
            if !m.Internal
                out.Push(m)
        return out
    }

    ; Never returns the built-in panel.
    static FindTv() {
        list := this.List()
        override := Trim(Config.Get("Display", "TvOverride", ""))
        if (override != "")
            for m in list
                if (!m.Internal && (m.HwId = override || m.Device = override))
                    return m
        idx := Config.Int("Display", "TvMonitorIndex", 0)
        if (idx >= 1 && idx <= list.Length && !list[idx].Internal)
            return list[idx]
        match := Trim(Config.Get("Display", "TvMatch", ""))
        if (match != "")
            for m in list
                if (!m.Internal && (InStr(m.Name, match) || InStr(m.HwId, match) || m.Device = match))
                    return m
        return ""
    }

    static Describe() {
        s := ""
        for m in this.List()
            s .= Format("#{1}  {2}{3}{4}`n     {5}  {6}x{7} at ({8},{9})`n     {10}`n"
                , m.Index, m.Name, m.Internal ? "  [INTERNAL - never used for the TV]" : "", m.Primary ? "  [primary]" : ""
                , m.Device, m.Width, m.Height, m.Left, m.Top, m.HwId)
        return s
    }

    ; --- internals: QueryDisplayConfig -> Map "\\.\DISPLAYn" -> {Name, Path, Tech, Internal}
    static _DisplayConfig() {
        out := Map()
        nPaths := 0, nModes := 0
        if DllCall("GetDisplayConfigBufferSizes", "uint", 2, "uint*", &nPaths, "uint*", &nModes) != 0 || !nPaths
            return out
        paths := Buffer(nPaths * 72, 0), modes := Buffer(Max(1, nModes) * 64, 0)
        if DllCall("QueryDisplayConfig", "uint", 2, "uint*", &nPaths, "ptr", paths, "uint*", &nModes, "ptr", modes, "ptr", 0) != 0
            return out
        Loop nPaths {
            off := (A_Index - 1) * 72
            src := Buffer(84, 0)                                  ; DISPLAYCONFIG_SOURCE_DEVICE_NAME
            NumPut("uint", 1, src, 0), NumPut("uint", 84, src, 4)
            NumPut("int64", NumGet(paths, off, "int64"), src, 8)  ; source adapterId
            NumPut("uint", NumGet(paths, off + 8, "uint"), src, 16)
            if DllCall("DisplayConfigGetDeviceInfo", "ptr", src) != 0
                continue
            gdi := StrGet(src.Ptr + 20, 32, "UTF-16")
            tgt := Buffer(420, 0)                                 ; DISPLAYCONFIG_TARGET_DEVICE_NAME
            NumPut("uint", 2, tgt, 0), NumPut("uint", 420, tgt, 4)
            NumPut("int64", NumGet(paths, off + 20, "int64"), tgt, 8)   ; target adapterId
            NumPut("uint", NumGet(paths, off + 28, "uint"), tgt, 16)    ; target id
            name := "", path := "", tech := NumGet(paths, off + 36, "uint")
            if DllCall("DisplayConfigGetDeviceInfo", "ptr", tgt) = 0 {
                tech := NumGet(tgt, 24, "uint")
                name := StrGet(tgt.Ptr + 36, 64, "UTF-16")
                path := StrGet(tgt.Ptr + 164, 128, "UTF-16")
            }
            out[gdi] := {Name: name, Path: path, Tech: tech, Internal: this.INTERNAL_TECH.Has(tech)}
        }
        return out
    }
}