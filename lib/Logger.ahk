class Logger {
    static Dir := A_ScriptDir "\logs"
    static File := A_ScriptDir "\logs\host.log"

    static Init() {
        DirCreate(this.Dir)
        if FileExist(this.File) && FileGetSize(this.File) > 1048576
            try FileMove(this.File, this.File ".old", true)
        this.Info("==== Google TV Host starting (AHK " A_AhkVersion ") ====")
    }
    static Write(level, msg) {
        line := FormatTime(, "yyyy-MM-dd HH:mm:ss") " [" level "] " msg "`n"
        try FileAppend(line, this.File, "UTF-8")
        OutputDebug(line)
    }
    static Info(msg) => this.Write("INFO ", msg)
    static Warn(msg) => this.Write("WARN ", msg)
    static Error(msg) => this.Write("ERROR", msg)
}