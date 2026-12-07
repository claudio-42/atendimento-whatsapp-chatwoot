'use strict';
// Ponte Chatwoot -> Slack
// - Painel dentro do Chatwoot (Dashboard App) para enviar fotos/PDFs/arquivos da conversa ao Slack.
// - Envio automatico para contatos marcados (ex.: gerentes), via webhook assinado do Chatwoot.
// Sem dependencias externas (Node 22). Dados em ./data/state.json.

const http = require('http');
const https = require('https');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const PORT = 8080;
const BASE = '/slack-bridge';
const PUBLIC_HOST = process.env.PUBLIC_HOST || 'atendimento.example.com';
const CW_HOST = process.env.CHATWOOT_INTERNAL_HOST || 'chatwoot';
const CW_PORT = Number(process.env.CHATWOOT_INTERNAL_PORT || 3000);
const ACCOUNT_ID = Number(process.env.CHATWOOT_ACCOUNT_ID || 2);
const SLACK_TOKEN = process.env.SLACK_BOT_TOKEN || '';
const WEBHOOK_SECRET = process.env.SLACK_BRIDGE_WEBHOOK_SECRET || '';
const DATA_DIR = path.join(__dirname, 'data');
const STATE_FILE = path.join(DATA_DIR, 'state.json');
const MAX_FILE_BYTES = 200 * 1024 * 1024;

const log = (...a) => console.log(new Date().toISOString(), ...a);

// ---------------------------------------------------------------- estado
let state = { auto: {}, sent: {} };
try { state = Object.assign(state, JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'))); } catch (_) { /* novo */ }
function saveState() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const tmp = STATE_FILE + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(state, null, 2));
  fs.renameSync(tmp, STATE_FILE);
}
function recordSent(attId, entry) {
  const k = String(attId);
  state.sent[k] = state.sent[k] || [];
  state.sent[k].push(entry);
}

// ---------------------------------------------------------------- Chatwoot (rede interna)
function cwRequest(method, reqPath, { headers = {}, body = null, maxBytes = 20 * 1024 * 1024 } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: CW_HOST, port: CW_PORT, method, path: reqPath,
      headers: { Host: PUBLIC_HOST, 'X-Forwarded-Proto': 'https', Accept: 'application/json', ...headers },
      timeout: 60000,
    }, (res) => {
      const chunks = []; let size = 0;
      res.on('data', (c) => { size += c.length; if (size > maxBytes) { req.destroy(new Error('arquivo grande demais')); return; } chunks.push(c); });
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
    });
    req.on('timeout', () => req.destroy(new Error('timeout Chatwoot')));
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

async function cwJson(reqPath, headers) {
  const r = await cwRequest('GET', reqPath, { headers });
  if (r.status !== 200) { const e = new Error('chatwoot ' + r.status); e.status = r.status; throw e; }
  return JSON.parse(r.body.toString('utf8'));
}

// Baixa um anexo pelo endereco publico, mas pela rede interna (segue redirecionamentos do ActiveStorage).
async function downloadAttachment(dataUrl) {
  let u = new URL(dataUrl);
  if (u.host !== PUBLIC_HOST) throw new Error('endereco de anexo inesperado');
  for (let i = 0; i < 6; i++) {
    const r = await cwRequest('GET', u.pathname + u.search, { headers: { Accept: '*/*' }, maxBytes: MAX_FILE_BYTES });
    if ([301, 302, 303, 307, 308].includes(r.status) && r.headers.location) {
      u = new URL(r.headers.location, 'https://' + PUBLIC_HOST);
      if (u.host !== PUBLIC_HOST) throw new Error('redirecionamento inesperado');
      continue;
    }
    if (r.status !== 200) throw new Error('falha ao baixar anexo (' + r.status + ')');
    return { buffer: r.body, contentType: r.headers['content-type'] || 'application/octet-stream' };
  }
  throw new Error('redirecionamentos demais');
}

