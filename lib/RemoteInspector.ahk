; lib\RemoteInspector.ahk - "Inspect remote keys": live tokens, scan codes, one-click mapping.
class RemoteInspector {
    static Gui := ""
    static LV := ""
    static Act := ""
    static Info := ""
    static Rows := []

    static Show(*) {
        if !this.Gui
            this._Build()
        this.UpdateInfo()
        Remote.InspectorOpen := true
        this.Gui.Show("w940 h560")
    }

    static Add(ev) {
        if !this.Gui
            return
        this.Rows.InsertAt(1, ev)
        this.LV.Insert(1, , ev.Time, ev.Device, ev.Remote ? "REMOTE" : "other", ev.Token, ev.Details, ev.Mapped)
        if (this.Rows.Length > 300) {
            this.Rows.Pop()
            this.LV.Delete(301)
        }
        if ev.Remote
            this.UpdateInfo()
    }

    static UpdateInfo() {
        if this.Gui
            this.Info.Text := Remote.Status()
    }

    static _Build() {
        g := Gui("+AlwaysOnTop", "Google TV Host - Remote inspector")
        g.SetFont("s9", "Segoe UI")
        g.AddText("xm w920", "Press each remote button. REMOTE rows come from the device matched as your remote. "
            . "Other devices' keys are listed only while this window is open (for comparison). "
            . "Select a row, choose an action, click Assign - config.ini is updated and reloaded immediately.")
        this.Info := g.AddText("xm w920 r6 c1A4D8F", "")
        this.LV := g.AddListView("xm w920 r15 Grid -Multi", ["Time", "Device", "Source", "Token", "Details", "Mapped to"])
        for i, w in [90, 190, 65, 130, 210, 215]
            this.LV.ModifyCol(i, w)
        g.AddText("xm Section y+10", "Selected token  ->")
        this.Act := g.AddDropDownList("ys-3 w140", Remote.ActionOrder)
        g.AddButton("ys-4", "Assign to action").OnEvent("Click", (*) => RemoteInspector._Assign())
        g.AddButton("ys-4", "This device is my remote").OnEvent("Click", (*) => RemoteInspector._Learn())
        g.AddButton("ys-4", "Clear list").OnEvent("Click", (*) => RemoteInspector._Clear())
        g.AddText("xm Section y+14", "Send to Google TV:")
        for k in ["Home", "Back", "Select", "Up", "Down", "Left", "Right"]
            g.AddButton("ys-4", k).OnEvent("Click", ObjBindMethod(Remote, "Test", k))
        g.OnEvent("Close", (*) => (Remote.InspectorOpen := false))
        this.Gui := g
    }

    static _Selected() {
        row := this.LV.GetNext(0)
        return (row && row <= this.Rows.Length) ? this.Rows[row] : ""
    }

    static _Assign() {
        ev := this._Selected()
        if !IsObject(ev)
            return MsgBox("Select a row first.", "Remote inspector", "0x40000")
        if (this.Act.Text = "")
            return MsgBox("Choose an action first.", "Remote inspector", "0x40000")
        Remote.AssignToken(this.Act.Text, ev.Token)
        this.UpdateInfo()
        MsgBox(ev.Token "  ->  " this.Act.Text "`n(saved to [RemoteMap])", "Remote inspector", "0x40000 T3")
    }

    static _Learn() {
        ev := this._Selected()
        if !IsObject(ev)
            return MsgBox("Press a remote button, select its row, then click this.", "Remote inspector", "0x40000")
        if Remote.LearnDevice(ev.Path)
            this.UpdateInfo()
    }

    static _Clear() {
        this.LV.Delete()
        this.Rows := []
    }
}