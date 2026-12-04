class Sdk {
    static Root := ""

    static Init() {
        root := Config.Get("Paths", "SdkRoot", "")
        for envName in ["ANDROID_SDK_ROOT", "ANDROID_HOME"]
            if (root = "")
                root := EnvGet(envName)
        if (root = "")
            root := EnvGet("LOCALAPPDATA") "\Android\Sdk"
        this.Root := RTrim(root, "\")
        for p in [this.EmulatorExe, this.AdbExe]
            if !FileExist(p)
                throw Error("Not found: " p "`nInstall it via Android Studio > SDK Manager, or set [Paths] SdkRoot.")
    }

    static EmulatorExe => this.Root "\emulator\emulator.exe"
    static AdbExe => this.Root "\platform-tools\adb.exe"

    static AvdHome {
        get {
            if ((p := EnvGet("ANDROID_AVD_HOME")) != "")
                return p
            if ((u := EnvGet("ANDROID_USER_HOME")) != "")
                return u "\avd"
            return EnvGet("USERPROFILE") "\.android\avd"
        }
    }
    static AvdDir(name) {
        ini := this.AvdHome "\" name ".ini"
        if FileExist(ini) && RegExMatch(FileRead(ini), "m)^path=([^\r\n]+)", &m)
            return Trim(m[1])
        return this.AvdHome "\" name ".avd"
    }

    ; Run a console command hidden (no flashing windows), with timeout, return its output.
    static RunCapture(cmdLine, timeoutMs := 15000) {
        tmp := A_Temp "\gtvhost_" A_TickCount "_" Random(1000, 9999) ".txt"
        Run(A_ComSpec ' /c "' cmdLine ' > "' tmp '" 2>&1"', , "Hide", &pid)
        if ProcessWaitClose(pid, timeoutMs / 1000)
            try ProcessClose(pid)
        out := ""
        try out := FileRead(tmp)
        try FileDelete(tmp)
        return Trim(out, " `t`r`n")
    }
}