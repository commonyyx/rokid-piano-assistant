'use strict';

/**
 * 钢琴助手轻量后端（登录注册 + 我的空间骨架）
 *
 * 身份模型：
 * - 眼镜设备 = 用户的登录凭证（设备本地保存 deviceId + deviceToken）
 * - 网页端显示一次性登录二维码；眼镜扫码后上报 ticket + 设备凭证
 * - 设备未注册 → 首次扫码自动注册账号并绑定该设备；已注册且凭证匹配 → 直接登录
 * - 登录成功后网页端获得会话 Cookie，可访问 /piano-api/space（我的空间）
 * - 管理员设备由 data/admin-devices.json 或环境变量 PIANO_ADMIN_DEVICES 指定
 */

const http = require('http');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const midi = require('./midi');
const library = require('./library');

const PORT = Number(process.env.PORT || 3100);
// 曲目调用上报的轻量防抖：同一设备/IP 1.5 秒内只计一次
const playThrottle = new Map();
const PLAY_THROTTLE_MS = 1500;

function playRateKey(req) {
  const device = String(req.headers['x-piano-device'] || '').trim().slice(0, 64);
  if (device) return 'dev:' + device;
  const realIp = String(req.headers['x-real-ip'] || '').trim();
  const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  const remote = req.socket && req.socket.remoteAddress ? req.socket.remoteAddress : '';
  return 'ip:' + (realIp || forwarded || remote || 'unknown');
}
const BASE_DIR = __dirname;
const DATA_DIR = path.join(BASE_DIR, 'data');
const USERS_FILE = path.join(DATA_DIR, 'users.json');
const LOGIN_TICKETS_FILE = path.join(DATA_DIR, 'login-tickets.json');
const WEB_SESSIONS_FILE = path.join(DATA_DIR, 'web-sessions.json');
const ADMIN_DEVICES_FILE = path.join(DATA_DIR, 'admin-devices.json');

const LOGIN_TICKET_TTL_MS = 10 * 60 * 1000; // 登录二维码 10 分钟有效
const WEB_SESSION_TTL_MS = 30 * 24 * 60 * 60 * 1000; // 网页登录态 30 天
const COOKIE_NAME = 'piano_session';
// 默认管理员设备：留空，实际通过 data/admin-devices.json 或环境变量 PIANO_ADMIN_DEVICES 配置
const DEFAULT_ADMIN_DEVICES = [];

const QRCode = require('/root/bazi-api/node_modules/qrcode');

function ensureDirs() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  if (!fs.existsSync(ADMIN_DEVICES_FILE)) {
    fs.writeFileSync(ADMIN_DEVICES_FILE, JSON.stringify(DEFAULT_ADMIN_DEVICES, null, 2), { mode: 0o600 });
  }
}

function sendJson(res, status, data, extraHeaders) {
  const body = JSON.stringify(data);
  const headers = Object.assign(
    {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      'Content-Length': Buffer.byteLength(body),
    },
    extraHeaders || {}
  );
  res.writeHead(status, headers);
  res.end(body);
}

function sendHtml(res, status, html) {
  res.writeHead(status, {
    'Content-Type': 'text/html; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(html),
  });
  res.end(html);
}

function sendRedirect(res, location, extraHeaders) {
  res.writeHead(302, Object.assign({ Location: location, 'Cache-Control': 'no-store' }, extraHeaders || {}));
  res.end();
}

