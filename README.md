# Central de atendimento por WhatsApp (Chatwoot + WAHA + Slack)

Este é um projeto real. Eu montei e configurei essa central para a empresa onde trabalho, e ela está em uso no dia a dia. A empresa autorizou a publicação desde que não fosse identificada, então "Atlas Office" é um nome fictício, e domínios, nomes de pessoas, números e credenciais foram trocados ou removidos. O código é o mesmo que está em produção.

Não é um template pronto para baixar e usar. É o registro de uma implementação feita sob medida.

## O que precisava resolver

A empresa atende gerentes e colaboradores por um número de WhatsApp. Eu precisava que:

- várias pessoas atendessem pelo mesmo número, cada uma com sua conta;
- a conversa já chegasse separada por setor (Financeiro ou TI);
- depois que alguém assumisse uma conversa, os colegas não pudessem ver nem pegar essa conversa;
- as fotos de notas fiscais enviadas pelos gerentes chegassem fácil ao Slack;
- o sistema ficasse no ar o tempo todo e avisasse quando algo caísse.

## Onde e como roda

Tudo roda em Docker, num servidor da própria empresa que eu preparei para isso. São sete serviços no mesmo `docker compose`:

- **Chatwoot** (painel de atendimento) e o **worker** dele (Sidekiq);
- **PostgreSQL** e **Redis**, usados pelo Chatwoot;
- **WAHA**, que conecta o número de WhatsApp ao Chatwoot;
- **cloudflared**, o túnel da Cloudflare que publica o sistema num domínio com HTTPS;
- **slack-bridge**, um serviço em Node.js que escrevi para mandar arquivos ao Slack.

O servidor liga o Docker junto com o Windows, não entra em suspensão e faz login sozinho. Se faltar energia, quando a máquina volta todo o sistema sobe de novo sem ninguém mexer.

Nada aqui é fork das imagens oficiais. As mudanças entram como arquivos montados por volume (`compose.override.yaml`), o que mantém as atualizações simples.

```mermaid
flowchart LR
    Gerentes([WhatsApp]) <--> WAHA
    subgraph Servidor da empresa - Docker
        WAHA[WAHA] <-->|webhooks| CW[Chatwoot + worker]
        CW --- PG[(PostgreSQL)]
        CW --- R[(Redis)]
        CW -->|webhook assinado| SB[slack-bridge]
        CF[cloudflared]
        MON[Monitor do WhatsApp]
    end
    Atendentes([Atendentes no navegador]) -->|HTTPS| CF
    CF --> CW
    CF -->|/slack-bridge/| SB
    SB --> Slack([Slack])
    MON -.->|verifica a cada 5 min| WAHA
```

## Segurança

Segurança foi prioridade desde o começo, porque o sistema guarda conversas internas e dados de clientes.

- **Nenhuma porta aberta para a internet.** O acesso externo passa só pelo túnel da Cloudflare. O Chatwoot e o WAHA escutam apenas em `127.0.0.1`, e banco e Redis ficam só na rede interna do Docker.
- **HTTPS obrigatório.** Quem acessa por `http://` é redirecionado.
- **Cadastro público desligado.** Só entra quem um administrador criou.
- **Privacidade entre atendentes.** Cada um vê apenas as conversas sem dono e as suas. Só o dono atual ou um administrador transfere uma conversa. Detalhes abaixo.
- **Só mensagens diretas.** Status, grupos, canais e listas de transmissão do WhatsApp são ignorados.
- **Segredos fora do código.** Senhas e chaves ficam num `.env` que não vai para o repositório.
- **Painel do Slack protegido.** Ele só funciona com a sessão do Chatwoot de quem está logado, exige um cabeçalho próprio contra CSRF e só envia arquivos de conversas que aquela pessoa já pode ver.
- **Webhooks assinados.** O Chatwoot assina cada aviso para a ponte do Slack com HMAC-SHA256 e carimbo de tempo. Aviso sem assinatura válida é recusado.
- **Proteção contra SSRF mantida.** Na atualização para o Chatwoot 4.17, liberei só o host do WAHA em vez de desligar a proteção inteira.

## Monitoramento e backups

- **Aviso quando o WhatsApp cai.** Uma tarefa agendada roda a cada 5 minutos. Se a sessão do WhatsApp parar, ela reinicia. Se o WAHA não responder, sobe o container de novo. Se for preciso escanear o QR code, mostra um alerta na tela do servidor, repete a cada hora enquanto o problema continuar e avisa quando volta.
- **Backup automático todo dia.** Às 22h uma tarefa agendada salva o banco (`pg_dump`, conferido com `pg_restore --list`), os anexos das conversas, a sessão do WhatsApp e toda a configuração. Guarda os últimos 14 dias e mostra um aviso na tela se falhar. Testei a restauração num banco temporário e os números bateram com o de produção. O passo a passo para restaurar está em [`backup/RESTAURAR.md`](backup/RESTAURAR.md).
- **Backup antes de qualquer mudança.** Antes de cada atualização, faço um backup completo e guardo a versão anterior da imagem e da configuração. Se algo der errado, dá para voltar em minutos.

## O que eu desenvolvi

### Privacidade e atribuição de conversas
[`chatwoot-patches/visibilidade.rb`](chatwoot-patches/visibilidade.rb)

