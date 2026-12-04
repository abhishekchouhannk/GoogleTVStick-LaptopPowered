#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent

#Include %A_ScriptDir%\lib\Win32.ahk
#Include %A_ScriptDir%\lib\Logger.ahk
#Include %A_ScriptDir%\lib\Config.ahk
#Include %A_ScriptDir%\lib\Sdk.ahk
#Include %A_ScriptDir%\lib\Monitors.ahk
#Include %A_ScriptDir%\lib\Loader.ahk
#Include %A_ScriptDir%\lib\Audio.ahk
#Include %A_ScriptDir%\lib\Emulator.ahk
#Include %A_ScriptDir%\lib\Guard.ahk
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
if Config.Bool("General", "AutoStart", true)
    SetTimer(() => App.Start(), -50)