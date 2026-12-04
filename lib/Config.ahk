class Config {
    static Path := A_ScriptDir "\config.ini"

    static Get(section, key, default := "") => IniRead(this.Path, section, key, default)
    static Set(section, key, value) => IniWrite(value, this.Path, section, key)
    static Int(section, key, default := 0) {
        v := Trim(this.Get(section, key, default))
        return IsInteger(v) ? Integer(v) : default
    }
    static Bool(section, key, default := false) {
        v := StrLower(Trim(this.Get(section, key, default ? "1" : "0")))
        return (v = "1" || v = "true" || v = "yes" || v = "on")
    }
}