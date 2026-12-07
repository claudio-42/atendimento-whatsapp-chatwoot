# Como restaurar um backup

Os backups ficam em `backups\diario\AAAA-MM-DD_HHmm\` (um por dia, últimos 14 dias).
O log fica em `backups\diario\backup.log` e a data do último backup bom em `backups\diario\ultimo-ok.txt`.

Cada pasta tem:

| Arquivo | O que é |
|---|---|
| `chatwoot-db.dump` | banco do Chatwoot (conversas, contatos, usuários, automações) |
| `chatwoot-storage.tar.gz` | fotos, PDFs e anexos das conversas |
| `waha-sessions.tar.gz` | sessão do WhatsApp (evita escanear o QR code de novo) |
| `config.zip` | `.env`, compose, túnel, patches, slack-bridge, monitor e ícones. **Tem senhas: não compartilhe.** |
| `manifesto.txt` | tamanhos e versões das imagens usadas |

Rode os comandos no PowerShell, dentro da pasta `atendimento-whatsapp`.
Troque `PASTA` pelo nome da pasta do backup, por exemplo `2026-12-07_2200`.

## 1. Só o banco (ex.: alguém apagou coisas no Chatwoot)

```powershell
$b = "backups\diario\PASTA"
docker compose stop chatwoot chatwoot-worker
docker compose cp "$b\chatwoot-db.dump" chatwoot-db:/tmp/restore.dump
docker compose exec -T chatwoot-db dropdb -U chatwoot chatwoot
docker compose exec -T chatwoot-db createdb -U chatwoot chatwoot
docker compose exec -T chatwoot-db pg_restore -U chatwoot -d chatwoot --no-owner /tmp/restore.dump
docker compose up -d chatwoot chatwoot-worker
```

## 2. Anexos e sessão do WhatsApp

```powershell
$b = (Resolve-Path "backups\diario\PASTA").Path
docker compose stop chatwoot chatwoot-worker waha
docker run --rm -v atendimento-whatsapp_chatwoot_storage:/data -v "${b}:/b:ro" node:22-alpine sh -c "rm -rf /data/* && tar xzf /b/chatwoot-storage.tar.gz -C /data"
docker run --rm -v atendimento-whatsapp_waha_sessions:/data -v "${b}:/b:ro" node:22-alpine sh -c "rm -rf /data/* && tar xzf /b/waha-sessions.tar.gz -C /data"
docker compose up -d
```

## 3. Servidor novo (o PC quebrou)

1. Instale o Docker Desktop.
2. Crie a pasta `atendimento-whatsapp` e extraia o `config.zip` dentro dela.
3. Baixe as imagens listadas no `manifesto.txt` e ajuste as linhas `image:` do `compose.override.yaml`, se precisar.
4. Suba só o banco: `docker compose up -d chatwoot-db redis`.
5. Faça os passos 1 e 2 acima.
6. Suba tudo com `docker compose up -d`. O túnel da Cloudflare volta com o mesmo domínio, porque as credenciais estão no `config.zip`.
7. Recrie as tarefas agendadas do monitor (`monitor\run-hidden.vbs`, a cada 5 minutos) e do backup (`backup\run-hidden.vbs`, todo dia às 22h).

## Importante

Os backups ficam no mesmo disco do servidor. Eles protegem contra erro humano e problema no sistema,
mas **não contra perda do PC ou do disco**. Copie de tempos em tempos uma pasta de backup para outro lugar
(HD externo, pendrive ou nuvem da empresa).
