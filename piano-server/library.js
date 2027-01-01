'use strict';

/**
 * 在线曲库数据层
 *
 * - 曲目目录：data/library.json（元数据 + 审核状态）
 * - 单曲曲谱：data/songs/<id>.json（与眼镜端内置曲目一致的紧凑 schema）
 * - 状态流转：pending（待审核）→ published（已发布）或 rejected（已拒绝）；
 *   published 可再设 featured（热门推荐）或下架（rejected）
 */

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const BASE_DIR = __dirname;
const DATA_DIR = path.join(BASE_DIR, 'data');
const LIBRARY_FILE = path.join(DATA_DIR, 'library.json');
const SONGS_DIR = path.join(DATA_DIR, 'songs');
const SONGS_FILE_PATTERN = /^[A-Za-z0-9_-]{6,64}$/;

const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
const MAX_SONGS_PER_OWNER = 50;
const SEARCH_LIMIT = 20;
const PLAY_ID_PATTERN = /^[A-Za-z0-9_-]{6,64}$/;
// 内置曲目 ID：也允许上报调用次数（眼镜端内置曲目不在 songs 里）
const BUILTIN_SONG_IDS = { twinkle: true, 'ode-to-joy': true, 'frere-jacques': true, 'mary-lamb': true };

function ensureDirs() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  fs.mkdirSync(SONGS_DIR, { recursive: true });
  if (!fs.existsSync(LIBRARY_FILE)) {
    fs.writeFileSync(LIBRARY_FILE, JSON.stringify({ songs: {}, plays: {} }, null, 2), { mode: 0o600 });
  }
}

function loadLibrary() {
  ensureDirs();
  try {
    const text = fs.readFileSync(LIBRARY_FILE, 'utf8');
    const parsed = JSON.parse(text);
    if (parsed && typeof parsed === 'object' && parsed.songs && typeof parsed.songs === 'object') {
      if (!parsed.plays || typeof parsed.plays !== 'object' || Array.isArray(parsed.plays)) parsed.plays = {};
      return parsed;
    }
  } catch (error) {
    console.error('[library] 读取曲库目录失败:', error.message);
  }
  return { songs: {}, plays: {} };
}

function saveLibrary(lib) {
  ensureDirs();
  const tmp = LIBRARY_FILE + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(lib, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, LIBRARY_FILE);
}

function noteName(midi) {
  const rounded = Math.round(Number(midi));
  if (!Number.isFinite(rounded)) return '--';
  const name = NOTE_NAMES[((rounded % 12) + 12) % 12];
  const octave = Math.floor(rounded / 12) - 1;
  return name + octave;
}

function summaryOf(item) {
  if (!item || !item.range) return '';
  return (
    item.noteCount + ' 音 · ' + item.measures + ' 小节 · ' + noteName(item.range.low) + '–' + noteName(item.range.high)
  );
}

// 对外公开字段（catalog / 搜索 / 我的曲目共用）
function publicItem(item) {
  return {
    id: item.id,
    title: item.title,
    bpm: item.bpm,
    timeSignature: item.timeSignature,
    range: item.range,
    noteCount: item.noteCount,
    totalBeats: item.totalBeats,
    measures: item.measures,
    featured: Boolean(item.featured),
    summary: summaryOf(item),
    ownerUserCode: item.ownerUserCode || '',
    createdAt: item.createdAt,
    updatedAt: item.updatedAt,
  };
}

function ownerItem(item) {
  return Object.assign(publicItem(item), {
    status: item.status,
    reviewNote: item.reviewNote || '',
    filename: item.filename || '',
  });
}

// 搜索归一化：只保留字母、数字与中文，忽略大小写与标点
function searchKey(text) {
  const src = String(text || '').toLowerCase();
  let out = '';
  for (let i = 0; i < src.length; i++) {
    const code = src.charCodeAt(i);
    const isDigit = code >= 48 && code <= 57;
    const isLatin = code >= 65 && code <= 90;
    const isCjk = code >= 0x4e00 && code <= 0x9fff;
    if (isDigit || isLatin || isCjk) out += src.charAt(i);
  }
  return out;
}