O Chatwoot gratuito deixa qualquer atendente ver e pegar qualquer conversa. A regra que a empresa queria existe só no plano pago, então escrevi um initializer Rails que estende as classes do Chatwoot com `Module#prepend`, sem alterar o código original.

A regra em si é simples. O trabalho foi achar todos os lugares por onde uma conversa podia vazar:

| Onde | Classe estendida |
|---|---|
| Lista, contadores, filtros e conversas do contato | `Conversations::PermissionFilterService` |
| Filtro "participando", que montava a consulta do zero | `ConversationFinder` |
| Abrir a conversa e tudo dentro dela | `ConversationPolicy#show?` |
| Busca de conversas e mensagens | `SearchService` |
| Ações em massa | `BulkActionsJob` |
| Atualização em tempo real (WebSocket) | `ActionCableListener` |
| Notificações com prévia da mensagem | `NotificationBuilder` |

Como só quem enxerga a conversa consegue agir nela, a regra de transferência veio junto. Testei com 23 casos automatizados, rodados dentro de uma transação desfeita no final, e com chamadas reais à API usando contas de agente e de administrador.

### Ponte Chatwoot para Slack
[`slack-bridge/`](slack-bridge/server.js)

Os gerentes mandam fotos e PDFs de notas fiscais pelo WhatsApp, e isso precisa ir para o Slack. Escrevi um serviço em Node.js, sem nenhuma dependência npm, que aparece como uma aba dentro da conversa no Chatwoot. O atendente marca os arquivos, escolhe um canal ou uma pessoa e envia. Contatos marcados como automáticos têm tudo enviado sozinho para o destino escolhido.

- usa a sessão do Chatwoot para saber quem está logado e busca os anexos com as credenciais dessa pessoa, então a regra de privacidade vale aqui também;
- usa a API atual de upload do Slack, em lotes de 10 arquivos;
- renomeia `no-filename.jpeg` para algo como `Contato_2026-12-07_14h32_123.jpeg`;
- marca o que já foi enviado para ninguém mandar duas vezes.

### Atualização do Chatwoot 4.12 para 4.17
[`chatwoot-patches/waha_rede_interna.rb`](chatwoot-patches/waha_rede_interna.rb)

Antes de atualizar, comparei entre as duas versões cada classe que eu estendo e revisei as rotas novas, para garantir que a privacidade continuava fechada. Depois da atualização, as mensagens chegavam mas as respostas não saíam: a 4.17 passou a bloquear chamadas para a rede interna, onde o WAHA está. Em vez de desligar essa proteção, liberei só o WAHA e testei que o banco e os outros serviços continuam bloqueados.

### Outros ajustes
- **Linha em branco no fim das mensagens.** O Chatwoot envia `texto\n\n\n` e o WAHA removia só uma quebra. Corrigi com uma linha no WAHA ([detalhes](waha-patches/README.md)).
- **Loop de mensagens.** O menu automático respondia à conversa interna de integração do WAHA, que respondia de volta, e foram cerca de 195 mensagens até o Chatwoot frear. Resolvi com uma condição pelo atributo do contato ([automações](docs/automacoes.md)).
- **Fotos e figurinhas enormes na 4.17.** Fiz um middleware Rack que carrega um CSS próprio em todas as páginas, com tamanhos parecidos com os do WhatsApp Web ([estilo.rb](chatwoot-patches/estilo.rb), [custom.css](chatwoot-patches/custom.css)).
- **Menu de setores, horário de atendimento e nome do atendente em negrito** em cada resposta enviada ao WhatsApp.

## Estrutura

```
compose.yaml            serviços base
compose.override.yaml   patches montados, túnel e slack-bridge
.env.example            variáveis necessárias, sem valores reais
chatwoot-patches/       initializers Rails e CSS
slack-bridge/           serviço Node.js e painel em HTML/JS puro
monitor/                monitor do WhatsApp (PowerShell + VBScript)
backup/                 backup diário e guia de restauração
waha-patches/           descrição do ajuste no WAHA
cloudflared/            exemplo de configuração do túnel
docs/                   automações do Chatwoot
```

## Como rodar

1. Copie `.env.example` para `.env` e preencha.
2. Prepare o banco na primeira vez: `docker compose run --rm chatwoot bundle exec rails db:chatwoot_prepare`.
3. Suba tudo com `docker compose up -d`, crie a conta no Chatwoot e conecte o WhatsApp pelo painel do WAHA.
4. Crie o túnel com `cloudflared tunnel create` e use `cloudflared/config.example.yml` como base.
5. Crie um app no Slack com os escopos `channels:read groups:read channels:join chat:write files:write users:read im:write`, coloque o token no `.env`, cadastre no Chatwoot o Dashboard App `https://SEU_DOMINIO/slack-bridge/` e um webhook da conta para `https://SEU_DOMINIO/slack-bridge/hook/chatwoot` (evento `message_created`) com o mesmo segredo de `SLACK_BRIDGE_WEBHOOK_SECRET`.
6. Agende `monitor/run-hidden.vbs` para rodar a cada 5 minutos e `backup/run-hidden.vbs` uma vez por dia.

Os patches foram escritos e testados no Chatwoot 4.17.0. Em outra versão, revise as classes estendidas antes.

## Tecnologias

Docker Compose, Chatwoot (Ruby on Rails, Sidekiq), WAHA, PostgreSQL, Redis, Cloudflare Tunnel, Node.js, Slack Web API, PowerShell.
