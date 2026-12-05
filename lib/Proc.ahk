; lib\Proc.ahk - hidden process launch (no cmd.exe), job objects, process-tree cleanup

; A Windows Job Object. With kill-on-close, every process in it dies when the host's handle
; closes - including when AutoHotkey crashes or is killed from Task Manager.
class Job {
    h := 0

    __New(killOnClose := true) {
        this.h := DllCall("CreateJobObjectW", "ptr", 0, "ptr", 0, "ptr")
        if !this.h
            throw OSError(A_LastError, -1, "CreateJobObject")
        this.SetKillOnClose(killOnClose)
    }
    __Delete() {
        this.Close()
    }
    ; KILL_ON_JOB_CLOSE (0x2000) | BREAKAWAY_OK (0x800: helpers that explicitly ask may leave; they're reaped separately)
    SetKillOnClose(on) {
        if !this.h
            return false
        info := Buffer(144, 0)                                    ; JOBOBJECT_EXTENDED_LIMIT_INFORMATION (x64)
        NumPut("uint", (on ? 0x2000 : 0) | 0x800, info, 16)       ; BasicLimitInformation.LimitFlags
        return DllCall("SetInformationJobObject", "ptr", this.h, "int", 9, "ptr", info, "uint", 144)
    }
    AssignHandle(hProc) => this.h && DllCall("AssignProcessToJobObject", "ptr", this.h, "ptr", hProc)
    AssignPid(pid) {
        hp := DllCall("OpenProcess", "uint", 0x0101, "int", 0, "uint", pid, "ptr")    ; SET_QUOTA | TERMINATE
        if !hp
            return false
        ok := this.AssignHandle(hp)
        DllCall("CloseHandle", "ptr", hp)
        return ok
    }
    Contains(pid) {
        hp := DllCall("OpenProcess", "uint", 0x1000, "int", 0, "uint", pid, "ptr")    ; QUERY_LIMITED_INFORMATION
        if !hp
            return false
        r := 0
        DllCall("IsProcessInJob", "ptr", hp, "ptr", this.h, "int*", &r)
        DllCall("CloseHandle", "ptr", hp)
        return r != 0
    }
    ActiveCount() {
        if !this.h
            return 0
        buf := Buffer(48, 0)                                      ; JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
        if !DllCall("QueryInformationJobObject", "ptr", this.h, "int", 1, "ptr", buf, "uint", 48, "ptr", 0)
            return 0
        return NumGet(buf, 40, "uint")                            ; ActiveProcesses
    }
    Terminate() {
        if this.h
            DllCall("TerminateJobObject", "ptr", this.h, "uint", 1)
    }
    Close() {
        if this.h {
            DllCall("CloseHandle", "ptr", this.h)
            this.h := 0
        }
    }
}

class Proc {
    ; Starts a process with no console window. Optional: working dir, stdout/stderr -> file, job.
    ; With a job, the process starts suspended and joins the job before running a single instruction.
    static Spawn(cmdLine, dir := "", stdoutFile := "", job := "") {
        si := Buffer(104, 0)                                      ; STARTUPINFOW (x64)
        NumPut("uint", 104, si, 0)
        inherit := 0, hOut := 0, hNul := 0
        if (stdoutFile != "") {
            sa := Buffer(24, 0)                                   ; SECURITY_ATTRIBUTES, bInheritHandle = TRUE
            NumPut("uint", 24, sa, 0), NumPut("int", 1, sa, 16)
            hOut := DllCall("CreateFileW", "wstr", stdoutFile, "uint", 0x40000000, "uint", 3, "ptr", sa, "uint", 2, "uint", 0x80, "ptr", 0, "ptr")
            hNul := DllCall("CreateFileW", "wstr", "NUL", "uint", 0x80000000, "uint", 3, "ptr", sa, "uint", 3, "uint", 0, "ptr", 0, "ptr")
            if (hOut != -1 && hNul != -1) {
                NumPut("uint", 0x100, si, 60)                     ; STARTF_USESTDHANDLES
                NumPut("ptr", hNul, si, 80), NumPut("ptr", hOut, si, 88), NumPut("ptr", hOut, si, 96)
                inherit := 1
            }
        }
        pi := Buffer(24, 0)
        cl := Buffer(StrPut(cmdLine, "UTF-16") * 2, 0)
        StrPut(cmdLine, cl, "UTF-16")
        flags := 0x08000000 | (IsObject(job) ? 0x4 : 0)           ; CREATE_NO_WINDOW [| CREATE_SUSPENDED]
        ok := DllCall("CreateProcessW", "ptr", 0, "ptr", cl, "ptr", 0, "ptr", 0, "int", inherit
            , "uint", flags, "ptr", 0, "ptr", (dir = "" ? 0 : StrPtr(dir)), "ptr", si, "ptr", pi)
        err := A_LastError
        for h in [hOut, hNul]
            if (h && h != -1)
                DllCall("CloseHandle", "ptr", h)
        if !ok {
            Logger.Warn("CreateProcess failed (" err "): " cmdLine)
            return ""
        }
        hProc := NumGet(pi, 0, "ptr"), hThread := NumGet(pi, 8, "ptr"), pid := NumGet(pi, 16, "uint")
        if IsObject(job) {
            if !job.AssignHandle(hProc)
                Logger.Warn("Could not put pid " pid " into the job (" A_LastError ")")
            DllCall("ResumeThread", "ptr", hThread)
        }
        DllCall("CloseHandle", "ptr", hThread)
        return {Pid: pid, Handle: hProc}
    }

