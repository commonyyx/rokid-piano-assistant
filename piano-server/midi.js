'use strict';

/**
 * MIDI（SMF）→ 钢琴助手紧凑曲谱（服务端解析用户上传的 .mid）
 *
 * 纯 Node 实现、无第三方依赖；解析规则与 tools/convert-midi.mjs 保持一致：
 * - 支持格式 0/1，按 PPQ 计算拍位置（不支持 SMPTE 时间格式）
 * - 跳过鼓轨（通道 9），合并所有非鼓音轨（旋律/伴奏/低音拆成多轨的 MIDI 不再丢音符）
 * - 单音化：同一 tick 只保留最高音（主声部）；重叠音截断到下一个音开始
 * - 输出 schema 与眼镜端内置曲目一致：{ id, title, bpm, timeSignature, range, notes }
 */

const MIN_NOTES = 8;
const MAX_NOTES = 2000;
const MAX_BEATS = 4000;
const MIN_BPM = 30;
const MAX_BPM = 240;
const MAX_TITLE_LEN = 40;

function readVarLen(data, state) {
  let value = 0;
  for (let i = 0; i < 4; i++) {
    if (state.pos >= data.length) throw new Error('MIDI 数据不完整（变长字段越界）');
    const b = data[state.pos++];
    value = (value << 7) | (b & 0x7f);
    if ((b & 0x80) === 0) break;
  }
  return value;
}

function parseTrack(buffer, startPos, end) {
  const state = { pos: startPos };
  let tick = 0;
  let runningStatus = 0;
  let lastTick = 0;
  const openNotes = [];
  const notes = [];
  const meta = { tempoUs: null, timeSignature: null, name: '' };

  while (state.pos < end) {
    tick += readVarLen(buffer, state);
    lastTick = tick;
    let status = buffer[state.pos];
    if (status & 0x80) {
      state.pos += 1;
      if (status < 0xf0) runningStatus = status;
    } else {
      status = runningStatus;
      if (!status) throw new Error('MIDI 事件缺少状态字节，文件可能已损坏');
    }

    if (status === 0xff) {
      const type = buffer[state.pos++];
      const len = readVarLen(buffer, state);
      const dataStart = state.pos;
      if (type === 0x51 && len === 3) {
        const us = (buffer[dataStart] << 16) | (buffer[dataStart + 1] << 8) | buffer[dataStart + 2];
        if (meta.tempoUs === null && us > 0) meta.tempoUs = us;
      } else if (type === 0x58 && len >= 2) {
        if (!meta.timeSignature) meta.timeSignature = [buffer[dataStart], Math.pow(2, buffer[dataStart + 1])];
      } else if (type === 0x03) {
        const text = buffer.toString('utf8', dataStart, dataStart + len).trim();
        if (!meta.name && text) meta.name = text;
      }
      state.pos += len;
      continue;
    }
    if (status === 0xf0 || status === 0xf7) {
      const len = readVarLen(buffer, state);
      state.pos += len;
      continue;
    }
    if (status >= 0xf0) {
      state.pos += 1;
      continue;
    }

    const type = status & 0xf0;
    const channel = status & 0x0f;
    if (type === 0x80 || type === 0x90 || type === 0xa0 || type === 0xb0 || type === 0xe0) {
      const d1 = buffer[state.pos++];
      const d2 = buffer[state.pos++];
      if (type === 0x90 && d2 > 0) {
        openNotes.push({ midi: d1, startTick: tick, channel: channel });
      } else if (type === 0x80 || (type === 0x90 && d2 === 0)) {
        for (let i = 0; i < openNotes.length; i++) {
          if (openNotes[i].midi === d1 && openNotes[i].channel === channel) {
            const opened = openNotes.splice(i, 1)[0];
            notes.push({ midi: opened.midi, startTick: opened.startTick, endTick: tick, channel: channel });
            break;
          }
        }
      }
    } else if (type === 0xc0 || type === 0xd0) {
      state.pos += 1;
    }
  }

  // 未显式 Note Off 的音符：在轨道末尾关闭
  for (let i = 0; i < openNotes.length; i++) {
    const n = openNotes[i];
    const endTick = lastTick > n.startTick ? lastTick : n.startTick + 1;
    notes.push({ midi: n.midi, startTick: n.startTick, endTick: endTick, channel: n.channel });
  }
  return { notes: notes, meta: meta };
}

function parseMidi(buffer) {
  if (buffer.length < 14 || buffer.toString('ascii', 0, 4) !== 'MThd') {
    throw new Error('不是有效的 MIDI 文件（缺少 MThd 头）');
  }
  const headerLength = buffer.readUInt32BE(4);
  const format = buffer.readUInt16BE(8);
  const trackCount = buffer.readUInt16BE(10);
  const division = buffer.readUInt16BE(12);
  if (division & 0x8000) throw new Error('暂不支持 SMPTE 时间格式的 MIDI');
  if (!division) throw new Error('MIDI 时间分度无效');

  const tracks = [];
  let pos = 8 + headerLength;
  while (tracks.length < trackCount && pos + 8 <= buffer.length) {
    if (buffer.toString('ascii', pos, pos + 4) !== 'MTrk') {
      pos += 1;
      continue;
    }
    const length = buffer.readUInt32BE(pos + 4);
    const start = pos + 8;
    const end = Math.min(buffer.length, start + length);
    tracks.push(parseTrack(buffer, start, end));
    pos = start + length;
  }
  return { format: format, ppq: division, tracks: tracks };
}

function round4(value) {
  return Math.round(value * 10000) / 10000;
}

