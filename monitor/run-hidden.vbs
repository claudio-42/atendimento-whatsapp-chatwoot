' Roda o monitor do WhatsApp sem abrir janela (usado pela Tarefa Agendada).
Dim fso, dir
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\whatsapp-watchdog.ps1""", 0, False
