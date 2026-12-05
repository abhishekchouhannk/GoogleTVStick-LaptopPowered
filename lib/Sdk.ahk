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

    ; adb/any console command with output + timeout (the process is killed on timeout, never orphaned)
    static RunCapture(cmdLine, timeoutMs := 15000) => Proc.Capture(cmdLine, timeoutMs)

    ; Start the adb server from the host (outside the emulator's job) before launching the emulator
    static AdbStartServer() => Proc.RunWait('"' this.AdbExe '" start-server', 20000)

    static AdbKillServer() {
        Proc.RunWait('"' this.AdbExe '" kill-server', 8000)
        Logger.Info("adb server stopped")
    }
}