    ; Waits without freezing the script (mouse fence / hotkeys keep working).
    static Wait(hProc, timeoutMs) {
        deadline := A_TickCount + timeoutMs
        loop {
            if (DllCall("WaitForSingleObject", "ptr", hProc, "uint", 0, "uint") = 0)
                return true
            if (A_TickCount >= deadline)
                return false
            Sleep(10)
        }
    }

    ; Runs a console command, returns its output. On timeout the process itself is killed (no orphans).
    static Capture(cmdLine, timeoutMs := 15000) {
        tmp := A_Temp "\gtvhost_" A_TickCount "_" Random(1000, 9999) ".txt"
        p := this.Spawn(cmdLine, "", tmp)
        if !p
            return ""
        if !this.Wait(p.Handle, timeoutMs) {
            DllCall("TerminateProcess", "ptr", p.Handle, "uint", 1)
            Logger.Warn("Timed out, killed: " cmdLine)
        }
        DllCall("CloseHandle", "ptr", p.Handle)
        out := ""
        try out := FileRead(tmp)
        try FileDelete(tmp)
        return Trim(out, " `t`r`n")
    }

    ; Runs without capturing (no inherited handles - safe for commands that spawn daemons).
    static RunWait(cmdLine, timeoutMs := 15000) {
        p := this.Spawn(cmdLine)
        if !p
            return -1
        code := -1
        if this.Wait(p.Handle, timeoutMs) {
            c := 0
            DllCall("GetExitCodeProcess", "ptr", p.Handle, "uint*", &c)
            code := c
        } else {
            DllCall("TerminateProcess", "ptr", p.Handle, "uint", 1)
        }
        DllCall("CloseHandle", "ptr", p.Handle)
        return code
    }

    ; All processes -> Array of {Pid, Ppid, Name, Cmd}
    static Snapshot() {
        out := []
        try {
            for p in ComObjGet("winmgmts:\\.\root\cimv2").ExecQuery("SELECT ProcessId, ParentProcessId, Name, CommandLine FROM Win32_Process") {
                cmd := ""
                try cmd := String(p.CommandLine)
                out.Push({Pid: Integer(p.ProcessId), Ppid: Integer(p.ParentProcessId), Name: String(p.Name), Cmd: cmd})
            }
        }
        return out
    }

    static WithDescendants(roots, snap) {
        seen := Map(), order := [], queue := roots.Clone()
        while queue.Length {
            pid := queue.RemoveAt(1)
            if seen.Has(pid)
                continue
            seen[pid] := true
            order.Push(pid)
            for p in snap
                if (p.Ppid = pid && !seen.Has(p.Pid))
                    queue.Push(p.Pid)
        }
        return order
    }

    static HasAncestor(pid, snap, nameRe, depth := 8) {
        byPid := Map()
        for p in snap
            byPid[p.Pid] := p
        cur := pid
        Loop depth {
            if !byPid.Has(cur)
                return false
            par := byPid[cur].Ppid
            if (!byPid.Has(par) || par = cur)
                return false
            if RegExMatch(byPid[par].Name, nameRe)
                return true
            cur := par
        }
        return false
    }

    ; Kill deepest first
    static Kill(pids) {
        i := pids.Length
        while (i >= 1) {
            try ProcessClose(pids[i])
            i--
        }
    }
}