// ---------------------------------------------------------------- login (sessao do Chatwoot)
const authCache = new Map();
function parseCookies(h) {
  const out = {};
  (h || '').split(';').forEach((p) => { const i = p.indexOf('='); if (i > 0) out[p.slice(0, i).trim()] = p.slice(i + 1).trim(); });
  return out;
}
async function authUser(req) {
  const raw = parseCookies(req.headers.cookie)['cw_d_session_info'];
  if (!raw) return null;
  let info; try { info = JSON.parse(decodeURIComponent(raw)); } catch (_) { return null; }
  const headers = { 'access-token': info['access-token'], client: info.client, uid: info.uid, 'token-type': 'Bearer' };
  if (!headers['access-token'] || !headers.client || !headers.uid) return null;
  const key = crypto.createHash('sha256').update(headers['access-token'] + '|' + headers.client + '|' + headers.uid).digest('hex');
  const hit = authCache.get(key);
  if (hit && hit.exp > Date.now()) return hit.user;
  const r = await cwRequest('GET', '/api/v1/profile', { headers });
  if (r.status !== 200) return null;
  const p = JSON.parse(r.body.toString('utf8'));
  const acc = (p.accounts || []).find((a) => Number(a.id) === ACCOUNT_ID);
  if (!acc) return null;
  const user = { id: p.id, name: p.available_name || p.name, role: acc.role, headers };
  authCache.set(key, { user, exp: Date.now() + 60000 });
  return user;
}

// Usa as credenciais do proprio atendente: se ele nao pode ver a conversa, o Chatwoot recusa.
async function loadConversation(user, convId) {
  const id = Number(convId);
  if (!Number.isInteger(id) || id <= 0) { const e = new Error('conversa invalida'); e.status = 400; throw e; }
  const base = `/api/v1/accounts/${ACCOUNT_ID}/conversations/${id}`;
  const conv = await cwJson(base, user.headers);
  const attachments = [];
  for (let page = 1; page <= 10; page++) {
    const r = await cwJson(`${base}/attachments?page=${page}`, user.headers);
    const list = r.payload || [];
    attachments.push(...list);
    if (list.length < 100) break;
  }
  const sender = (conv.meta && conv.meta.sender) || {};
  return { id, contact: { id: sender.id, name: sender.name || 'Contato' }, attachments };
}

// ---------------------------------------------------------------- Slack
function slackCall(method, params = {}) {
  if (!SLACK_TOKEN) return Promise.reject(new Error('Slack ainda nao configurado (falta o token)'));
  const body = new URLSearchParams();
  Object.entries(params).forEach(([k, v]) => { if (v !== undefined && v !== null) body.append(k, typeof v === 'string' ? v : JSON.stringify(v)); });
  return fetch('https://slack.com/api/' + method, {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + SLACK_TOKEN, 'Content-Type': 'application/x-www-form-urlencoded' },
    body,
  }).then((r) => r.json()).then((j) => {
    if (!j.ok) { const e = new Error('Slack ' + method + ': ' + j.error); e.slack = j.error; throw e; }
    return j;
  });
}

let destCache = null;
async function getDestinations(force) {
  if (!force && destCache && destCache.exp > Date.now()) return destCache.data;
  const channels = []; let cursor;
  do {
    const r = await slackCall('conversations.list', { types: 'public_channel,private_channel', exclude_archived: 'true', limit: '200', cursor });
    r.channels.forEach((c) => channels.push({ id: c.id, name: c.name, private: !!c.is_private, member: !!c.is_member }));
    cursor = r.response_metadata && r.response_metadata.next_cursor;
  } while (cursor);
  const users = []; cursor = undefined;
  do {
    const r = await slackCall('users.list', { limit: '200', cursor });
    r.members.filter((m) => !m.deleted && !m.is_bot && m.id !== 'USLACKBOT' && !m.is_app_user)
      .forEach((m) => users.push({ id: m.id, name: (m.profile && (m.profile.real_name || m.profile.display_name)) || m.name }));
    cursor = r.response_metadata && r.response_metadata.next_cursor;
  } while (cursor);
  channels.sort((a, b) => a.name.localeCompare(b.name));
  users.sort((a, b) => a.name.localeCompare(b.name, 'pt'));
  destCache = { exp: Date.now() + 10 * 60000, data: { channels, users } };
  return destCache.data;
}

