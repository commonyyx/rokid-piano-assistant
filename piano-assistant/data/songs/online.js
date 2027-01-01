// 在线曲库客户端：目录、搜索、单曲与「我的曲库」拉取
// 目录摘要缓存：piano.catalog.v1（离线兜底展示）；单曲曲谱缓存：piano.songCache.v3（store.js 维护，LRU 30 首）
import { normalizeSong, saveOnlineSong } from './store.js';

const API_BASE = 'https://www.commonmind.wang/piano-api';
const CATALOG_KEY = 'piano.catalog.v1';
const PLAYS_KEY = 'piano.playCounts.v1';
const STORAGE_DEVICE_ID = 'piano.deviceId.v1';
const STORAGE_DEVICE = 'piano.device.v1';
const REQUEST_TIMEOUT_MS = 6000;
const MAX_ITEMS = 200;

function readRaw(key) {
  try {
    return localStorage.getItem(key) || '';
  } catch (error) {
    return '';
  }
}

function writeRaw(key, value) {
  try {
    localStorage.setItem(key, value);
    return true;
  } catch (error) {
    return false;
  }
}

// 眼镜设备凭证（与扫码登录页共用 localStorage）；未登录返回 null
export function getDeviceAuth() {
  const deviceId = readRaw(STORAGE_DEVICE_ID);
  if (!/^dev_[0-9a-f]{16}$/.test(deviceId)) return null;
  const raw = readRaw(STORAGE_DEVICE);
  if (!raw) return null;
  try {
    const info = JSON.parse(raw);
    if (!info || info.deviceId !== deviceId) return null;
    if (!/^dt_[0-9a-f]{16,48}$/.test(String(info.deviceToken || ''))) return null;
    return { deviceId: deviceId, deviceToken: String(info.deviceToken), userCode: info.userCode || '' };
  } catch (error) {
    return null;
  }
}

// 只保留合法字段，避免把异常数据写进缓存或列表
function sanitizeItem(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const id = typeof raw.id === 'string' ? raw.id : '';
  if (!/^[A-Za-z0-9_-]{6,64}$/.test(id)) return null;
  return {
    id: id,
    title: typeof raw.title === 'string' && raw.title.trim() ? raw.title.trim().slice(0, 40) : '未命名曲目',
    bpm: Number(raw.bpm) || 100,
    totalBeats: Number(raw.totalBeats) || 0,
    timeSignature: Array.isArray(raw.timeSignature) ? raw.timeSignature.map(Number).slice(0, 2) : [4, 4],
    range:
      raw.range && typeof raw.range === 'object'
        ? { low: Number(raw.range.low) || 0, high: Number(raw.range.high) || 0 }
        : { low: 0, high: 0 },
    noteCount: Number(raw.noteCount) || 0,
    measures: Number(raw.measures) || 0,
    summary: typeof raw.summary === 'string' ? raw.summary.slice(0, 60) : '',
    featured: Boolean(raw.featured),
    status: typeof raw.status === 'string' ? raw.status : 'published',
    reviewNote: typeof raw.reviewNote === 'string' ? raw.reviewNote.slice(0, 120) : '',
    createdAt: Number(raw.createdAt) || 0,
  };
}

function requestJson(path, options) {
  return new Promise((resolve, reject) => {
    if (typeof fetch !== 'function') {
      reject(new Error('当前环境不支持网络请求'));
      return;
    }
    let settled = false;
    let timer = null;
    let controller = null;
    try {
      if (typeof AbortController !== 'undefined') controller = new AbortController();
    } catch (error) {
      controller = null;
    }
    timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        if (controller) controller.abort();
      } catch (error) {
        // 忽略中止失败
      }
      reject(new Error('请求超时'));
    }, REQUEST_TIMEOUT_MS);
    const finish = (fn, value) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      fn(value);
    };
    const opts = Object.assign({ method: 'GET' }, options || {});
    if (controller) opts.signal = controller.signal;
    fetch(API_BASE + path, opts)
      .then((response) =>
        response
          .json()
          .catch(() => null)
          .then((data) => ({ response: response, data: data }))
      )
      .then((result) => {
        const response = result.response;
        const data = result.data;
        if (!response.ok || !data || !data.ok) {
          const error = new Error(data && data.message ? data.message : 'HTTP ' + response.status);
          error.status = response.status;
          finish(reject, error);
          return;
        }
        finish(resolve, data);
      })
      .catch((error) => finish(reject, error));
  });
}