function pickTrack(parsed) {
  let trackIndex = -1;
  let bestCount = -1;
  for (let i = 0; i < parsed.tracks.length; i++) {
    let count = 0;
    const notes = parsed.tracks[i].notes;
    for (let j = 0; j < notes.length; j++) {
      if (notes[j].channel !== 9) count += 1;
    }
    if (count > bestCount) {
      bestCount = count;
      trackIndex = i;
    }
  }
  return trackIndex;
}

function clamp(value, min, max) {
  if (value < min) return min;
  if (value > max) return max;
  return value;
}

/**
 * 把 MIDI 字节转换为曲谱
 * @param {Buffer} buffer MIDI 文件内容
 * @param {{ id?: string, title?: string, hand?: string }} options
 * @returns {{ ok: true, song: object } | { ok: false, message: string }}
 */
function midiToSong(buffer, options) {
  try {
    if (!Buffer.isBuffer(buffer) || !buffer.length) return { ok: false, message: '缺少 MIDI 文件内容' };
    const opts = options || {};
    const parsed = parseMidi(buffer);
    if (!parsed.tracks.length) return { ok: false, message: 'MIDI 文件中没有音轨' };

    // metaTrackIndex 仅用于标题/速度/拍号兜底（非鼓音符最多的轨）；音符则合并所有非鼓音轨
    const metaTrackIndex = pickTrack(parsed);
    if (metaTrackIndex < 0) return { ok: false, message: '找不到可用的音轨' };
    const chosen = parsed.tracks[metaTrackIndex];

    const raw = [];
    for (let t = 0; t < parsed.tracks.length; t++) {
      const list = parsed.tracks[t].notes;
      for (let j = 0; j < list.length; j++) {
        if (list[j].channel !== 9) raw.push(list[j]);
      }
    }
    raw.sort((a, b) => a.startTick - b.startTick || b.midi - a.midi);
    if (!raw.length) return { ok: false, message: '音轨中没有可用的旋律音符（鼓轨不支持）' };

    // 单音化：合并多轨后同一起点只保留最高音（主声部）；重叠音截断到下一个音开始
    const mono = [];
    let lastStart = -1;
    for (let i = 0; i < raw.length; i++) {
      if (raw[i].startTick === lastStart) continue;
      mono.push(raw[i]);
      lastStart = raw[i].startTick;
    }
    for (let i = 0; i < mono.length - 1; i++) {
      if (mono[i].endTick > mono[i + 1].startTick) mono[i].endTick = mono[i + 1].startTick;
    }
    if (mono.length > MAX_NOTES) {
      return { ok: false, message: '音符过多（' + mono.length + ' 个，上限 ' + MAX_NOTES + ' 个），建议截取较短片段' };
    }
    if (mono.length < MIN_NOTES) {
      return { ok: false, message: '有效音符太少（' + mono.length + ' 个，至少需要 ' + MIN_NOTES + ' 个）' };
    }

    const ppq = parsed.ppq;
    const hand = opts.hand === 'L' ? 'L' : 'R';
    const notes = [];
    let low = 127;
    let high = 0;
    let totalBeats = 0;
    for (let i = 0; i < mono.length; i++) {
      const n = mono[i];
      const durTicks = Math.max(n.endTick - n.startTick, 1);
      const startBeat = round4(n.startTick / ppq);
      const durBeats = round4(durTicks / ppq);
      notes.push({ midi: n.midi, startBeat: startBeat, durBeats: durBeats, hand: hand });
      if (n.midi < low) low = n.midi;
      if (n.midi > high) high = n.midi;
      const endBeat = startBeat + durBeats;
      if (endBeat > totalBeats) totalBeats = endBeat;
    }
    if (totalBeats > MAX_BEATS) {
      return { ok: false, message: '曲目过长（约 ' + Math.round(totalBeats) + ' 拍，上限 ' + MAX_BEATS + ' 拍）' };
    }

    // 速度与拍号：所选轨优先，其次任意轨的元信息
    let tempoUs = chosen.meta.tempoUs;
    if (tempoUs === null) {
      for (let i = 0; i < parsed.tracks.length; i++) {
        if (parsed.tracks[i].meta.tempoUs !== null) {
          tempoUs = parsed.tracks[i].meta.tempoUs;
          break;
        }
      }
    }
    let timeSignature = chosen.meta.timeSignature;
    if (!timeSignature) {
      for (let i = 0; i < parsed.tracks.length; i++) {
        if (parsed.tracks[i].meta.timeSignature) {
          timeSignature = parsed.tracks[i].meta.timeSignature;
          break;
        }
      }
    }
    if (!timeSignature || !Number.isFinite(Number(timeSignature[0])) || Number(timeSignature[0]) < 1 || Number(timeSignature[0]) > 16) {
      timeSignature = [4, 4];
    } else {
      timeSignature = [Number(timeSignature[0]), Number(timeSignature[1]) || 4];
    }
    const rawBpm = tempoUs ? 60000000 / tempoUs : 120;
    const bpm = Math.round(clamp(rawBpm, MIN_BPM, MAX_BPM));

    let title = typeof opts.title === 'string' ? opts.title.trim().slice(0, MAX_TITLE_LEN) : '';
    if (!title) title = (chosen.meta.name || '').trim().slice(0, MAX_TITLE_LEN) || '未命名曲目';

    const song = {
      id: typeof opts.id === 'string' && opts.id ? opts.id : 'online',
      title: title,
      bpm: bpm,
      timeSignature: timeSignature,
      range: { low: low, high: high },
      notes: notes,
    };
    return { ok: true, song: song };
  } catch (error) {
    return { ok: false, message: 'MIDI 解析失败：' + (error && error.message ? error.message : String(error)) };
  }
}

module.exports = {
  midiToSong: midiToSong,
  parseMidi: parseMidi,
};
