# Automações do Chatwoot (menu de setores)

Configuradas em **Configurações → Automação** do Chatwoot. Todas filtram a caixa de entrada do WhatsApp.

| # | Evento | Condições | Ações |
|---|--------|-----------|-------|
| Menu | Mensagem criada | recebida · sem equipe · conteúdo ≠ `1` e ≠ `2` · contato tem `waha_whatsapp_chat_id` contendo `@` | envia o menu de setores |
| Opção 1 | Mensagem criada | recebida · conteúdo = `1` · sem equipe · contato com chat id | etiqueta `financeiro` · equipe Financeiro · mensagem de confirmação |
| Opção 2 | Mensagem criada | recebida · conteúdo = `2` · sem equipe · contato com chat id | etiqueta `ti-suporte` · equipe TI/Suporte · mensagem de confirmação |
| Reabrir | Conversa reaberta | — | remove equipe e atendente (conversa volta a ser "pública") |
| Resolver | Conversa resolvida | — | remove equipe e etiquetas de setor |

Menu enviado ao cliente:

```
Olá! Bem-vindo ao atendimento.

Com qual setor você deseja falar?

1 — Financeiro
2 — Tecnologia / Suporte

Responda somente com o número da opção desejada.
```

## Por que ficou assim

- **Uma regra só para o menu.** A primeira versão tinha uma regra "menu na conversa nova" e outra
  "resposta inválida". No Chatwoot as automações rodam de forma assíncrona (Sidekiq) e as duas disparavam
  na primeira mensagem, mandando o menu duas vezes. A regra única "sem setor e resposta diferente de 1/2"
  cobre os dois casos.
- **Condição `waha_whatsapp_chat_id contém "@"`.** O WAHA cria uma conversa interna de integração no Chatwoot.
  Sem essa condição, o menu respondia às mensagens de status do WAHA, o WAHA respondia de volta e formou-se
  um loop (~195 mensagens até o limite anti-spam do Chatwoot). Tentativas descartadas:
  condição por nome do contato (não permitida pela validação do Chatwoot), etiqueta `not_equal_to`
  (quebrava o menu para todas as conversas sem etiqueta) e atributo `not_equal_to` (o Chatwoot gerava SQL inválido).
- **Horário de atendimento** configurado na própria caixa de entrada (seg–sex, 8h–17h30), com mensagem de ausência.