function normalizeItems(rawList) {
  const items = [];
  if (!Array.isArray(rawList)) return items;
  for (let i = 0; i < rawList.length && items.length < MAX_ITEMS; i++) {
    const item = sanitizeItem(rawList[i]);
    if (item) items.push(item);
  }
  return items;
}

export function loadCatalogCache() {
  const raw = readRaw(CATALOG_KEY);
  if (!raw) return [];
  try {
    return normalizeItems(JSON.parse(raw));
  } catch (error) {
    return [];
  }
}

function saveCatalogCache(items) {
  writeRaw(CATALOG_KEY, JSON.stringify(items.slice(0, MAX_ITEMS)));
}

// 拉取在线曲库目录（已发布曲目，推荐在前），成功后写入本地目录缓存
export async function fetchCatalog() {
  const data = await requestJson('/catalog');
  const items = normalizeItems(data.items);
  saveCatalogCache(items);
  return items;
}

// 曲目全局调用次数（所有用户总次数）：对象 { 曲目ID: 次数 }
function normalizePlays(raw) {
  const out = {};
  if (!raw || typeof raw !== 'object') return out;
  const keys = Object.keys(raw);
  for (let i = 0; i < keys.length && i < 500; i++) {
    const id = keys[i];
    if (!/^[A-Za-z0-9_-]{6,64}$/.test(id)) continue;
    const count = Math.max(0, Math.floor(Number(raw[id]) || 0));
    if (count > 0) out[id] = count;
  }
  return out;
}

export function loadPlayCountsCache() {
  const raw = readRaw(PLAYS_KEY);
  if (!raw) return {};
  try {
    return normalizePlays(JSON.parse(raw));
  } catch (error) {
    return {};
  }
}

export async function fetchPlayCounts() {
  const data = await requestJson('/plays');
  const plays = normalizePlays(data.plays);
  writeRaw(PLAYS_KEY, JSON.stringify(plays));
  return plays;
}

// 上报一次曲目调用（进入练习/挑战时触发，服务端累加所有用户的总次数；失败静默不影响练习）
export function reportSongPlay(songId) {
  const id = String(songId || '').trim();
  if (!id) return Promise.resolve(false);
  const auth = getDeviceAuth();
  const headers = { 'Content-Type': 'application/json' };
  if (auth) {
    headers['X-Piano-Device'] = auth.deviceId;
    headers['X-Piano-Token'] = auth.deviceToken;
  }
  return requestJson('/plays', {
    method: 'POST',
    headers: headers,
    body: JSON.stringify({ songId: id }),
  })
    .then(() => true)
    .catch((error) => {
      console.warn('[Online] report play failed', error && error.message ? error.message : error);
      return false;
    });
}

// 在线搜索已发布曲目
export async function searchCatalog(keyword) {
  const q = String(keyword || '').trim().slice(0, 40);
  if (!q) return [];
  const data = await requestJson('/catalog/search?q=' + encodeURIComponent(q));
  const items = normalizeItems(data.items);
  for (let i = 0; i < items.length; i++) items[i].status = 'published';
  return items;
}

// 拉取单曲曲谱并写入本地在线缓存（LRU 由 store.js 维护）
export async function fetchSongDetail(id) {
  const data = await requestJson('/songs/' + encodeURIComponent(id));
  const song = normalizeSong(data.song);
  if (!song) throw new Error('曲谱数据无效');
  const cached = saveOnlineSong(song);
  return cached || song;
}

// 拉取当前登录设备的「我的曲库」（需先在眼镜端扫码登录）
export async function fetchMySongs() {
  const auth = getDeviceAuth();
  if (!auth) {
    const error = new Error('请先在眼镜端扫码登录');
    error.status = 401;
    throw error;
  }
  const data = await requestJson('/my/songs', {
    headers: { 'X-Piano-Device': auth.deviceId, 'X-Piano-Token': auth.deviceToken },
  });
  return normalizeItems(data.items);
}
