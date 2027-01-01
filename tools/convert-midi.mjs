// MIDI (SMF) → AIUI 曲谱 JS 模块转换脚本（Node 运行，不打包进 .aix）
// 用法：
//   node tools/convert-midi.mjs <input.mid> [--id <id>] [--title <标题>] [--out <输出路径>]
// 可选参数：
//   --track <n>   指定音轨下标（从 0 开始；默认自动选非鼓轨中音符最多的一条）
//   --bpm <n>     覆盖 MIDI 内的速度
//   --hand <R|L>  写入 hand 字段（默认 R）
//   --poly        保留同时发声的全部音符（默认单音化：同一起点只保留最高音，重叠音截断到下一音）

import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { basename, dirname, extname, join } from 'node:path';

function readVarLen(data, state) {
  let value = 0;
  for (let i = 0; i < 4; i++) {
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
        if (meta.tempoUs === null) meta.tempoUs = us;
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
      // 其他系统消息（F1–FE），不在 SMF 常见范围内，跳过单字节数据
      state.pos += 1;
      continue;
    }

    const type = status & 0xf0;
    const channel = status & 0x0f;
    if (type === 0x80 || type === 0x90 || type === 0xa0 || type === 0xb0 || type === 0xe0) {
      const d1 = buffer[state.pos++];
      const d2 = buffer[state.pos++];
      if (type === 0x90 && d2 > 0) {
        openNotes.push({ midi: d1, startTick: tick, channel });
      } else if (type === 0x80 || (type === 0x90 && d2 === 0)) {
        for (let i = 0; i < openNotes.length; i++) {
          if (openNotes[i].midi === d1 && openNotes[i].channel === channel) {
            const opened = openNotes.splice(i, 1)[0];
            notes.push({ midi: opened.midi, startTick: opened.startTick, endTick: tick, channel });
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
    notes.push({ midi: n.midi, startTick: n.startTick, endTick, channel: n.channel });
  }
  return { notes, meta };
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
  return { format, ppq: division, tracks };
}

function round4(value) {
  return Math.round(value * 10000) / 10000;
}

function parseArgs(argv) {
  const args = { poly: false, track: null, bpm: null, hand: 'R', id: null, title: null, out: null, input: null };
  for (let i = 0; i < argv.length; i++) {
    const token = argv[i];
    if (token === '--poly') args.poly = true;
    else if (token === '--track') args.track = Number(argv[++i]);
    else if (token === '--bpm') args.bpm = Number(argv[++i]);
    else if (token === '--hand') args.hand = String(argv[++i] || 'R');
    else if (token === '--id') args.id = String(argv[++i] || '');
    else if (token === '--title') args.title = String(argv[++i] || '');
    else if (token === '--out') args.out = String(argv[++i] || '');
    else if (!args.input) args.input = token;
    else throw new Error('未知参数：' + token);
  }
  if (!args.input) throw new Error('缺少输入 MIDI 文件路径');
  return args;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const buffer = readFileSync(args.input);
  const parsed = parseMidi(buffer);

  // 默认合并全部非鼓音轨；指定 --track 时只用该轨。
  // metaTrackIndex 用于标题/速度/拍号兜底（非鼓音符最多的一条）
  let metaTrackIndex = -1;
  let bestCount = -1;
  for (let i = 0; i < parsed.tracks.length; i++) {
    let count = 0;
    for (const n of parsed.tracks[i].notes) if (n.channel !== 9) count += 1;
    if (count > bestCount) {
      bestCount = count;
      metaTrackIndex = i;
    }
  }
  let trackIndex = Number.isInteger(args.track) ? args.track : metaTrackIndex;
  if (trackIndex < 0 || trackIndex >= parsed.tracks.length) {
    throw new Error('找不到可用的音轨（共 ' + parsed.tracks.length + ' 条）');
  }
  const chosen = parsed.tracks[trackIndex];

  // 同一 tick 的音符按音高降序，便于单音化时保留最高音
  let raw = [];
  if (Number.isInteger(args.track)) {
    raw = chosen.notes.filter((n) => n.channel !== 9).slice();
  } else {
    for (const t of parsed.tracks) {
      for (const n of t.notes) if (n.channel !== 9) raw.push(n);
    }
  }
  raw.sort((a, b) => a.startTick - b.startTick || b.midi - a.midi);
  if (!raw.length) throw new Error('音轨 ' + trackIndex + ' 中没有非鼓音符');

  if (!args.poly) {
    // 单音化：同一起点只保留最高音；重叠音截断到下一个音开始
    const mono = [];
    let lastStart = -1;
    for (const n of raw) {
      if (n.startTick === lastStart) continue;
      mono.push(n);
      lastStart = n.startTick;
    }
    for (let i = 0; i < mono.length - 1; i++) {
      if (mono[i].endTick > mono[i + 1].startTick) mono[i].endTick = mono[i + 1].startTick;
    }
    raw = mono;
  }

  const ppq = parsed.ppq;
  const notes = raw.map((n) => {
    const durTicks = Math.max(n.endTick - n.startTick, 1);
    const note = { midi: n.midi, startBeat: round4(n.startTick / ppq), durBeats: round4(durTicks / ppq) };
    if (args.hand) note.hand = args.hand;
    return note;
  });

  // 速度与拍号：所选轨优先，其次任意轨的元信息
  let tempoUs = chosen.meta.tempoUs;
  if (tempoUs === null) {
    for (const t of parsed.tracks) {
      if (t.meta.tempoUs !== null) {
        tempoUs = t.meta.tempoUs;
        break;
      }
    }
  }
  let timeSignature = chosen.meta.timeSignature;
  if (!timeSignature) {
    for (const t of parsed.tracks) {
      if (t.meta.timeSignature) {
        timeSignature = t.meta.timeSignature;
        break;
      }
    }
  }
  const bpm = Number.isFinite(args.bpm) && args.bpm > 0 ? Math.round(args.bpm) : tempoUs ? Math.round(60000000 / tempoUs) : 120;
  if (!timeSignature) timeSignature = [4, 4];

  let low = 127;
  let high = 0;
  for (const n of notes) {
    if (n.midi < low) low = n.midi;
    if (n.midi > high) high = n.midi;
  }

  const id = args.id || basename(args.input, extname(args.input)).toLowerCase().replace(/[^a-z0-9-]+/g, '-');
  const title = args.title || id;
  const outPath = args.out || join('data', 'songs', id + '.js');
  const song = { id, title, bpm, timeSignature, range: { low, high }, notes };

  const header =
    '// 由 tools/convert-midi.mjs 从 ' + basename(args.input) + ' 生成\n' +
    '// 音轨 ' + trackIndex + '，单音化：' + (!args.poly) + '；如为版权曲目请先确认授权\n';
  const content = header + 'export default ' + JSON.stringify(song, null, 2) + ';\n';
  mkdirSync(dirname(outPath), { recursive: true });
  writeFileSync(outPath, content, 'utf8');

  console.log('已生成：' + outPath);
  console.log(
    '音轨 ' + trackIndex + ' / 共 ' + parsed.tracks.length + ' 条；音符 ' + notes.length +
      ' 个；bpm ' + bpm + '；拍号 ' + timeSignature[0] + '/' + timeSignature[1] +
      '；音域 ' + low + '–' + high + '（MIDI）；总拍数 ' +
      round4(notes.reduce((max, n) => Math.max(max, n.startBeat + n.durBeats), 0))
  );
}

try {
  main();
} catch (error) {
  console.error('转换失败：' + (error && error.message ? error.message : error));
  process.exitCode = 1;
}
