' scoopx.vbs - windowless entry point for scoopx.bat
'
' scoopx is a batch file, so cmd.exe (and the powershell.exe it starts) always
' own a console - and cmd.exe launched without one has a window allocated
' before any scoopx code runs, which is the flash. wscript.exe, by contrast, is
' a GUI-subsystem program with no console of its own, and WScript.Shell.Run
' with window style 0 has cmd.exe create its console with SW_HIDE from the
' start, so nothing is ever drawn.
'
' This wrapper is for starting a program from Explorer, Win+R or a shortcut.
' It is not a replacement for scoopx.bat: nothing it starts can write to a
' console, so output-only subcommands (help, listbin, binpath, cache list)
' still want the .bat, and a package that would ask which bin to run would ask
' into a hidden console and hang - name the bin explicitly.
'
' Usage: scoopx.vbs <bin|package> [args...]
' See docs/scoopx.md 3.7.

Option Explicit

Dim shell, fso, scriptDir, batPath, cmdExe, cmdLine, i, rc, q
q = Chr(34)

' Nothing to run: a hidden console would print help nobody can see.
If WScript.Arguments.Count = 0 Then
    MsgBox "scoopx: nothing to run." & vbCrLf & vbCrLf & _
           "Usage: scoopx.vbs <bin|package> [args...]" & vbCrLf & _
           "       e.g.  scoopx.vbs mpv", vbInformation, "scoopx"
    WScript.Quit 1
End If

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
batPath = fso.BuildPath(scriptDir, "scoopx.bat")
If Not fso.FileExists(batPath) Then
    MsgBox "scoopx.bat was not found next to scoopx.vbs:" & vbCrLf & batPath, _
           vbExclamation, "scoopx"
    WScript.Quit 2
End If

cmdExe = shell.ExpandEnvironmentStrings("%COMSPEC%")
If cmdExe = "%COMSPEC%" Then cmdExe = "cmd.exe"

' cmd /c "" <bat> " <args> "  - cmd strips the first and last quote of the /c
' string and is left with a quoted program name plus quoted arguments.
cmdLine = q & cmdExe & q & " /c " & q & q & batPath & q
For i = 0 To WScript.Arguments.Count - 1
    cmdLine = cmdLine & " " & QuoteArg(WScript.Arguments(i))
Next
cmdLine = cmdLine & q

' 0 = hidden window; True = wait, so the hidden console lives exactly as long
' as scoopx needs it (install, resolve, launch) and the exit code comes back.
rc = shell.Run(cmdLine, 0, True)
WScript.Quit rc

Function QuoteArg(value)
    QuoteArg = q & Replace(value, q, q & q) & q
End Function