// Valida o destino contra a lista real do Slack e devolve o id do canal onde postar.
async function resolveDestination(dest) {
  if (!dest || !dest.id || !['channel', 'user'].includes(dest.type)) throw new Error('destino invalido');
  const d = await getDestinations(false);
  if (dest.type === 'user') {
    const u = d.users.find((x) => x.id === dest.id);
    if (!u) throw new Error('pessoa nao encontrada no Slack');
    const r = await slackCall('conversations.open', { users: u.id });
    return { channelId: r.channel.id, label: '@' + u.name, type: 'user', id: u.id };
  }
  const c = d.channels.find((x) => x.id === dest.id);
  if (!c) throw new Error('canal nao encontrado no Slack');
  if (!c.member) {
    if (c.private) throw new Error(`canal privado #${c.name}: convide o app Chatwoot Bridge no canal`);
    await slackCall('conversations.join', { channel: c.id });
    c.member = true;
  }
  return { channelId: c.id, label: '#' + c.name, type: 'channel', id: c.id };
}

function fileNameFor(att, contactName) {
  let name = '';
  try { name = decodeURIComponent(new URL(att.data_url).pathname.split('/').pop() || ''); } catch (_) { /* */ }
  if (!name || name.startsWith('no-filename')) {
    const ext = (name.split('.').pop() || att.extension || 'bin').toLowerCase();
    const when = new Date((att.created_at ? Number(att.created_at) * 1000 : Date.now()));
    const stamp = when.toISOString().slice(0, 16).replace('T', '_').replace(':', 'h');
    const who = String(contactName || 'contato').normalize('NFD').replace(/[̀-ͯ]/g, '').replace(/[^\w-]+/g, '_').slice(0, 40);
    name = `${who}_${stamp}_${att.id}.${ext}`;
  }
  return name;
}

async function uploadToSlack(channelId, items, comment) {
  const results = [];
  for (let i = 0; i < items.length; i += 10) {
    const chunk = items.slice(i, i + 10);
    const uploaded = [];
    for (const it of chunk) {
      try {
        const { buffer } = await downloadAttachment(it.att.data_url);
        const up = await slackCall('files.getUploadURLExternal', { filename: it.name, length: String(buffer.length) });
        const put = await fetch(up.upload_url, { method: 'POST', body: buffer });
        if (!put.ok) throw new Error('upload ' + put.status);
        uploaded.push({ id: up.file_id, title: it.name, att: it.att });
      } catch (e) {
        results.push({ id: it.att.id, ok: false, error: e.message });
      }
    }
    if (uploaded.length) {
      try {
        await slackCall('files.completeUploadExternal', {
          files: uploaded.map((u) => ({ id: u.id, title: u.title })),
          channel_id: channelId,
          initial_comment: i === 0 ? comment : undefined,
        });
        uploaded.forEach((u) => results.push({ id: u.att.id, ok: true }));
      } catch (e) {
        uploaded.forEach((u) => results.push({ id: u.att.id, ok: false, error: e.message }));
      }
    }
  }
  return results;
}

