// 曲库存储：内置曲目 + 用户自定义曲谱 + 在线曲库单曲缓存（LRU）
import { SONGS } from './index.js';

const CUSTOM_KEY = 'piano.customSongs.v1';
// 升级为 v3：旧版缓存的在线曲谱可能带旧解析结果或旧标题（如服务端改过曲名），自动失效并按需重新拉取
const ONLINE_CACHE_KEY = 'piano.songCache.v3';
const ONLINE_CACHE_LIMIT = 30;
const ID_PATTERN = /^[a-z0-9-_]+$/;

function isFiniteNumber(value) {
  return typeof value === 'number' && Number.isFinite(value);
}

// 校验并规范化一首曲谱；结构不合法返回 null（用于内置与自定义曲谱）
export function normalizeSong(raw) {
  if (!raw || typeof raw !== 'object') return null;
  if (!Array.isArray(raw.notes) || raw.notes.length === 0 || raw.notes.length > 2000) return null;

  const notes = [];
  for (let i = 0; i < raw.notes.length; i++) {
    const n = raw.notes[i];
    if (!n || typeof n !== 'object') continue;
    const midi = Math.round(Number(n.midi));
    const startBeat = Number(n.startBeat);
    const durBeats = Number(n.durBeats);
    if (!isFiniteNumber(midi) || midi < 0 || midi > 127) return null;
    if (!isFiniteNumber(startBeat) || startBeat < 0 || startBeat > 100000) return null;
    if (!isFiniteNumber(durBeats) || durBeats <= 0 || durBeats > 64) return null;
    const note = { midi, startBeat, durBeats };
    if (n.hand === 'L' || n.hand === 'R') note.hand = n.hand;
    if (isFiniteNumber(Number(n.finger)) && Number(n.finger) >= 1 && Number(n.finger) <= 5) {
      note.finger = Math.round(Number(n.finger));
    }
    notes.push(note);
  }
  if (!notes.length) return null;
  notes.sort((a, b) => a.startBeat - b.startBeat || a.midi - b.midi);

  const title = typeof raw.title === 'string' && raw.title.trim() ? raw.title.trim().slice(0, 40) : '未命名曲目';
  let id = typeof raw.id === 'string' ? raw.id.trim().toLowerCase() : '';
  if (!id || !ID_PATTERN.test(id)) id = 'custom-' + Math.random().toString(36).slice(2, 8);

  const ts = raw.timeSignature;
  const timeSignature =
    Array.isArray(ts) && ts.length === 2 && Number(ts[0]) >= 1 && Number(ts[0]) <= 16 && Number(ts[1]) >= 1
      ? [Number(ts[0]), Number(ts[1])]
      : [4, 4];
  const bpmValue = Number(raw.bpm);
  const bpm = isFiniteNumber(bpmValue) && bpmValue >= 30 && bpmValue <= 240 ? Math.round(bpmValue) : 100;

  let low = 127;
  let high = 0;
  for (let i = 0; i < notes.length; i++) {
    if (notes[i].midi < low) low = notes[i].midi;
    if (notes[i].midi > high) high = notes[i].midi;
  }
  return { id, title, bpm, timeSignature, range: { low, high }, notes };
}

export function getBuiltinSongs() {
  return SONGS;
}

export function getCustomSongs() {
  try {
    if (typeof localStorage === 'undefined') return [];
    const text = localStorage.getItem(CUSTOM_KEY);
    if (!text) return [];
    const rawList = JSON.parse(text);
    if (!Array.isArray(rawList)) return [];
    const out = [];
    for (let i = 0; i < rawList.length; i++) {
      const song = normalizeSong(rawList[i]);
      if (song) out.push(song);
    }
    return out;
  } catch (error) {
    console.warn('[Piano] 读取自定义曲谱失败', error && error.message ? error.message : error);
    return [];
  }
}

function readOnlineEntries() {
  try {
    if (typeof localStorage === 'undefined') return [];
    const text = localStorage.getItem(ONLINE_CACHE_KEY);
    if (!text) return [];
    const rawList = JSON.parse(text);
    if (!Array.isArray(rawList)) return [];
    const out = [];
    for (let i = 0; i < rawList.length; i++) {
      const entry = rawList[i];
      if (!entry || !entry.song) continue;
      const song = normalizeSong(entry.song);
      if (song) out.push({ song: song, savedAt: Number(entry.savedAt) || 0 });
    }
    return out;
  } catch (error) {
    console.warn('[Piano] 读取在线曲库缓存失败', error && error.message ? error.message : error);
    return [];
  }
}

// 已缓存的在线曲目（完整曲谱，用于离线练习与搜索）
export function getOnlineSongs() {
  const entries = readOnlineEntries();
  const songs = [];
  for (let i = 0; i < entries.length; i++) songs.push(entries[i].song);
  return songs;
}

// 写入在线曲目缓存（同 id 覆盖并置顶；超过上限淘汰最久未用的）
export function saveOnlineSong(raw) {
  const song = normalizeSong(raw);
  if (!song) return null;
  try {
    const entries = readOnlineEntries().filter((entry) => entry.song.id !== song.id);
    entries.unshift({ song: song, savedAt: Date.now() });
    while (entries.length > ONLINE_CACHE_LIMIT) entries.pop();
    localStorage.setItem(ONLINE_CACHE_KEY, JSON.stringify(entries));
    return song;
  } catch (error) {
    console.warn('[Piano] 保存在线曲目缓存失败', error && error.message ? error.message : error);
    return null;
  }
}

export function getSongById(id) {
  if (!id) return null;
  const builtin = getBuiltinSongs();
  for (let i = 0; i < builtin.length; i++) {
    if (builtin[i].id === id) return builtin[i];
  }
  const custom = getCustomSongs();
  for (let i = 0; i < custom.length; i++) {
    if (custom[i].id === id) return custom[i];
  }
  const online = getOnlineSongs();
  for (let i = 0; i < online.length; i++) {
    if (online[i].id === id) return online[i];
  }
  return null;
}

// 本地自定义曲谱（离线导入/调试写入）；写入后列表即可看到
export function saveCustomSong(raw) {
  const song = normalizeSong(raw);
  if (!song) return null;
  try {
    const existing = getCustomSongs().filter((item) => item.id !== song.id);
    existing.push(song);
    localStorage.setItem(CUSTOM_KEY, JSON.stringify(existing));
    return song;
  } catch (error) {
    console.warn('[Piano] 保存自定义曲谱失败', error && error.message ? error.message : error);
    return null;
  }
}

export function removeCustomSong(id) {
  try {
    const remaining = getCustomSongs().filter((item) => item.id !== id);
    localStorage.setItem(CUSTOM_KEY, JSON.stringify(remaining));
    return true;
  } catch (error) {
    console.warn('[Piano] 删除自定义曲谱失败', error && error.message ? error.message : error);
    return false;
  }
}
