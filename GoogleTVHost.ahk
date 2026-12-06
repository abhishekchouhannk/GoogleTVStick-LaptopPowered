#Requires AutoHotkey v2.0 64-bit
#SingleInstance Force
Persistent

#Include %A_ScriptDir%\lib\Win32.ahk
#Include %A_ScriptDir%\lib\Logger.ahk
#Include %A_ScriptDir%\lib\Config.ahk
#Include %A_ScriptDir%\lib\Proc.ahk
#Include %A_ScriptDir%\lib\Sdk.ahk
#Include %A_ScriptDir%\lib\Monitors.ahk
#Include %A_ScriptDir%\lib\Loader.ahk
#Include %A_ScriptDir%\lib\Audio.ahk
#Include %A_ScriptDir%\lib\AudioRouting.ahk
#Include %A_ScriptDir%\lib\TvVolume.ahk
#Include %A_ScriptDir%\lib\EmuConsole.ahk
#Include %A_ScriptDir%\lib\Emulator.ahk
#Include %A_ScriptDir%\lib\Isolation.ahk
#Include %A_ScriptDir%\lib\Remote.ahk
#Include %A_ScriptDir%\lib\Bridge.ahk
#Include %A_ScriptDir%\lib\RemoteInspector.ahk
#Include %A_ScriptDir%\lib\App.ahk

W32.DpiAware()
Logger.Init()
try {
    Sdk.Init()
    Emulator.Init()
} catch as e {
    Logger.Error(e.Message)
    MsgBox("Google TV Host can't start:`n`n" e.Message, "Google TV Host", "Iconx")
    ExitApp(1)
}
App.Init()
if (App.Mode = "tv" && Config.Bool("General", "AutoStart", true))
    SetTimer(() => App.Request("start"), -50)