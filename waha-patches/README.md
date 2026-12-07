# Patch no WAHA: linhas vazias no fim das mensagens

**Problema:** o Chatwoot envia o texto do atendente com quebras de linha no final (ex.: `"ola\n\n\n"`).
O template do WAHA remove só uma delas, então o cliente recebia no WhatsApp uma mensagem de 2 linhas com a segunda vazia.

**Solução:** no arquivo `dist/apps/chatwoot/messages/to/whatsapp/markdown.js` do WAHA, a função
`MarkdownToWhatsApp` ganhou um `.trim()` no final da cadeia de `.replace(...)`:

```js
    .replace(/^[-+*] (.*)/gm, '* $1')
    // PATCH: remove linhas vazias/espacos no inicio e fim
    .trim());
```

O arquivo alterado é montado por cima do original (volume read-only no `compose.override.yaml`).
O código do WAHA não é reproduzido aqui; ao atualizar o WAHA, copie o `markdown.js` da versão nova e reaplique o `.trim()`.