function readBody(req, limitBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limitBytes) {
        reject(new Error('请求体过大'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function readJsonBody(req, limitBytes) {
  const buf = await readBody(req, limitBytes || 16 * 1024);
  if (!buf.length) return {};
  const parsed = JSON.parse(buf.toString('utf8'));
  return parsed && typeof parsed === 'object' ? parsed : {};
}

function readJsonMap(file) {
  try {
    if (!fs.existsSync(file)) return {};
    const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch (error) {
    console.error('[auth] 读取数据失败:', path.basename(file), error.message);
    return {};
  }
}

function writeJsonMap(file, data) {
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

function randomHex(byteLen) {
  return crypto.randomBytes(byteLen).toString('hex');
}

function shortCode(prefix, id) {
  const clean = String(id || '').replace(/[^a-zA-Z0-9]/g, '').toUpperCase();
  return prefix + clean.slice(-6);
}

function validId(value, minLength, maxLength) {
  if (typeof value !== 'string') return false;
  const re = new RegExp('^[A-Za-z0-9_-]{' + minLength + ',' + maxLength + '}$');
  return re.test(value);
}

function parseCookies(req) {
  const out = {};
  const raw = req.headers.cookie || '';
  const parts = raw.split(';');
  for (const part of parts) {
    const eq = part.indexOf('=');
    if (eq <= 0) continue;
    const key = part.slice(0, eq).trim();
    const value = part.slice(eq + 1).trim();
    if (key) out[key] = decodeURIComponent(value);
  }
  return out;
}

function sessionCookie(token) {
  return COOKIE_NAME + '=' + encodeURIComponent(token) + '; Path=/piano-api; HttpOnly; SameSite=Lax; Max-Age=' + Math.floor(WEB_SESSION_TTL_MS / 1000);
}

function clearSessionCookie() {
  return COOKIE_NAME + '=; Path=/piano-api; HttpOnly; SameSite=Lax; Max-Age=0';
}

// ==================== 管理员设备 ====================

function getAdminDevices() {
  const set = new Set();
  const env = String(process.env.PIANO_ADMIN_DEVICES || '');
  for (const item of env.split(',')) {
    const id = item.trim();
    if (id) set.add(id);
  }
  try {
    if (fs.existsSync(ADMIN_DEVICES_FILE)) {
      const list = JSON.parse(fs.readFileSync(ADMIN_DEVICES_FILE, 'utf8'));
      if (Array.isArray(list)) {
        for (const item of list) {
          if (typeof item === 'string' && item.trim()) set.add(item.trim());
        }
      }
    }
  } catch (error) {
    console.error('[auth] 读取管理员设备配置失败:', error.message);
  }
  return set;
}

function isAdminDevice(deviceId) {
  return getAdminDevices().has(deviceId);
}

// ==================== 用户 / 登录票据 / 网页会话 ====================

function pruneLoginTickets(tickets, now) {
  for (const key of Object.keys(tickets)) {
    const item = tickets[key];
    if (!item || (item.expiresAt || 0) + 60 * 60 * 1000 < now) delete tickets[key];
  }
}

function createLoginTicket() {
  const tickets = readJsonMap(LOGIN_TICKETS_FILE);
  const now = Date.now();
  pruneLoginTickets(tickets, now);
  let ticket = 't_' + randomHex(8);
  while (tickets[ticket]) ticket = 't_' + randomHex(8);
  const ticketData = {
    ticket,
    status: 'pending',
    createdAt: now,
    expiresAt: now + LOGIN_TICKET_TTL_MS,
    mode: '',
    userId: '',
    deviceId: '',
    sessionToken: '',
    authorizedAt: 0,
  };
  tickets[ticket] = ticketData;
  writeJsonMap(LOGIN_TICKETS_FILE, tickets);
  return ticketData;
}

function getLoginTicketView(ticket) {
  const tickets = readJsonMap(LOGIN_TICKETS_FILE);
  const item = tickets[ticket];
  if (!item) return null;
  let status = item.status;
  if (status === 'pending' && Date.now() > item.expiresAt) status = 'expired';
  const view = { ticket, status, expiresAt: item.expiresAt };
  if (status === 'authorized') {
    const sessions = readJsonMap(WEB_SESSIONS_FILE);
    const session = sessions[item.sessionToken];
    const users = readJsonMap(USERS_FILE);
    const user = users[item.deviceId];
    if (!session || !user) {
      view.status = 'expired';
      return view;
    }
    view.mode = item.mode;
    view.user = { userCode: user.userCode, role: isAdminDevice(user.deviceId) ? 'admin' : 'user' };
    view.deviceCode = user.deviceCode;
  }
  return view;
}

function authorizeDevice(ticket, deviceId, deviceToken) {
  const tickets = readJsonMap(LOGIN_TICKETS_FILE);
  const item = tickets[ticket];
  if (!item) {
    return { status: 404, body: { ok: false, error: 'ticket_not_found', message: '二维码无效，请在网页端重新生成' } };
  }
  const now = Date.now();
  if (item.status === 'authorized') {
    return { status: 409, body: { ok: false, error: 'ticket_used', message: '该二维码已被使用，请在网页端重新生成' } };
  }
  if (now > item.expiresAt) {
    return { status: 410, body: { ok: false, error: 'ticket_expired', message: '二维码已过期，请在网页端重新生成' } };
  }

  const users = readJsonMap(USERS_FILE);
  const existing = users[deviceId] || null;
  let mode = 'login';
  let user = existing;

  if (existing) {
    if (!existing.deviceToken || existing.deviceToken !== deviceToken) {
      return { status: 403, body: { ok: false, error: 'credential_mismatch', message: '设备凭证不匹配，无法登录' } };
    }
    existing.lastLoginAt = now;
    existing.role = isAdminDevice(deviceId) ? 'admin' : 'user';
    users[deviceId] = existing;
  } else {
    mode = 'register';
    const userId = 'u_' + randomHex(6);
    user = {
      userId,
      deviceId,
      deviceCode: shortCode('D', deviceId),
      deviceToken,
      userCode: 'U' + userId.slice(-6).toUpperCase(),
      role: isAdminDevice(deviceId) ? 'admin' : 'user',
      createdAt: now,
      lastLoginAt: now,
    };
    users[deviceId] = user;
  }
  writeJsonMap(USERS_FILE, users);

  // 创建网页端会话并挂到登录票据上
  const sessions = readJsonMap(WEB_SESSIONS_FILE);
  const now2 = Date.now();
  for (const key of Object.keys(sessions)) {
    const session = sessions[key];
    if (!session || (session.expiresAt || 0) < now2) delete sessions[key];
  }
  const sessionToken = 'ws_' + randomHex(24);
  sessions[sessionToken] = {
    token: sessionToken,
    userId: user.userId,
    deviceId: user.deviceId,
    userCode: user.userCode,
    createdAt: now2,
    expiresAt: now2 + WEB_SESSION_TTL_MS,
  };
  writeJsonMap(WEB_SESSIONS_FILE, sessions);

  item.status = 'authorized';
  item.mode = mode;
  item.userId = user.userId;
  item.deviceId = user.deviceId;
  item.sessionToken = sessionToken;
  item.authorizedAt = now2;
  tickets[ticket] = item;
  writeJsonMap(LOGIN_TICKETS_FILE, tickets);

  return {
    status: 200,
    body: {
      ok: true,
      mode,
      user: { userCode: user.userCode, role: user.role },
      deviceCode: user.deviceCode,
    },
  };
}

function getLoggedInSession(req) {
  const cookies = parseCookies(req);
  const token = cookies[COOKIE_NAME] || '';
  if (!token) return null;
  const sessions = readJsonMap(WEB_SESSIONS_FILE);
  const session = sessions[token];
  if (!session || (session.expiresAt || 0) < Date.now()) return null;
  const users = readJsonMap(USERS_FILE);
  const user = users[session.deviceId];
  if (!user) return null;
  return {
    token,
    session,
    user: Object.assign({}, user, { role: isAdminDevice(user.deviceId) ? 'admin' : 'user' }),
  };
}

// ==================== 眼镜设备鉴权 ====================
// 眼镜端没有 Cookie，用请求头携带设备凭证：X-Piano-Device: deviceId、X-Piano-Token: deviceToken
function getDeviceUser(req) {
  const deviceId = String(req.headers['x-piano-device'] || '');
  const deviceToken = String(req.headers['x-piano-token'] || '');
  if (!validId(deviceId, 8, 64) || !validId(deviceToken, 16, 96)) return null;
  const users = readJsonMap(USERS_FILE);
  const user = users[deviceId];
  if (!user || !user.deviceToken || user.deviceToken !== deviceToken) return null;
  return Object.assign({}, user, { role: isAdminDevice(user.deviceId) ? 'admin' : 'user' });
}

// 管理员操作人：网页端管理员会话 或 管理员设备
function getAdminActor(req) {
  const current = getLoggedInSession(req);
  if (current && current.user.role === 'admin') {
    return { kind: 'web', user: current.user, name: current.user.userCode };
  }
  const deviceUser = getDeviceUser(req);
  if (deviceUser && deviceUser.role === 'admin') {
    return { kind: 'device', user: deviceUser, name: deviceUser.userCode || deviceUser.deviceCode };
  }
  return null;
}

// 我的曲库接口同时服务眼镜端（设备请求头）与网页端（会话 Cookie）
function getSessionOrDeviceUser(req) {
  const deviceUser = getDeviceUser(req);
  if (deviceUser) return deviceUser;
  const current = getLoggedInSession(req);
  return current ? current.user : null;
}

// ==================== 页面 ====================

function loginPageHtml() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<meta name="theme-color" content="#0a0f0c" />
<title>钢琴助手 · 扫码登录</title>
<style>
  :root { --bg:#0a0f0c; --panel:#101712; --panel-2:#0c130e; --line:rgba(64,255,94,0.25); --line-strong:rgba(64,255,94,0.45); --accent:#40ff5e; --text:#dfffe5; --muted:#8fbe97; --warn:#ffd166; --danger:#ff8a7a; }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text); font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif; -webkit-font-smoothing:antialiased; }
  .page { max-width: 720px; margin: 0 auto; padding: 28px 16px 56px; }
  .brand { display:flex; align-items:center; gap:10px; font-size:22px; font-weight:800; color:var(--accent); letter-spacing:0.5px; }
  .brand-dot { width:10px; height:10px; border-radius:50%; background:var(--accent); box-shadow:0 0 12px rgba(64,255,94,0.75); }
  .sub { margin-top:4px; color:var(--muted); font-size:13px; }
  .card { background:var(--panel); border:1px solid var(--line); border-radius:14px; padding:18px; margin-top:16px; }
  h1 { font-size:20px; margin:0 0 6px; color:var(--accent); }
  h2 { font-size:16px; margin:0 0 10px; color:var(--accent); }
  .muted { color:var(--muted); font-size:14px; line-height:1.7; margin:0; }
  .small { font-size:12px; }
  .steps ol { margin:0; padding-left:20px; color:var(--muted); font-size:14px; line-height:1.9; }
  .steps code { background:var(--panel-2); color:#9fe6aa; padding:2px 6px; border-radius:4px; font-size:13px; word-break:break-all; }
  .status { font-size:15px; font-weight:600; margin-top:12px; min-height:22px; }
  .status.ok { color:var(--accent); }
  .status.warn { color:var(--warn); }
  .status.error { color:var(--danger); }
  .qr { background:#fff; padding:12px; border-radius:12px; width:344px; max-width:100%; margin:14px auto 10px; text-align:center; }
  .qr img { width:320px; max-width:100%; height:auto; display:block; margin:0 auto; }
  .qr-meta { display:flex; align-items:center; justify-content:center; gap:10px; flex-wrap:wrap; margin-top:8px; }
  .countdown { color:var(--muted); font-size:13px; }
  button { background:var(--accent); color:#041007; border:0; border-radius:9px; padding:11px 18px; font-size:14px; font-weight:700; cursor:pointer; }
  button:hover { filter:brightness(1.06); }
  button:disabled { opacity:0.55; cursor:not-allowed; }
  button.ghost { background:transparent; color:#9fe6aa; border:1px solid var(--line-strong); }
  button.ghost:hover { background:rgba(64,255,94,0.08); }
  @media (max-width: 420px) { .page { padding:20px 12px 40px; } .card { padding:14px; } }
</style>
</head>
<body>
<div class="page">
  <header>
    <div class="brand"><span class="brand-dot"></span>钢琴助手</div>
    <div class="sub">在线曲库 · 网页端扫码登录</div>
  </header>

  <main>
    <section class="card">
      <h1>扫码登录</h1>
      <p class="muted">用眼镜扫描下方二维码即可登录。首次扫码会自动注册账号，并把当前眼镜设为登录凭证；之后再扫码就是直接登录。</p>
      <div id="status" class="status">正在生成登录二维码…</div>
      <div id="qrBox" class="qr" style="display:none">
        <img id="qrImg" alt="登录二维码" />
      </div>
      <div class="qr-meta">
        <span id="countdown" class="countdown"></span>
        <button id="refreshBtn" class="ghost" type="button" style="display:none" onclick="newTicket()">重新生成二维码</button>
      </div>
    </section>

    <section class="card steps">
      <h2>操作步骤</h2>
      <ol>
        <li>在手机或电脑浏览器打开本页。</li>
        <li>眼镜端打开「钢琴助手」→「我的曲库」，按确认键进入扫码。</li>
        <li>把眼镜对准下方二维码，登录成功后本页会自动进入「我的空间」。</li>
      </ol>
      <p class="muted small" style="margin-top:10px">二维码 10 分钟内有效，过期会自动刷新；登录状态保存在本浏览器中，换浏览器或清除站点数据需要重新扫码。</p>
    </section>
  </main>
</div>
<script>
var API = '/piano-api/auth';
var ticket = '';
var expiresAt = 0;
var pollTimer = null;
var tickTimer = null;
var polling = false;
var done = false;

function setText(id, text) {
  var el = document.getElementById(id);
  if (el) el.textContent = text;
}
function setStatus(text, cls) {
  var el = document.getElementById('status');
  if (!el) return;
  el.textContent = text;
  el.className = 'status' + (cls ? ' ' + cls : '');
}
function clearTimers() {
  if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  if (tickTimer) { clearInterval(tickTimer); tickTimer = null; }
}

async function newTicket() {
  clearTimers();
  ticket = '';
  expiresAt = 0;
  done = false;
  setStatus('正在生成登录二维码…', '');
  document.getElementById('qrBox').style.display = 'none';
  document.getElementById('refreshBtn').style.display = 'none';
  setText('countdown', '');
  try {
    var res = await fetch(API + '/session', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
    var data = await res.json();
    if (!res.ok || !data.ok) throw new Error(data.message || data.error || ('HTTP ' + res.status));
    ticket = data.ticket;
    expiresAt = Number(data.expiresAt) || (Date.now() + 10 * 60 * 1000);
    document.getElementById('qrImg').src = data.qrDataUrl;
    document.getElementById('qrBox').style.display = 'block';
    document.getElementById('refreshBtn').style.display = 'inline-block';
    setStatus('请用眼镜扫描下方二维码登录', '');
    updateCountdown();
    tickTimer = setInterval(updateCountdown, 1000);
    pollTimer = setInterval(poll, 2000);
  } catch (error) {
    setStatus('生成登录二维码失败：' + (error && error.message ? error.message : '请检查网络后重试'), 'error');
    document.getElementById('refreshBtn').style.display = 'inline-block';
  }
}

function updateCountdown() {
  if (!expiresAt) return;
  var remain = Math.max(0, Math.ceil((expiresAt - Date.now()) / 1000));
  if (remain <= 0) {
    clearTimers();
    ticket = '';
    setText('countdown', '二维码已过期');
    setStatus('二维码已过期，正在自动刷新…', 'warn');
    document.getElementById('qrBox').style.display = 'none';
    setTimeout(function () { newTicket(); }, 900);
    return;
  }
  var mm = Math.floor(remain / 60);
  var ss = remain % 60;
  setText('countdown', '二维码有效期剩余 ' + mm + ':' + (ss < 10 ? '0' + ss : ss));
}

async function poll() {
  if (!ticket || polling || done) return;
  polling = true;
  try {
    var res = await fetch(API + '/status?ticket=' + encodeURIComponent(ticket));
    var data = await res.json();
    if (!res.ok || !data.ok) {
      if (res.status === 404) { clearTimers(); newTicket(); }
      return;
    }
    if (data.status === 'authorized') {
      done = true;
      clearTimers();
      var modeText = data.mode === 'register' ? '首次注册并登录' : '登录';
      var roleText = data.user && data.user.role === 'admin' ? '管理员' : '普通用户';
      setStatus(modeText + '成功：' + (data.user ? data.user.userCode : '') + '（' + roleText + '），正在进入我的空间…', 'ok');
      document.getElementById('qrBox').style.display = 'none';
      document.getElementById('refreshBtn').style.display = 'none';
      setText('countdown', '');
      setTimeout(function () { window.location.href = '/piano-api/space'; }, 600);
    } else if (data.status === 'expired') {
      clearTimers();
      ticket = '';
      setText('countdown', '二维码已过期');
      setStatus('二维码已过期，正在自动刷新…', 'warn');
      document.getElementById('qrBox').style.display = 'none';
      setTimeout(function () { newTicket(); }, 900);
    }
  } catch (error) {
    // 忽略网络抖动，下次轮询继续
  } finally {
    polling = false;
  }
}

newTicket();
</script>
</body>
</html>`;
}

function escapeHtml(value) {
  return String(value === undefined || value === null ? '' : value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function formatTime(ms) {
  if (!ms) return '-';
  try {
    return new Date(ms).toLocaleString('zh-CN', { hour12: false });
  } catch (error) {
    return String(ms);
  }
}

const SONG_STATUS_TEXT = { pending: '待审核', published: '已发布', rejected: '未通过' };
const SONG_STATUS_CLASS = { pending: 'badge badge-pending', published: 'badge badge-published', rejected: 'badge badge-rejected' };

function countByStatus(items) {
  const stats = { pending: 0, published: 0, rejected: 0, total: 0 };
  if (!items) return stats;
  for (let i = 0; i < items.length; i++) {
    const status = items[i].status || 'pending';
    if (stats[status] === undefined) stats[status] = 0;
    stats[status] += 1;
    stats.total += 1;
  }
  return stats;
}

function mySongsHtml(items) {
  if (!items || !items.length) {
    return '<div class="empty">还没有上传的曲目<br />在上方选择 MIDI 文件上传，审核通过后即可在眼镜端的「推荐曲目 / 搜索曲目」里找到。</div>';
  }
  let html = '<div class="song-list">';
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const status = item.status || 'pending';
    const noteHtml = item.reviewNote
      ? '<div class="song-note">审核备注：' + escapeHtml(item.reviewNote) + '</div>'
      : '';
    html +=
      '<div class="song-item">' +
      '<div class="song-main">' +
      '<div class="song-title">' +
      escapeHtml(item.title) +
      ' <span class="' +
      (SONG_STATUS_CLASS[status] || 'badge') +
      '">' +
      (SONG_STATUS_TEXT[status] || status) +
      '</span></div>' +
      '<div class="song-meta">' +
      escapeHtml(library.summaryOf(item)) +
      ' · 上传于 ' +
      escapeHtml(formatTime(item.createdAt)) +
      (item.filename ? ' · 文件 ' + escapeHtml(item.filename) : '') +
      '</div>' +
      noteHtml +
      '</div>' +
      '<button class="ghost small" type="button" onclick="removeMySong(\'' +
      escapeHtml(item.id) +
      '\')">删除</button>' +
      '</div>';
  }
  html += '</div>';
  return html;
}

function adminSongsHtml(items) {
  if (!items || !items.length) return '<div class="empty">暂无用户上传的曲目</div>';
  const stats = countByStatus(items);
  const tabs = [
    { key: 'all', label: '全部', count: stats.total },
    { key: 'pending', label: '待审核', count: stats.pending },
    { key: 'published', label: '已发布', count: stats.published },
    { key: 'rejected', label: '未通过', count: stats.rejected },
  ];
  let html = '<div class="tabs" id="adminTabs">';
  for (let t = 0; t < tabs.length; t++) {
    html +=
      '<button type="button" class="tab' +
      (t === 0 ? ' active' : '') +
      '" data-filter="' +
      tabs[t].key +
      '" onclick="filterAdmin(\'' +
      tabs[t].key +
      '\')">' +
      tabs[t].label +
      ' (' +
      tabs[t].count +
      ')</button>';
  }
  html += '</div>';

  html += '<div class="song-list" id="adminList">';
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const status = item.status || 'pending';
    let actions = '';
    if (status !== 'published') {
      actions += '<button class="small" type="button" onclick="reviewSong(\'' + escapeHtml(item.id) + '\',\'approve\')">通过并发布</button>';
      if (status === 'pending') {
        actions += '<button class="ghost small" type="button" onclick="reviewSong(\'' + escapeHtml(item.id) + '\',\'reject\')">拒绝</button>';
      }
    } else {
      if (item.featured) {
        actions += '<button class="ghost small" type="button" onclick="reviewSong(\'' + escapeHtml(item.id) + '\',\'unfeature\')">取消推荐</button>';
      } else {
        actions += '<button class="ghost small" type="button" onclick="reviewSong(\'' + escapeHtml(item.id) + '\',\'feature\')">设为推荐</button>';
      }
      actions += '<button class="ghost small" type="button" onclick="reviewSong(\'' + escapeHtml(item.id) + '\',\'reject\')">下架</button>';
    }
    html +=
      '<div class="song-item admin-item" data-status="' +
      escapeHtml(status) +
      '"><div class="song-main">' +
      '<div class="song-title">' +
      escapeHtml(item.title) +
      ' <span class="' +
      (SONG_STATUS_CLASS[status] || 'badge') +
      '">' +
      (SONG_STATUS_TEXT[status] || status) +
      '</span>' +
      (item.featured ? ' <span class="badge badge-featured">推荐</span>' : '') +
      '</div>' +
      '<div class="song-meta">' +
      escapeHtml(library.summaryOf(item)) +
      ' · 上传者 ' +
      escapeHtml(item.ownerUserCode || '-') +
      ' · ' +
      escapeHtml(formatTime(item.createdAt)) +
      '</div>' +
      (item.reviewNote ? '<div class="song-note">审核备注：' + escapeHtml(item.reviewNote) + '</div>' : '') +
      '<div class="song-actions">' +
      actions +
      '</div>' +
      '</div></div>';
  }
  html += '</div>';
  html += '<div id="adminFilterEmpty" class="empty" style="display:none;margin-top:10px">当前筛选下暂无曲目</div>';
  return html;
}

function spacePageHtml(user, mySongs, adminSongs) {
  const isAdmin = user.role === 'admin';
  const myList = mySongs || [];
  const adminList = adminSongs || [];
  const myStats = countByStatus(myList);
  const adminStats = countByStatus(adminList);
  const maxSongs = library.MAX_SONGS_PER_OWNER || 50;
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<meta name="theme-color" content="#0a0f0c" />
<title>钢琴助手 · 我的空间</title>
<style>
  :root { --bg:#0a0f0c; --panel:#101712; --panel-2:#0c130e; --line:rgba(64,255,94,0.22); --line-strong:rgba(64,255,94,0.45); --accent:#40ff5e; --text:#dfffe5; --muted:#8fbe97; --warn:#ffd166; --danger:#ff8a7a; }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text); font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif; -webkit-font-smoothing:antialiased; }
  .page { max-width: 860px; margin: 0 auto; padding: 24px 16px 56px; }
  .topbar { display:flex; align-items:flex-start; justify-content:space-between; gap:12px; flex-wrap:wrap; }
  .brand { display:flex; align-items:center; gap:10px; font-size:22px; font-weight:800; color:var(--accent); letter-spacing:0.5px; }
  .brand-dot { width:10px; height:10px; border-radius:50%; background:var(--accent); box-shadow:0 0 12px rgba(64,255,94,0.75); }
  .sub { margin-top:4px; color:var(--muted); font-size:13px; }
  .top-actions { display:flex; align-items:center; gap:8px; flex-wrap:wrap; }
  .user-chip { font-size:12px; color:#9fe6aa; border:1px solid var(--line-strong); border-radius:999px; padding:5px 10px; white-space:nowrap; }
  .card { background:var(--panel); border:1px solid var(--line); border-radius:14px; padding:16px; margin-top:16px; }
  .card-head { display:flex; align-items:center; justify-content:space-between; gap:10px; margin-bottom:8px; }
  h1 { font-size:20px; margin:0 0 6px; color:var(--accent); }
  h2 { font-size:16px; margin:0; color:var(--accent); }
  .muted { color:var(--muted); font-size:14px; line-height:1.7; margin:0; }
  .small { font-size:12px; }
  .stats { display:grid; grid-template-columns:repeat(auto-fit, minmax(118px, 1fr)); gap:10px; margin-top:16px; }
  .stat { background:var(--panel); border:1px solid var(--line); border-radius:12px; padding:12px 14px; display:flex; flex-direction:column; gap:4px; }
  .stat-num { font-size:20px; font-weight:800; color:var(--accent); line-height:1.1; }
  .stat-label { font-size:12px; color:var(--muted); }
  .row { display:flex; justify-content:space-between; gap:12px; padding:6px 0; border-bottom:1px solid rgba(64,255,94,0.12); font-size:14px; }
  .row:last-child { border-bottom:0; }
  .label { color:var(--muted); }
  .value { color:var(--text); font-weight:600; text-align:right; word-break:break-all; }
  .badge { display:inline-block; font-size:12px; font-weight:700; border-radius:999px; padding:2px 9px; margin-left:6px; white-space:nowrap; }
  .badge-admin, .badge-featured { background:var(--accent); color:#041007; }
  .badge-user { border:1px solid var(--line-strong); color:var(--muted); }
  .badge-pending { border:1px solid var(--warn); color:var(--warn); }
  .badge-published { background:var(--accent); color:#041007; }
  .badge-rejected { border:1px solid var(--danger); color:var(--danger); }
  .empty { border:1px dashed var(--line-strong); border-radius:10px; padding:20px; text-align:center; color:var(--muted); font-size:14px; line-height:1.8; }
  .actions { display:flex; flex-wrap:wrap; gap:10px; margin-top:16px; }
  button { background:var(--accent); color:#041007; border:0; border-radius:9px; padding:10px 16px; font-size:14px; font-weight:700; cursor:pointer; }
  button:hover { filter:brightness(1.06); }
  button:disabled { opacity:0.55; cursor:not-allowed; }
  button.ghost { background:transparent; color:#9fe6aa; border:1px solid var(--line-strong); }
  button.ghost:hover { background:rgba(64,255,94,0.08); }
  button.small { padding:5px 10px; font-size:12px; border-radius:6px; margin-top:0; }
  code { background:var(--panel-2); padding:2px 6px; border-radius:4px; color:#9fe6aa; word-break:break-all; }
  .form { display:flex; flex-direction:column; gap:12px; margin-top:12px; }
  .field { display:flex; flex-direction:column; gap:6px; }
  .field-label { font-size:13px; color:var(--muted); }
  input[type=text] { background:var(--panel-2); border:1px solid var(--line-strong); border-radius:9px; color:var(--text); padding:10px 12px; font-size:14px; outline:none; width:100%; }
  input[type=text]:focus { border-color:var(--accent); }
  .dropzone { display:flex; flex-direction:column; align-items:center; justify-content:center; gap:6px; text-align:center; border:1px dashed var(--line-strong); border-radius:10px; background:var(--panel-2); padding:18px 12px; cursor:pointer; transition:border-color .15s, background .15s; }
  .dropzone:hover, .dropzone.dragging { border-color:var(--accent); background:rgba(64,255,94,0.08); }
  .dropzone.has-file { border-style:solid; border-color:var(--accent); }
  .drop-title { font-size:14px; font-weight:600; color:var(--text); }
  .drop-sub { font-size:12px; color:var(--muted); word-break:break-all; }
  .check-line { display:flex; align-items:flex-start; gap:8px; font-size:13px; color:var(--muted); line-height:1.6; cursor:pointer; }
  .check-line input { margin-top:3px; accent-color:var(--accent); }
  .form-actions { display:flex; align-items:center; gap:12px; flex-wrap:wrap; }
  .status { font-size:13px; font-weight:600; color:var(--muted); }
  .status.ok { color:var(--accent); }
  .status.error { color:var(--danger); }
  .song-list { display:flex; flex-direction:column; gap:8px; margin-top:8px; }
  .song-item { border:1px solid rgba(64,255,94,0.18); border-radius:10px; padding:12px; display:flex; justify-content:space-between; align-items:flex-start; gap:10px; background:rgba(64,255,94,0.02); }
  .song-main { min-width:0; flex:1; }
  .song-title { font-size:15px; font-weight:700; color:var(--text); line-height:1.5; }
  .song-meta { font-size:12px; color:var(--muted); margin-top:4px; line-height:1.6; word-break:break-all; }
  .song-note { font-size:12px; color:var(--warn); margin-top:4px; line-height:1.6; word-break:break-all; }
  .song-actions { display:flex; flex-wrap:wrap; gap:6px; margin-top:10px; }
  .tabs { display:flex; flex-wrap:wrap; gap:8px; margin:8px 0 4px; }
  .tab { background:transparent; color:var(--muted); border:1px solid var(--line); padding:5px 10px; font-size:12px; font-weight:600; border-radius:999px; }
  .tab:hover { filter:none; border-color:var(--line-strong); color:#9fe6aa; }
  .tab.active { background:var(--accent); color:#041007; border-color:var(--accent); }
  @media (max-width: 560px) {
    .page { padding:18px 12px 40px; }
    .card { padding:14px; }
    .song-item { flex-direction:column; }
    .top-actions { width:100%; }
  }
</style>
</head>
<body>
<div class="page">
  <header class="topbar">
    <div>
      <div class="brand"><span class="brand-dot"></span>钢琴助手</div>
      <div class="sub">我的空间 · 上传与管理曲目</div>
    </div>
    <div class="top-actions">
      <span class="user-chip">${escapeHtml(user.userCode)} · ${isAdmin ? '管理员' : '普通用户'}</span>
      <button class="ghost small" type="button" onclick="window.location.reload()">刷新</button>
      <button class="ghost small" type="button" onclick="logout()">退出登录</button>
    </div>
  </header>

  <section class="stats">
    <div class="stat"><span class="stat-num">${myStats.total}</span><span class="stat-label">我的曲目</span></div>
    <div class="stat"><span class="stat-num">${myStats.published}</span><span class="stat-label">已发布</span></div>
    <div class="stat"><span class="stat-num">${myStats.pending}</span><span class="stat-label">待审核</span></div>
    <div class="stat"><span class="stat-num">${myStats.total}/${maxSongs}</span><span class="stat-label">曲目额度</span></div>
    ${isAdmin ? `<div class="stat"><span class="stat-num">${adminStats.pending}</span><span class="stat-label">全站待审核</span></div>` : ''}
  </section>

  <section class="card">
    <h2>账号信息</h2>
    <div class="row"><span class="label">用户编号</span><span class="value">${escapeHtml(user.userCode)}<span class="badge ${isAdmin ? 'badge-admin' : 'badge-user'}">${isAdmin ? '管理员' : '普通用户'}</span></span></div>
    <div class="row"><span class="label">登录设备</span><span class="value">${escapeHtml(user.deviceCode)}（<code>${escapeHtml(user.deviceId)}</code>）</span></div>
    <div class="row"><span class="label">注册时间</span><span class="value">${escapeHtml(formatTime(user.createdAt))}</span></div>
    <div class="row"><span class="label">最近登录</span><span class="value">${escapeHtml(formatTime(user.lastLoginAt))}</span></div>
  </section>

  <section class="card">
    <div class="card-head">
      <h2>上传曲目</h2>
      <span class="muted small">还剩 ${Math.max(0, maxSongs - myStats.total)} 首额度</span>
    </div>
    <p class="muted">支持 MIDI 文件（.mid / .midi，≤ 350KB），单音旋律效果最佳。上传后进入管理员审核，通过后会在眼镜端「推荐曲目 / 搜索曲目」中出现。</p>
    <form id="uploadForm" class="form">
      <div class="field">
        <span class="field-label">曲名（可选，默认使用文件名）</span>
        <input id="songTitle" type="text" maxlength="40" placeholder="例如：小星星" />
      </div>
      <div class="field">
        <span class="field-label">MIDI 文件</span>
        <input id="songFile" type="file" accept=".mid,.midi,audio/midi" style="display:none" />
        <label class="dropzone" id="dropZone" for="songFile">
          <span class="drop-title">点击选择或拖拽 MIDI 文件到这里</span>
          <span class="drop-sub" id="fileInfo">未选择文件（.mid / .midi，≤ 350KB）</span>
        </label>
      </div>
      <label class="check-line">
        <input id="copyrightCheck" type="checkbox" />
        <span>我确认该 MIDI 为公有领域或已获得授权，不侵犯他人版权，并同意将曲谱用于眼镜端展示</span>
      </label>
      <div class="form-actions">
        <button id="uploadBtn" type="submit">上传并提交审核</button>
        <span id="uploadStatus" class="status"></span>
      </div>
    </form>
  </section>

  <section class="card">
    <div class="card-head">
      <h2>我的曲目</h2>
      <span class="muted small">已发布 ${myStats.published} · 待审核 ${myStats.pending} · 未通过 ${myStats.rejected}</span>
    </div>
    ${mySongsHtml(myList)}
  </section>

  ${isAdmin ? `<section class="card">
    <div class="card-head">
      <h2>曲库管理</h2>
      <span class="muted small">全站共 ${adminStats.total} 首 · 待审核 ${adminStats.pending} 首</span>
    </div>
    <p class="muted">管理员审核区：通过的曲目才会发布到在线曲库；「设为推荐」的曲目会排在眼镜端推荐列表前面。</p>
    ${adminSongsHtml(adminList)}
  </section>` : ''}

  <p class="muted small" style="margin-top:18px">眼镜端使用方式：在眼镜上打开「钢琴助手」→「我的曲库」，按提示在网页扫码登录后即可查看已发布和待审核的曲目。</p>
</div>
<script>
async function postJson(url, method, body) {
  var res = await fetch(url, { method: method || 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });
  var data = null;
  try { data = await res.json(); } catch (error) { data = null; }
  if (!res.ok || !data || !data.ok) throw new Error((data && data.message) || ('HTTP ' + res.status));
  return data;
}

function setUploadStatus(text, cls) {
  var el = document.getElementById('uploadStatus');
  if (!el) return;
  el.textContent = text || '';
  el.className = 'status' + (cls ? ' ' + cls : '');
}

async function logout() {
  try { await fetch('/piano-api/auth/logout', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' }); } catch (error) {}
  window.location.href = '/piano-api/login';
}

async function removeMySong(id) {
  if (!window.confirm('确认删除这首曲目？删除后眼镜端不会再显示。')) return;
  try {
    await postJson('/piano-api/my/songs/' + encodeURIComponent(id), 'DELETE', {});
    window.location.reload();
  } catch (error) {
    window.alert('删除失败：' + (error && error.message ? error.message : '未知错误'));
  }
}

async function reviewSong(id, action) {
  var note = '';
  if (action === 'reject') {
    var input = window.prompt('拒绝 / 下架原因（可留空）', '');
    if (input === null) return;
    note = input;
  }
  try {
    await postJson('/piano-api/admin/songs/' + encodeURIComponent(id) + '/review', 'POST', { action: action, note: note });
    window.location.reload();
  } catch (error) {
    window.alert('操作失败：' + (error && error.message ? error.message : '未知错误'));
  }
}

function filterAdmin(status) {
  var tabs = document.querySelectorAll('#adminTabs .tab');
  for (var i = 0; i < tabs.length; i++) {
    if (tabs[i].getAttribute('data-filter') === status) tabs[i].classList.add('active');
    else tabs[i].classList.remove('active');
  }
  var items = document.querySelectorAll('#adminList .admin-item');
  var visible = 0;
  for (var j = 0; j < items.length; j++) {
    var show = status === 'all' || items[j].getAttribute('data-status') === status;
    items[j].style.display = show ? '' : 'none';
    if (show) visible += 1;
  }
  var empty = document.getElementById('adminFilterEmpty');
  if (empty) empty.style.display = visible ? 'none' : 'block';
}

var pendingFile = null;
var uploading = false;
var fileInput = document.getElementById('songFile');
var dropZone = document.getElementById('dropZone');
var titleInput = document.getElementById('songTitle');
var fileInfo = document.getElementById('fileInfo');
var uploadBtn = document.getElementById('uploadBtn');
var copyrightCheck = document.getElementById('copyrightCheck');

function formatSize(bytes) {
  if (bytes < 1024) return bytes + ' B';
  return (bytes / 1024).toFixed(1) + ' KB';
}

function setFile(file) {
  if (!file) return;
  pendingFile = file;
  if (fileInfo) fileInfo.textContent = '已选择：' + file.name + ' · ' + formatSize(file.size);
  if (dropZone) dropZone.classList.add('has-file');
  if (titleInput && !titleInput.value) {
    var base = file.name.replace(/\.[^.]+$/, '');
    titleInput.placeholder = '默认使用文件名：' + base;
  }
}

if (fileInput) {
  fileInput.addEventListener('change', function () {
    var file = fileInput.files && fileInput.files[0] ? fileInput.files[0] : null;
    if (file) setFile(file);
  });
}
if (dropZone) {
  dropZone.addEventListener('dragenter', function (event) { event.preventDefault(); dropZone.classList.add('dragging'); });
  dropZone.addEventListener('dragover', function (event) { event.preventDefault(); dropZone.classList.add('dragging'); });
  dropZone.addEventListener('dragleave', function (event) { event.preventDefault(); dropZone.classList.remove('dragging'); });
  dropZone.addEventListener('drop', function (event) {
    event.preventDefault();
    dropZone.classList.remove('dragging');
    var files = event.dataTransfer && event.dataTransfer.files ? event.dataTransfer.files : null;
    if (files && files.length) {
      setFile(files[0]);
      try { fileInput.files = files; } catch (error) {}
    }
  });
}

var uploadForm = document.getElementById('uploadForm');
if (uploadForm) {
  uploadForm.addEventListener('submit', async function (event) {
    event.preventDefault();
    if (uploading) return;
    var file = pendingFile || (fileInput && fileInput.files ? fileInput.files[0] : null);
    if (!file) { setUploadStatus('请选择 MIDI 文件', 'error'); return; }
    if (!/\\.(mid|midi)$/i.test(file.name)) { setUploadStatus('只支持 .mid / .midi 文件', 'error'); return; }
    if (file.size > 350 * 1024) { setUploadStatus('文件过大（上限 350KB）', 'error'); return; }
    if (!copyrightCheck || !copyrightCheck.checked) { setUploadStatus('请先勾选版权确认', 'error'); return; }
    uploading = true;
    if (uploadBtn) { uploadBtn.disabled = true; uploadBtn.textContent = '正在上传并解析…'; }
    setUploadStatus('正在上传并解析 MIDI…', '');
    try {
      var buffer = await file.arrayBuffer();
      var bytes = new Uint8Array(buffer);
      var binary = '';
      for (var i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
      var base64 = window.btoa(binary);
      var title = titleInput ? titleInput.value.trim() : '';
      var data = await postJson('/piano-api/my/songs', 'POST', { title: title, filename: file.name, dataBase64: base64 });
      var item = data.item || {};
      setUploadStatus('上传成功：' + (item.title || '已提交') + (item.summary ? '（' + item.summary + '）' : '') + '，已进入审核', 'ok');
      setTimeout(function () { window.location.reload(); }, 1100);
    } catch (error) {
      uploading = false;
      if (uploadBtn) { uploadBtn.disabled = false; uploadBtn.textContent = '上传并提交审核'; }
      setUploadStatus('上传失败：' + (error && error.message ? error.message : '未知错误'), 'error');
    }
  });
}
</script>
</body>
</html>`;
}

// ==================== 请求处理 ====================

const server = http.createServer(async (req, res) => {
  try {
    const parsed = new URL(req.url, 'http://localhost');
    const pathname = parsed.pathname;

    if (req.method === 'GET' && pathname === '/piano-api/health') {
      sendJson(res, 200, { ok: true, service: 'piano-api', time: new Date().toISOString() });
      return;
    }

    if (req.method === 'GET' && (pathname === '/piano-api' || pathname === '/piano-api/')) {
      sendRedirect(res, '/piano-api/login');
      return;
    }

    // 登录页：已登录直接进我的空间
    if (req.method === 'GET' && (pathname === '/piano-api/login' || pathname === '/piano-api/bind')) {
      if (getLoggedInSession(req)) {
        sendRedirect(res, '/piano-api/space');
        return;
      }
      sendHtml(res, 200, loginPageHtml());
      return;
    }

    // 创建一次性登录票据（网页端）
    if (req.method === 'POST' && pathname === '/piano-api/auth/session') {
      const ticketData = createLoginTicket();
      const qrText = 'piano-login:' + ticketData.ticket;
      const qrDataUrl = await QRCode.toDataURL(qrText, { width: 320, margin: 2, errorCorrectionLevel: 'M' });
      console.log('[auth] login ticket created', ticketData.ticket);
      sendJson(res, 200, {
        ok: true,
        ticket: ticketData.ticket,
        qrText,
        qrDataUrl,
        expiresAt: ticketData.expiresAt,
      });
      return;
    }

    // 网页端轮询票据状态；已授权时写入会话 Cookie
    if (req.method === 'GET' && pathname === '/piano-api/auth/status') {
      const ticket = String(parsed.searchParams.get('ticket') || '');
      if (!validId(ticket, 8, 48)) {
        sendJson(res, 400, { ok: false, error: 'invalid_ticket' });
        return;
      }
      const view = getLoginTicketView(ticket);
      if (!view) {
        sendJson(res, 404, { ok: false, error: 'ticket_not_found' });
        return;
      }
      if (view.status === 'authorized') {
        const tickets = readJsonMap(LOGIN_TICKETS_FILE);
        const sessionToken = tickets[ticket] ? tickets[ticket].sessionToken : '';
        sendJson(res, 200, Object.assign({ ok: true }, view), { 'Set-Cookie': sessionCookie(sessionToken) });
        return;
      }
      sendJson(res, 200, Object.assign({ ok: true }, view));
      return;
    }

    // 眼镜端扫码后上报票据与设备凭证：首次注册，之后登录
    if (req.method === 'POST' && pathname === '/piano-api/auth/authorize') {
      let body = {};
      try {
        body = await readJsonBody(req);
      } catch (error) {
        sendJson(res, 400, { ok: false, error: 'invalid_json' });
        return;
      }
      const ticket = String(body.ticket || '');
      const deviceId = String(body.deviceId || '');
      const deviceToken = String(body.deviceToken || '');
      if (!validId(ticket, 8, 48) || !validId(deviceId, 8, 64) || !validId(deviceToken, 16, 96)) {
        sendJson(res, 400, { ok: false, error: 'invalid_params', message: '登录参数无效' });
        return;
      }
      const result = authorizeDevice(ticket, deviceId, deviceToken);
      console.log(
        '[auth] authorize',
        ticket,
        shortCode('D', deviceId),
        result.status,
        result.body.mode || result.body.error || ''
      );
      sendJson(res, result.status, result.body);
      return;
    }

    if (req.method === 'GET' && pathname === '/piano-api/me') {
      const current = getLoggedInSession(req);
      if (!current) {
        sendJson(res, 401, { ok: false, error: 'unauthorized', message: '未登录' });
        return;
      }
      const user = current.user;
      sendJson(res, 200, {
        ok: true,
        user: {
          userId: user.userId,
          userCode: user.userCode,
          role: user.role,
          deviceId: user.deviceId,
          deviceCode: user.deviceCode,
          createdAt: user.createdAt,
          lastLoginAt: user.lastLoginAt,
        },
      });
      return;
    }

    // 我的空间：需要登录 Cookie
    if (req.method === 'GET' && pathname === '/piano-api/space') {
      const current = getLoggedInSession(req);
      if (!current) {
        sendRedirect(res, '/piano-api/login');
        return;
      }
      const mySongs = library.listByOwner(current.user.deviceId);
      const adminSongs = current.user.role === 'admin' ? library.listAllForAdmin() : [];
      sendHtml(res, 200, spacePageHtml(current.user, mySongs, adminSongs));
      return;
    }

    if (req.method === 'POST' && pathname === '/piano-api/auth/logout') {
      const cookies = parseCookies(req);
      const token = cookies[COOKIE_NAME] || '';
      if (token) {
        const sessions = readJsonMap(WEB_SESSIONS_FILE);
        if (sessions[token]) {
          delete sessions[token];
          writeJsonMap(WEB_SESSIONS_FILE, sessions);
        }
      }
      sendJson(res, 200, { ok: true }, { 'Set-Cookie': clearSessionCookie() });
      return;
    }

    // ==================== 在线曲库（公开） ====================

    // 已发布曲目目录：featured（热门推荐）在前，其余按最近更新排序
    if (req.method === 'GET' && pathname === '/piano-api/catalog') {
      const items = library.listPublished().map(library.publicItem);
      sendJson(res, 200, { ok: true, items: items, updatedAt: Date.now() });
      return;
    }

    // 按曲名搜索已发布曲目
    if (req.method === 'GET' && pathname === '/piano-api/catalog/search') {
      const q = String(parsed.searchParams.get('q') || '').trim().slice(0, 40);
      const items = q ? library.searchPublished(q).map(library.publicItem) : [];
      sendJson(res, 200, { ok: true, q: q, items: items });
      return;
    }

    // 所有用户调用总次数（全局热度）：返回 { 曲目ID: 次数 }
    if (req.method === 'GET' && pathname === '/piano-api/plays') {
      sendJson(res, 200, { ok: true, plays: library.getPlayCounts(), updatedAt: Date.now() });
      return;
    }

    // 上报一次曲目调用（眼镜端进入练习/挑战时调用；服务端累加全局次数）
    if (req.method === 'POST' && pathname === '/piano-api/plays') {
      try {
        const body = await readJsonBody(req, 2048);
        const songId = String(body.songId || '').trim();
        const key = playRateKey(req);
        const now = Date.now();
        if (now - (playThrottle.get(key) || 0) < PLAY_THROTTLE_MS) {
          sendJson(res, 200, { ok: true, throttled: true });
          return;
        }
        const result = library.recordPlay(songId);
        if (!result.ok) {
          sendJson(res, result.status || 400, { ok: false, error: result.error, message: '曲目不存在或参数无效' });
          return;
        }
        playThrottle.set(key, now);
        if (playThrottle.size > 500) {
          for (const [k, t] of playThrottle) {
            if (now - t > 60000) playThrottle.delete(k);
          }
        }
        sendJson(res, 200, { ok: true, id: result.id, playCount: result.playCount });
      } catch (error) {
        sendJson(res, 400, { ok: false, error: 'invalid_body', message: '请求体解析失败' });
      }
      return;
    }

    // 单曲曲谱（仅已发布曲目）
    const publicSongMatch = pathname.match(/^\/piano-api\/songs\/([A-Za-z0-9_-]{6,64})$/);
    if (req.method === 'GET' && publicSongMatch) {
      const song = library.getPublishedSong(publicSongMatch[1]);
      if (!song) {
        sendJson(res, 404, { ok: false, error: 'song_not_found', message: '曲目不存在或未发布' });
        return;
      }
      sendJson(res, 200, { ok: true, song: song });
      return;
    }

    // ==================== 我的曲库（眼镜设备鉴权） ====================

    if (req.method === 'GET' && pathname === '/piano-api/my/songs') {
      const user = getSessionOrDeviceUser(req);
      if (!user) {
        sendJson(res, 401, { ok: false, error: 'unauthorized', message: '请先扫码登录' });
        return;
      }
      const items = library.listByOwner(user.deviceId).map(library.ownerItem);
      sendJson(res, 200, { ok: true, items: items });
      return;
    }

    // 上传 MIDI → 解析为紧凑曲谱（默认待审核，管理员通过后发布）
    if (req.method === 'POST' && pathname === '/piano-api/my/songs') {
      const user = getSessionOrDeviceUser(req);
      if (!user) {
        sendJson(res, 401, { ok: false, error: 'unauthorized', message: '请先扫码登录' });
        return;
      }
      let body = {};
      try {
        body = await readJsonBody(req, 700 * 1024);
      } catch (error) {
        sendJson(res, 400, { ok: false, error: 'invalid_body', message: '请求体过大或格式错误（MIDI 上限约 350KB）' });
        return;
      }
      const dataBase64 = String(body.dataBase64 || '');
      if (!dataBase64) {
        sendJson(res, 400, { ok: false, error: 'missing_file', message: '缺少 MIDI 文件数据' });
        return;
      }
      if (dataBase64.length > 480 * 1024) {
        sendJson(res, 413, { ok: false, error: 'file_too_large', message: '文件过大（上限约 350KB）' });
        return;
      }
      if (library.countByOwner(user.deviceId) >= library.MAX_SONGS_PER_OWNER) {
        sendJson(res, 400, {
          ok: false,
          error: 'too_many_songs',
          message: '我的曲目已达上限（' + library.MAX_SONGS_PER_OWNER + ' 首）',
        });
        return;
      }
      let buffer = null;
      try {
        buffer = Buffer.from(dataBase64, 'base64');
      } catch (error) {
        buffer = null;
      }
      if (!buffer || !buffer.length) {
        sendJson(res, 400, { ok: false, error: 'invalid_file', message: 'MIDI 文件内容无效' });
        return;
      }
      const filename = String(body.filename || '').trim();
      const inputTitle = String(body.title || '').trim().slice(0, 40);
      // 曲名优先级：用户填写 > 文件名去扩展名 > MIDI 轨道名（midi.js 内部兜底）> 未命名曲目
      const fileTitle = filename.replace(/\.[^.]+$/, '').trim().slice(0, 40);
      const parsed = midi.midiToSong(buffer, { title: inputTitle || fileTitle, hand: 'R' });
      if (!parsed.ok) {
        sendJson(res, 400, { ok: false, error: 'invalid_midi', message: parsed.message });
        return;
      }
      const item = library.addUserSong({
        deviceId: user.deviceId,
        userCode: user.userCode,
        filename: String(body.filename || '').trim(),
        song: parsed.song,
      });
      console.log(
        '[library] upload',
        item.id,
        shortCode('D', user.deviceId),
        JSON.stringify({ title: item.title, notes: item.noteCount, bpm: item.bpm })
      );
      sendJson(res, 200, { ok: true, item: library.ownerItem(item) });
      return;
    }

    const mySongMatch = pathname.match(/^\/piano-api\/my\/songs\/([A-Za-z0-9_-]{6,64})$/);
    if (req.method === 'DELETE' && mySongMatch) {
      const user = getSessionOrDeviceUser(req);
      if (!user) {
        sendJson(res, 401, { ok: false, error: 'unauthorized', message: '请先扫码登录' });
        return;
      }
      const result = library.deleteByOwner(mySongMatch[1], user.deviceId);
      if (!result.ok) {
        sendJson(res, result.status, { ok: false, error: 'delete_failed', message: result.message });
        return;
      }
      console.log('[library] delete', mySongMatch[1], shortCode('D', user.deviceId));
      sendJson(res, 200, { ok: true });
      return;
    }

    // ==================== 管理员：曲库审核 ====================

    if (req.method === 'GET' && pathname === '/piano-api/admin/songs') {
      const actor = getAdminActor(req);
      if (!actor) {
        sendJson(res, 403, { ok: false, error: 'forbidden', message: '需要管理员身份' });
        return;
      }
      const items = library.listAllForAdmin().map(library.ownerItem);
      sendJson(res, 200, { ok: true, items: items });
      return;
    }

    const reviewMatch = pathname.match(/^\/piano-api\/admin\/songs\/([A-Za-z0-9_-]{6,64})\/review$/);
    if (req.method === 'POST' && reviewMatch) {
      const actor = getAdminActor(req);
      if (!actor) {
        sendJson(res, 403, { ok: false, error: 'forbidden', message: '需要管理员身份' });
        return;
      }
      let body = {};
      try {
        body = await readJsonBody(req);
      } catch (error) {
        sendJson(res, 400, { ok: false, error: 'invalid_json' });
        return;
      }
      const action = String(body.action || '').trim();
      const note = String(body.note || '').trim().slice(0, 120);
      const result = library.reviewSong(reviewMatch[1], action, note, actor.name);
      if (!result.ok) {
        sendJson(res, result.status || 400, { ok: false, error: 'review_failed', message: result.message });
        return;
      }
      console.log('[library] review', reviewMatch[1], action, 'by', actor.name, '->', result.item.status);
      sendJson(res, 200, { ok: true, item: library.ownerItem(result.item) });
      return;
    }

    // 临时诊断：接收眼镜端前端日志（排查白屏用，后续可移除）
    if (req.method === 'POST' && pathname === '/piano-api/debug') {
      try {
        const buf = await readBody(req, 16 * 1024);
        const text = buf.toString('utf8').trim();
        const file = path.join(DATA_DIR, 'debug-events.jsonl');
        fs.appendFileSync(file, JSON.stringify({ at: new Date().toISOString(), raw: text }) + '\n');
      } catch (error) {
        console.error('[debug] 写入诊断日志失败:', error.message);
      }
      sendJson(res, 200, { ok: true });
      return;
    }

    sendJson(res, 404, { ok: false, error: 'not found' });
  } catch (error) {
    console.error('[piano-api] request failed:', error.message);
    try {
      sendJson(res, 500, { ok: false, error: 'internal error' });
    } catch (e) {
      // 忽略响应失败
    }
  }
});

ensureDirs();
server.listen(PORT, '127.0.0.1', () => {
  console.log('[piano-api] listening on 127.0.0.1:' + PORT);
  console.log('[piano-api] login page: /piano-api/login');
  console.log('[piano-api] admin devices:', Array.from(getAdminDevices()).join(',') || '(none)');
});
