# Monitor do WhatsApp (WAHA)
# Roda a cada 5 minutos pela Tarefa Agendada "Monitor WhatsApp".
# - Se a sessao estiver STOPPED/FAILED, tenta reiniciar.
# - Se continuar fora do ar (ex.: precisa escanear QR), mostra um aviso na tela.
# - Avisa de novo a cada 60 min enquanto o problema continuar, e avisa quando voltar.
# Log: monitor\watchdog.log    Estado: monitor\state.json
param([switch]$TestAlert)

$ErrorActionPreference = 'Stop'
$Root      = Split-Path -Parent $PSScriptRoot
$Dir       = $PSScriptRoot
$LogFile   = Join-Path $Dir 'watchdog.log'
$StateFile = Join-Path $Dir 'state.json'
$Session   = 'default'
$Base      = 'http://localhost:3000'
$Dashboard = 'http://localhost:3000/dashboard'
$RepeatAlertMinutes = 60

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    $lines = @(Get-Content $LogFile -Encoding UTF8)
    if ($lines.Count -gt 2000) { $lines[-1000..-1] | Set-Content $LogFile -Encoding UTF8 }
}

function Show-Alert([string]$title, [string]$body, [switch]$Sticky) {
    # Abre uma janela de aviso (alert.vbs) separada, para o monitor nao ficar esperando o clique.
    try {
        $kind = 'ok'
        if ($Sticky) { $kind = 'problema' }
        $t = $title -replace '"', "'"
        $b = $body -replace '"', "'"
        $vbs = Join-Path $Dir 'alert.vbs'
        Start-Process -FilePath 'wscript.exe' -ArgumentList @("`"$vbs`"", "`"$t`"", "`"$b`"", $kind) | Out-Null
    } catch {
        Write-Log "Falha ao mostrar aviso na tela: $($_.Exception.Message)"
    }
}

function Get-ApiKey {
    $line = Select-String -Path (Join-Path $Root '.env') -Pattern '^WAHA_API_KEY=' | Select-Object -First 1
    if (-not $line) { throw 'WAHA_API_KEY nao encontrado no .env' }
    return ($line.Line -split '=', 2)[1].Trim().Trim('"')
}

function Get-SessionStatus($headers) {
    try {
        return (Invoke-RestMethod -Uri "$Base/api/sessions/$Session" -Headers $headers -TimeoutSec 15).status
    } catch {
        return 'WAHA_UNREACHABLE'
    }
}

function Load-State {
    if (Test-Path $StateFile) {
        try { return Get-Content $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
    }
    return [pscustomobject]@{ status = 'UNKNOWN'; problemSince = $null; lastAlert = $null; alerted = $false }
}

function Save-State($s) { $s | ConvertTo-Json | Set-Content $StateFile -Encoding UTF8 }

if ($TestAlert) {
    Show-Alert 'Teste do monitor do WhatsApp' 'Se voce esta vendo isto, os avisos estao funcionando. (Este e so um teste: o WhatsApp esta OK.)' -Sticky
    Write-Log 'Aviso de teste enviado.'
    exit 0
}

try {
    $headers = @{ 'X-Api-Key' = (Get-ApiKey) }
    $status = Get-SessionStatus $headers

    # WAHA fora do ar: tenta subir o container
    if ($status -eq 'WAHA_UNREACHABLE') {
        Write-Log 'WAHA nao responde. Tentando iniciar o container...'
        try {
            & docker compose --project-directory $Root up -d waha *> $null
            Start-Sleep -Seconds 30
            $status = Get-SessionStatus $headers
        } catch {
            Write-Log "Falha ao chamar o Docker: $($_.Exception.Message)"
        }
    }

    # Sessao parada ou com falha: tenta reiniciar
    if ($status -in @('STOPPED', 'FAILED')) {
        Write-Log "Sessao '$Session' em $status. Reiniciando..."
        try {
            Invoke-RestMethod -Method Post -Uri "$Base/api/sessions/$Session/restart" -Headers $headers -TimeoutSec 30 | Out-Null
            for ($i = 0; $i -lt 8; $i++) {
                Start-Sleep -Seconds 4
                $status = Get-SessionStatus $headers
                if ($status -in @('WORKING', 'SCAN_QR_CODE', 'FAILED')) { break }
            }
            Write-Log "Depois de reiniciar: $status"
        } catch {
            Write-Log "Falha ao reiniciar: $($_.Exception.Message)"
        }
    }

    $state = Load-State
    $now = Get-Date

    if ($status -eq 'WORKING') {
        if ($state.alerted) {
            Show-Alert 'WhatsApp reconectado' 'O WhatsApp do atendimento voltou a funcionar.'
            Write-Log 'Voltou a funcionar (WORKING). Aviso de reconexao enviado.'
        } elseif ($state.status -ne 'WORKING') {
            Write-Log 'OK (WORKING).'
        }
        Save-State ([pscustomobject]@{ status = 'WORKING'; problemSince = $null; lastAlert = $null; alerted = $false })
        exit 0
    }

    # Ainda com problema: STARTING e normal por poucos segundos, so avisa se persistir
    if (-not $state.problemSince -or $state.status -eq 'WORKING' -or $state.status -eq 'UNKNOWN') {
        $state.problemSince = $now.ToString('o')
    }
    $problemMinutes = ($now - [datetime]$state.problemSince).TotalMinutes
    if ($status -eq 'STARTING' -and $problemMinutes -lt 10) {
        Write-Log 'Sessao iniciando (STARTING), aguardando a proxima verificacao.'
        $state.status = $status; Save-State $state; exit 0
    }

    $msg = switch ($status) {
        'SCAN_QR_CODE'     { 'O WhatsApp foi desconectado e precisa escanear o QR code de novo. Abra o painel do WAHA e escaneie com o celular da empresa.' }
        'WAHA_UNREACHABLE' { 'O WAHA nao esta respondendo. Verifique se o Docker Desktop esta aberto.' }
        default            { "A sessao do WhatsApp esta em '$status' e nao voltou sozinha. Abra o painel do WAHA para verificar." }
    }

    $needAlert = (-not $state.alerted) -or (-not $state.lastAlert) -or (($now - [datetime]$state.lastAlert).TotalMinutes -ge $RepeatAlertMinutes)
    if ($needAlert) {
        Show-Alert 'WhatsApp do atendimento fora do ar' $msg -Sticky
        Write-Log "PROBLEMA ($status). Aviso enviado."
        $state.lastAlert = $now.ToString('o'); $state.alerted = $true
    } else {
        Write-Log "Ainda com problema ($status). Proximo aviso em ate $RepeatAlertMinutes min."
    }
    $state.status = $status
    Save-State $state
} catch {
    Write-Log "ERRO no monitor: $($_.Exception.Message)"
    exit 1
}
