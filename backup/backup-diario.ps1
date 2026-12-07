# Backup diario do atendimento (Chatwoot + WAHA)
# Roda todo dia pela Tarefa Agendada "Backup diario" (via backup\run-hidden.vbs).
#
# Gera em backups\diario\AAAA-MM-DD_HHmm\:
#   chatwoot-db.dump        banco do Chatwoot (pg_dump formato custom, comprimido) - validado com pg_restore --list
#   chatwoot-storage.tar.gz fotos, PDFs e demais anexos das conversas
#   waha-sessions.tar.gz    sessao do WhatsApp (evita ter que escanear o QR code de novo)
#   config.zip              .env, compose, tunel, patches, slack-bridge, monitor e icones (CONTEM SENHAS)
#   manifesto.txt           tamanhos e versoes
# Mantem os ultimos $KeepDays dias. Se falhar, mostra um aviso na tela.
# Como restaurar: backup\RESTAURAR.md
param([int]$KeepDays = 14)

$ErrorActionPreference = 'Stop'
$Root    = Split-Path -Parent $PSScriptRoot
$Project = 'atendimento-whatsapp'
$Base    = Join-Path $Root 'backups\diario'
$Stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
$Dest    = Join-Path $Base $Stamp
$LogFile = Join-Path $Base 'backup.log'
New-Item -ItemType Directory -Force $Dest | Out-Null

function Write-Log([string]$m) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Output $line
}

function Invoke-Docker {
    # Roda o docker e falha se o codigo de saida nao for 0 (sem misturar stderr no PowerShell 5.1).
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & docker @args 2>&1 | ForEach-Object { "$_" }
    $ErrorActionPreference = $prev
    if ($LASTEXITCODE -ne 0) { throw "docker $($args -join ' ') falhou: $($out -join ' ')" }
    return $out
}

function Save-Volume([string]$volume, [string]$file) {
    Invoke-Docker run --rm -v "${Project}_${volume}:/data:ro" -v "${Dest}:/backup" node:22-alpine `
        tar czf "/backup/$file" -C /data . | Out-Null
    Invoke-Docker run --rm -v "${Dest}:/backup:ro" node:22-alpine tar tzf "/backup/$file" | Out-Null  # le de volta para validar
}

try {
    Write-Log "Inicio do backup -> $Dest"

    # 1) Banco do Chatwoot
    Invoke-Docker compose --project-directory $Root exec -T chatwoot-db sh -c 'pg_dump -U chatwoot -d chatwoot -Fc -f /tmp/backup.dump' | Out-Null
    Invoke-Docker compose --project-directory $Root exec -T chatwoot-db sh -c 'pg_restore --list /tmp/backup.dump > /dev/null' | Out-Null
    Invoke-Docker compose --project-directory $Root cp chatwoot-db:/tmp/backup.dump (Join-Path $Dest 'chatwoot-db.dump') | Out-Null
    Invoke-Docker compose --project-directory $Root exec -T chatwoot-db rm -f /tmp/backup.dump | Out-Null
    $dbSize = (Get-Item (Join-Path $Dest 'chatwoot-db.dump')).Length
    if ($dbSize -lt 10KB) { throw "dump do banco pequeno demais ($dbSize bytes)" }
    Write-Log "Banco OK ($([math]::Round($dbSize/1KB)) KB, validado com pg_restore)"

    # 2) Anexos e sessao do WhatsApp
    Save-Volume 'chatwoot_storage' 'chatwoot-storage.tar.gz'
    Write-Log 'Anexos OK'
    Save-Volume 'waha_sessions' 'waha-sessions.tar.gz'
    Write-Log 'Sessao do WhatsApp OK'

    # 3) Configuracao (inclui segredos)
    $items = @('.env', 'compose.yaml', 'compose.override.yaml', 'cloudflared', 'chatwoot-patches', 'waha-patches',
               'slack-bridge', 'branding', 'backup') + @(Get-ChildItem (Join-Path $Root 'monitor') -Include *.ps1, *.vbs -Recurse | ForEach-Object { 'monitor\' + $_.Name })
    $paths = $items | ForEach-Object { Join-Path $Root $_ } | Where-Object { Test-Path $_ }
    Compress-Archive -Path $paths -DestinationPath (Join-Path $Dest 'config.zip') -CompressionLevel Optimal
    Write-Log 'Configuracao OK'

    # 4) Manifesto
    $versions = Invoke-Docker compose --project-directory $Root ps --format '{{.Service}}  {{.Image}}'
    $files = Get-ChildItem $Dest -File | ForEach-Object { '{0,12:N0}  {1}' -f $_.Length, $_.Name }
    @("Backup $Stamp", '', 'Arquivos:') + $files + @('', 'Imagens em uso:') + $versions |
        Set-Content (Join-Path $Dest 'manifesto.txt') -Encoding UTF8

    # 5) Limpeza dos antigos
    $old = Get-ChildItem $Base -Directory | Where-Object { $_.CreationTime -lt (Get-Date).AddDays(-$KeepDays) }
    foreach ($o in $old) { Remove-Item -Recurse -Force $o.FullName; Write-Log "Removido backup antigo $($o.Name)" }

    $total = (Get-ChildItem $Dest -File | Measure-Object Length -Sum).Sum
    Write-Log "Backup concluido ($([math]::Round($total/1MB, 1)) MB)"
    Set-Content (Join-Path $Base 'ultimo-ok.txt') $Stamp -Encoding UTF8
} catch {
    Write-Log "ERRO: $($_.Exception.Message)"
    $alert = Join-Path $Root 'monitor\alert.vbs'
    $msg = ("O backup diario do atendimento falhou: " + $_.Exception.Message + " (veja backups\diario\backup.log)") -replace '"', "'"
    Start-Process wscript.exe -ArgumentList @("`"$alert`"", '"Backup do atendimento falhou"', "`"$msg`"", 'ok')
    exit 1
}