function listPublished() {
  const lib = loadLibrary();
  const items = [];
  for (const id of Object.keys(lib.songs)) {
    const item = lib.songs[id];
    if (item && item.status === 'published') items.push(item);
  }
  items.sort((a, b) => (b.featured ? 1 : 0) - (a.featured ? 1 : 0) || (b.updatedAt || 0) - (a.updatedAt || 0));
  return items;
}

function searchPublished(query) {
  const key = searchKey(query);
  if (!key) return [];
  const out = [];
  const items = listPublished();
  for (let i = 0; i < items.length && out.length < SEARCH_LIMIT; i++) {
    const item = items[i];
    if (searchKey(item.title).indexOf(key) !== -1) out.push(item);
  }
  return out;
}

function songFilePath(id) {
  if (!SONGS_FILE_PATTERN.test(String(id || ''))) return null;
  return path.join(SONGS_DIR, id + '.json');
}

function readSongFile(id) {
  const file = songFilePath(id);
  if (!file || !fs.existsSync(file)) return null;
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (error) {
    console.error('[library] 读取曲谱文件失败:', id, error.message);
    return null;
  }
}

function writeSongFile(id, song) {
  const file = songFilePath(id);
  if (!file) throw new Error('曲目 ID 非法');
  ensureDirs();
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(song), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

function getPublishedSong(id) {
  const lib = loadLibrary();
  const item = lib.songs[id];
  if (!item || item.status !== 'published') return null;
  return readSongFile(id);
}

function listByOwner(deviceId) {
  const lib = loadLibrary();
  const items = [];
  for (const id of Object.keys(lib.songs)) {
    const item = lib.songs[id];
    if (item && item.ownerDeviceId === deviceId) items.push(item);
  }
  items.sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
  return items;
}

function countByOwner(deviceId) {
  return listByOwner(deviceId).length;
}

function listAllForAdmin() {
  const lib = loadLibrary();
  const items = [];
  for (const id of Object.keys(lib.songs)) {
    const item = lib.songs[id];
    if (item) items.push(item);
  }
  items.sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
  return items;
}

function generateId() {
  return 'u_' + crypto.randomBytes(4).toString('hex');
}

/**
 * 新增用户上传曲目（默认待审核）
 * @param {{ deviceId: string, userCode: string, filename: string, song: object }} input
 */
function addUserSong(input) {
  const lib = loadLibrary();
  let id = generateId();
  while (lib.songs[id] || fs.existsSync(path.join(SONGS_DIR, id + '.json'))) id = generateId();

  const song = input.song;
  const notes = Array.isArray(song.notes) ? song.notes : [];
  let totalBeats = 0;
  let low = 127;
  let high = 0;
  for (let i = 0; i < notes.length; i++) {
    const n = notes[i];
    if (n.midi < low) low = n.midi;
    if (n.midi > high) high = n.midi;
    const end = n.startBeat + n.durBeats;
    if (end > totalBeats) totalBeats = end;
  }
  const beatsPerBar = song.timeSignature && song.timeSignature[0] ? Number(song.timeSignature[0]) : 4;
  const storedSong = {
    id: id,
    title: song.title,
    bpm: song.bpm,
    timeSignature: song.timeSignature,
    range: { low: low, high: high },
    notes: notes,
  };
  writeSongFile(id, storedSong);

  const now = Date.now();
  const item = {
    id: id,
    title: storedSong.title,
    bpm: storedSong.bpm,
    timeSignature: storedSong.timeSignature,
    range: storedSong.range,
    noteCount: notes.length,
    totalBeats: Math.round(totalBeats * 10000) / 10000,
    measures: Math.ceil(totalBeats / beatsPerBar),
    status: 'pending',
    featured: false,
    ownerDeviceId: input.deviceId,
    ownerUserCode: input.userCode || '',
    filename: String(input.filename || '').slice(0, 80),
    reviewNote: '',
    createdAt: now,
    updatedAt: now,
    reviewedAt: 0,
    reviewedBy: '',
  };
  lib.songs[id] = item;
  saveLibrary(lib);
  return item;
}

// 删除自己的曲目（连同曲谱文件）
function deleteByOwner(id, deviceId) {
  const lib = loadLibrary();
  const item = lib.songs[id];
  if (!item) return { ok: false, status: 404, message: '曲目不存在' };
  if (item.ownerDeviceId !== deviceId) return { ok: false, status: 403, message: '只能删除自己的曲目' };
  delete lib.songs[id];
  if (lib.plays) delete lib.plays[id];
  saveLibrary(lib);
  const file = songFilePath(id);
  try {
    if (file && fs.existsSync(file)) fs.unlinkSync(file);
  } catch (error) {
    console.error('[library] 删除曲谱文件失败:', id, error.message);
  }
  return { ok: true };
}

/**
 * 管理员审核 / 推荐操作
 * @param {string} id 曲目 ID
 * @param {string} action approve | reject | feature | unfeature
 * @param {string} note 拒绝/下架原因
 * @param {string} reviewer 审核人（设备码或用户编号）
 */
function reviewSong(id, action, note, reviewer) {
  const lib = loadLibrary();
  const item = lib.songs[id];
  if (!item) return { ok: false, status: 404, message: '曲目不存在' };
  const now = Date.now();
  if (action === 'approve') {
    if (!readSongFile(id)) return { ok: false, status: 409, message: '曲谱文件缺失，无法发布' };
    item.status = 'published';
    item.reviewNote = '';
    item.reviewedAt = now;
    item.reviewedBy = reviewer || '';
    item.updatedAt = now;
  } else if (action === 'reject') {
    item.status = 'rejected';
    item.featured = false;
    item.reviewNote = String(note || '').trim().slice(0, 120) || '未通过审核';
    item.reviewedAt = now;
    item.reviewedBy = reviewer || '';
    item.updatedAt = now;
  } else if (action === 'feature') {
    if (item.status !== 'published') return { ok: false, status: 409, message: '只有已发布的曲目可以设为推荐' };
    item.featured = true;
    item.updatedAt = now;
  } else if (action === 'unfeature') {
    item.featured = false;
    item.updatedAt = now;
  } else {
    return { ok: false, status: 400, message: '不支持的审核操作' };
  }
  lib.songs[id] = item;
  saveLibrary(lib);
  return { ok: true, item: item };
}

// 所有用户调用总次数（全局）：返回 { [songId]: count }
function getPlayCounts() {
  const lib = loadLibrary();
  const out = {};
  for (const id of Object.keys(lib.plays)) {
    const count = Math.max(0, Math.floor(Number(lib.plays[id]) || 0));
    if (count > 0) out[id] = count;
  }
  return out;
}

// 记录一次曲目调用（全局累加）；仅接受内置曲目或已存在的曲目 ID
function recordPlay(songId) {
  const id = String(songId || '').trim();
  if (!PLAY_ID_PATTERN.test(id)) return { ok: false, status: 400, error: 'invalid_song' };
  const lib = loadLibrary();
  const exists = Boolean(lib.songs[id]) || Boolean(BUILTIN_SONG_IDS[id]);
  if (!exists) return { ok: false, status: 404, error: 'song_not_found' };
  const next = Math.max(0, Math.floor(Number(lib.plays[id]) || 0)) + 1;
  lib.plays[id] = next;
  saveLibrary(lib);
  return { ok: true, id: id, playCount: next };
}

module.exports = {
  MAX_SONGS_PER_OWNER: MAX_SONGS_PER_OWNER,
  loadLibrary: loadLibrary,
  publicItem: publicItem,
  ownerItem: ownerItem,
  summaryOf: summaryOf,
  listPublished: listPublished,
  searchPublished: searchPublished,
  getPublishedSong: getPublishedSong,
  listByOwner: listByOwner,
  countByOwner: countByOwner,
  listAllForAdmin: listAllForAdmin,
  addUserSong: addUserSong,
  deleteByOwner: deleteByOwner,
  reviewSong: reviewSong,
  getPlayCounts: getPlayCounts,
  recordPlay: recordPlay,
};