// ---------------------------------------------------------------- envio automatico (webhook)
function verifySignature(req, raw) {
  if (!WEBHOOK_SECRET) return false;
  const sig = String(req.headers['x-chatwoot-signature'] || '');
  const ts = String(req.headers['x-chatwoot-timestamp'] || '');
  if (!sig.startsWith('sha256=') || !/^\d+$/.test(ts)) return false;
  if (Math.abs(Date.now() / 1000 - Number(ts)) > 300) return false;
  const expected = crypto.createHmac('sha256', WEBHOOK_SECRET).update(ts + '.' + raw).digest('hex');
  const a = Buffer.from(sig.slice(7), 'utf8'); const b = Buffer.from(expected, 'utf8');
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

async function handleAutoWebhook(payload) {
  if (payload.event !== 'message_created' || payload.message_type !== 'incoming') return;
  if (payload.account && Number(payload.account.id) !== ACCOUNT_ID) return;
  const atts = payload.attachments || [];
  const contactId = payload.sender && payload.sender.id;
  if (!atts.length || !contactId) return;
  const rule = state.auto[String(contactId)];
  if (!rule) return;
  const pending = atts.filter((a) => !(state.sent[String(a.id)] || []).some((s) => s.auto && s.destId === rule.destination.id));
  if (!pending.length) return;
  const contactName = (payload.sender && payload.sender.name) || rule.contactName;
  const dest = await resolveDestination(rule.destination);
  const createdSec = typeof payload.created_at === 'number' ? payload.created_at : (Date.parse(payload.created_at) / 1000 || undefined);
  const items = pending.map((a) => { const att = { ...a, created_at: createdSec }; return { att, name: fileNameFor(att, contactName) }; });
  const results = await uploadToSlack(dest.channelId, items, `📎 Recebido de *${contactName}* (WhatsApp) — envio automático do Chatwoot`);
  const at = new Date().toISOString();
  results.filter((r) => r.ok).forEach((r) => recordSent(r.id, { dest: dest.label, destId: dest.id, by: 'automático', at, auto: true }));
  saveState();
  log('auto', contactName, '->', dest.label, results);
}

// ---------------------------------------------------------------- HTTP
function send(res, status, obj, extra = {}) {
  const body = typeof obj === 'string' ? obj : JSON.stringify(obj);
  res.writeHead(status, {
    'Content-Type': typeof obj === 'string' ? 'text/plain; charset=utf-8' : 'application/json; charset=utf-8',
    'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff', ...extra,
  });
  res.end(body);
}
function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = []; let size = 0;
    req.on('data', (c) => { size += c.length; if (size > limit) { reject(new Error('corpo grande demais')); req.destroy(); return; } chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

const INDEX = path.join(__dirname, 'public', 'index.html');

async function route(req, res) {
  const url = new URL(req.url, 'http://x');
  const p = url.pathname;

  if (p === BASE + '/health') return send(res, 200, { ok: true, slack: !!SLACK_TOKEN, webhook: !!WEBHOOK_SECRET });

  if (req.method === 'GET' && (p === BASE + '/' || p === BASE + '/index.html')) {
    res.writeHead(200, {
      'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': `default-src 'self'; img-src 'self' https://${PUBLIC_HOST} data:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; frame-ancestors https://${PUBLIC_HOST}`,
    });
    return fs.createReadStream(INDEX).pipe(res);
  }

  if (req.method === 'POST' && p === BASE + '/hook/chatwoot') {
    const raw = await readBody(req, 10 * 1024 * 1024);
    if (!verifySignature(req, raw)) return send(res, 401, { error: 'assinatura invalida' });
    send(res, 200, { ok: true });
    let payload; try { payload = JSON.parse(raw); } catch (_) { return; }
    handleAutoWebhook(payload).catch((e) => log('erro auto:', e.message));
    return;
  }

  if (!p.startsWith(BASE + '/api/')) return send(res, 404, { error: 'nao encontrado' });

  // API do painel: exige sessao do Chatwoot e cabecalho proprio (bloqueia CSRF).
  if (req.headers['x-bridge'] !== '1') return send(res, 403, { error: 'requisicao invalida' });
  const user = await authUser(req);
  if (!user) return send(res, 401, { error: 'faca login no Chatwoot' });
  const api = p.slice((BASE + '/api').length);
  const body = req.method === 'POST' ? JSON.parse((await readBody(req, 1024 * 1024)) || '{}') : {};

  if (req.method === 'GET' && api === '/context') {
    const conv = await loadConversation(user, url.searchParams.get('conversation'));
    const attachments = conv.attachments.map((a) => ({
      id: a.id, file_type: a.file_type, content_type: a.content_type, extension: a.extension,
      thumb_url: a.thumb_url, data_url: a.data_url, file_size: a.file_size, created_at: a.created_at,
      message_type: a.message_type, sender_name: a.sender && a.sender.name,
      name: fileNameFor(a, conv.contact.name), sent: state.sent[String(a.id)] || [],
    })).sort((a, b) => (b.created_at || 0) - (a.created_at || 0) || b.id - a.id);
    return send(res, 200, {
      user: { name: user.name, role: user.role }, slackReady: !!SLACK_TOKEN,
      conversation: conv.id, contact: conv.contact, attachments, auto: state.auto[String(conv.contact.id)] || null,
    });
  }

  if (req.method === 'GET' && api === '/destinations') {
    return send(res, 200, await getDestinations(url.searchParams.get('refresh') === '1'));
  }

  if (req.method === 'POST' && api === '/send') {
    const conv = await loadConversation(user, body.conversation);
    const wanted = new Set((body.attachmentIds || []).map(Number));
    const atts = conv.attachments.filter((a) => wanted.has(Number(a.id)));
    if (!atts.length) return send(res, 400, { error: 'nenhum arquivo selecionado' });
    const dest = await resolveDestination(body.destination);
    const items = atts.map((a) => ({ att: a, name: fileNameFor(a, conv.contact.name) }));
    const n = items.length;
    const results = await uploadToSlack(dest.channelId, items, `📎 ${n} arquivo${n > 1 ? 's' : ''} de *${conv.contact.name}* (WhatsApp) — enviado por ${user.name} pelo Chatwoot`);
    const at = new Date().toISOString();
    results.filter((r) => r.ok).forEach((r) => recordSent(r.id, { dest: dest.label, destId: dest.id, by: user.name, at, auto: false }));
    saveState();
    log('manual', user.name, conv.contact.name, '->', dest.label, results);
    return send(res, 200, { destination: dest.label, results });
  }

  if (req.method === 'POST' && api === '/auto') {
    const conv = await loadConversation(user, body.conversation);
    const key = String(conv.contact.id);
    if (!body.destination) {
      delete state.auto[key];
      log('auto desligado', conv.contact.name, 'por', user.name);
    } else {
      const dest = await resolveDestination(body.destination);
      state.auto[key] = { contactName: conv.contact.name, destination: { id: dest.id, type: dest.type, label: dest.label }, by: user.name, at: new Date().toISOString() };
      log('auto ligado', conv.contact.name, '->', dest.label, 'por', user.name);
    }
    saveState();
    return send(res, 200, { auto: state.auto[key] || null });
  }

  if (req.method === 'GET' && api === '/auto') {
    return send(res, 200, { list: Object.entries(state.auto).map(([contactId, v]) => ({ contactId, ...v })) });
  }

  if (req.method === 'POST' && api === '/auto/remove') {
    const key = String(Number(body.contactId));
    if (state.auto[key]) { log('auto removido', state.auto[key].contactName, 'por', user.name); delete state.auto[key]; saveState(); }
    return send(res, 200, { ok: true });
  }

  return send(res, 404, { error: 'nao encontrado' });
}

http.createServer((req, res) => {
  route(req, res).catch((e) => {
    const status = e.status === 401 || e.status === 404 ? 403 : (e.status === 400 ? 400 : 500);
    if (status === 500) log('erro:', req.method, req.url.split('?')[0], e.message);
    if (!res.headersSent) send(res, status, { error: status === 403 ? 'sem acesso a esta conversa' : e.message });
  });
}).listen(PORT, () => log(`slack-bridge ouvindo na porta ${PORT} (slack=${!!SLACK_TOKEN}, webhook=${!!WEBHOOK_SECRET})`));
