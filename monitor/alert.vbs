' Janela de aviso do monitor do WhatsApp (fica por cima das outras janelas ate alguem clicar).
' Uso: wscript alert.vbs "titulo" "mensagem" problema|ok
Dim title, body, kind, sh, answer
title = WScript.Arguments(0)
body  = WScript.Arguments(1)
kind  = WScript.Arguments(2)
Set sh = CreateObject("WScript.Shell")
If kind = "problema" Then
    ' 4 = Sim/Nao, 48 = exclamacao, 4096 = sempre por cima
    answer = MsgBox(body & vbCrLf & vbCrLf & "Abrir o painel do WAHA agora?", 4 + 48 + 4096, title)
    If answer = 6 Then sh.Run "http://localhost:3000/dashboard"
Else
    ' 0 = OK, 64 = informacao, 4096 = sempre por cima
    MsgBox body, 0 + 64 + 4096, title
End If
