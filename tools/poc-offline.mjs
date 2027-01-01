// Phase A1 离线验证脚本：合成钢琴类音色 → YIN 音高检测 → 谱面跟随
// 用途：在电脑上先用可复现的合成音频验证算法正确性与延迟量级，再上真机测采集与算力
// 运行：node tools/poc-offline.mjs（不打包进 .aix）

import { detectPitch, midiToFrequency, noteName } from '../lib/pitch-detector.js';
import { createFollower } from '../lib/score-follower.js';
import pocScore from '../data/poc-score.js';

const HOP_MS = 30; // 与练习页轮询间隔保持一致（已由 50ms 降到 30ms 以降延迟）
const DETECT_OPTIONS = { minFrequency: 130, maxFrequency: 2100 };
// 与练习页一致：严格顺序、不做最短时值锁定（可快可慢）、开启同音重击检测
const FOLLOWER_OPTIONS = {
  confirmFrames: 2,
  lookahead: 1,
  allowReattack: true,
  reattackRatio: 1.55,
  reattackLevel: 0.35,
  reattackMinRms: 0.03,
  minOnsetGapMs: 90,
};
const NOTES = pocScore.notes;

// 与练习页 chooseFftSize 一致：固定 1024 帧（44.1kHz 约 23ms / 16kHz 64ms）
function frameSizeFor() {
  return 1024;
}

function mean(list) {
  if (!list.length) return 0;
  return list.reduce((a, b) => a + b, 0) / list.length;
}

function percentile(list, p) {
  if (!list.length) return 0;
  const sorted = list.slice().sort((a, b) => a - b);
  const idx = Math.min(sorted.length - 1, Math.floor(sorted.length * p));
  return sorted[Math.max(0, idx)];
}

function mulberry32(seed) {
  let a = seed >>> 0;
  return function () {
    a += 0x6d2b79f5;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// 合成带谐波与指数衰减的钢琴类单音
function synthNote(midi, durationSec, sampleRate, options = {}) {
  const { harmonics = 8, decay = 2.2, velocity = 0.8, detuneCents = 0 } = options;
  const freq = midiToFrequency(midi) * Math.pow(2, detuneCents / 1200);
  const length = Math.round(durationSec * sampleRate);
  const out = new Float32Array(length);
  const attack = Math.max(1, Math.round(0.004 * sampleRate));
  const release = Math.max(1, Math.round(0.02 * sampleRate));
  for (let i = 0; i < length; i++) {
    const t = i / sampleRate;
    let sample = 0;
    for (let h = 1; h <= harmonics; h++) {
      const f = freq * h;
      if (f >= sampleRate / 2) break;
      sample += Math.sin(2 * Math.PI * f * t) / Math.pow(h, 1.15);
    }
    let env = Math.exp(-decay * t);
    if (i < attack) env *= i / attack;
    if (i > length - release) env *= (length - i) / release;
    out[i] = sample * env * velocity * 0.6;
  }
  return out;
}

// 把音符序列渲染成音频；replaceMap 用于模拟漏音（null）或错音（其他 MIDI 音高）
function renderMelody(notes, sampleRate, options = {}) {
  const { bpm = 100, holdRatio = 0.86, tailSec = 0.6, noiseSnrDb = null, seed = 7, replaceMap = null } = options;
  const beatSec = 60 / bpm;
  const events = notes.map((note, i) => {
    const startSec = note.startBeat * beatSec;
    const durationSec = Math.max(0.1, (note.durBeats || 1) * beatSec * holdRatio);
    return { index: i, midi: note.midi, startSec, endSec: startSec + durationSec };
  });
  const lastEnd = events.length ? events[events.length - 1].endSec : 0;
  const totalSec = lastEnd + tailSec;
  const out = new Float32Array(Math.round(totalSec * sampleRate));

  notes.forEach((note, i) => {
    const replaced = replaceMap && Object.prototype.hasOwnProperty.call(replaceMap, i) ? replaceMap[i] : note.midi;
    if (replaced === null) return; // 模拟漏音
    const event = events[i];
    const tone = synthNote(replaced, event.endSec - event.startSec, sampleRate);
    const offset = Math.round(event.startSec * sampleRate);
    for (let k = 0; k < tone.length && offset + k < out.length; k++) out[offset + k] += tone[k];
  });

  if (noiseSnrDb !== null) {
    let power = 0;
    for (let i = 0; i < out.length; i++) power += out[i] * out[i];
    const signalRms = Math.sqrt(power / Math.max(1, out.length));
    const noiseRms = signalRms / Math.pow(10, noiseSnrDb / 20);
    const rng = mulberry32(seed);
    for (let i = 0; i < out.length; i++) out[i] += (rng() * 2 - 1) * noiseRms * Math.sqrt(3);
  }
  return { samples: out, events, totalSec, beatSec };
}

// 模拟 POC 页面：每 50ms 取最近 2048 个采样做检测，并喂给谱面跟随器
function runFollower(samples, sampleRate, notes, options = {}) {
  const { hopMs = HOP_MS } = options;
  const frameSize = frameSizeFor(sampleRate);
  const follower = createFollower(notes, FOLLOWER_OPTIONS);
  const totalMs = (samples.length / sampleRate) * 1000;
  const outcomes = [];
  const costs = [];

  for (let t = 0; t <= totalMs; t += hopMs) {
    const end = Math.round((t / 1000) * sampleRate);
    if (end < frameSize) continue;
    const frame = samples.slice(end - frameSize, end);
    const t0 = performance.now();
    const result = detectPitch(frame, sampleRate, DETECT_OPTIONS);
    costs.push(performance.now() - t0);
    const outcome = follower.feed({
      midi: result.voiced ? result.midi : null,
      voiced: result.voiced,
      rms: result.rms,
      timeMs: t,
    });
    if (outcome.type !== 'none') outcomes.push({ timeMs: t, type: outcome.type, midi: outcome.midi, index: outcome.index });
  }

  return {
    stats: follower.getSnapshot(),
    matchTimes: follower.getMatchTimes(),
    outcomes,
    costs,
    avgFrameMs: mean(costs),
    p95FrameMs: percentile(costs, 0.95),
    maxFrameMs: costs.length ? Math.max(...costs) : 0,
  };
}

function testSingleNotes(sampleRate) {
  const frameSize = frameSizeFor(sampleRate);
  const rows = [];
  let correct = 0;
  let octaveErrors = 0;
  let unvoiced = 0;
  let wrong = 0;
  const costs = [];

  for (let midi = 55; midi <= 84; midi++) { // G3–C6（覆盖内置曲目最低音 G3）
    const audio = synthNote(midi, 0.6, sampleRate);
    const start = Math.round(0.06 * sampleRate); // 跳过起音
    const frame = new Float32Array(frameSize);
    const available = Math.max(0, Math.min(frameSize, audio.length - start));
    frame.set(audio.subarray(start, start + available));

    const t0 = performance.now();
    const result = detectPitch(frame, sampleRate, DETECT_OPTIONS);
    costs.push(performance.now() - t0);

    let status = 'wrong';
    if (!result.voiced) {
      status = 'unvoiced';
      unvoiced++;
    } else if (result.midi === midi) {
      status = 'ok';
      correct++;
    } else if (Math.abs(result.midi - midi) === 12) {
      status = 'octave';
      octaveErrors++;
    } else {
      wrong++;
    }
    rows.push({ midi, name: noteName(midi), status, detected: result.voiced ? noteName(result.midi) : '--' });
  }

  return {
    total: rows.length,
    correct,
    octaveErrors,
    unvoiced,
    wrong,
    accuracy: correct / rows.length,
    avgMs: mean(costs),
    maxMs: Math.max(...costs),
    failures: rows.filter((r) => r.status !== 'ok'),
  };
}

// ---------------- 主流程 ----------------
const results = [];
function check(name, pass, detail) {
  results.push({ name, pass, detail });
  console.log(`${pass ? 'PASS' : 'FAIL'}  ${name}${detail ? ' — ' + detail : ''}`);
}

console.log('== Phase A1 离线验证 ==');
console.log(`曲目：${pocScore.title}，音符数 ${NOTES.length}，轮询 ${HOP_MS}ms（固定 1024 帧，连续确认 2 帧，相邻补救 lookahead=1）\n`);

// 1. 单音检测
for (const sr of [44100, 48000, 16000]) {
  const r = testSingleNotes(sr);
  console.log(
    `[单音检测 ${sr}Hz] G3–C6 共 ${r.total} 音：正确 ${r.correct}，八度错 ${r.octaveErrors}，清音 ${r.unvoiced}，其他错 ${r.wrong}；` +
      `准确率 ${(r.accuracy * 100).toFixed(1)}%，单帧均值 ${r.avgMs.toFixed(2)}ms`
  );
  if (r.failures.length) console.log('  未命中：' + r.failures.map((f) => `${f.name}→${f.detected}(${f.status})`).join('，'));
  check(`单音检测 ${sr}Hz 准确率`, r.accuracy >= (sr === 16000 ? 0.9 : 0.95), `${(r.accuracy * 100).toFixed(1)}%`);
}

// 2. 正常弹奏（100 BPM，48k）
{
  const melody = renderMelody(NOTES, 48000, { bpm: 100 });
  const r = runFollower(melody.samples, 48000, NOTES);
  const latencies = melody.events
    .map((ev, i) => (typeof r.matchTimes[i] === 'number' ? r.matchTimes[i] - ev.startSec * 1000 : null))
    .filter((v) => v !== null);
  const wrongEvents = r.outcomes.filter((o) => o.type === 'wrong').length;
  console.log(
    `[正常跟随 100BPM] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}；` +
      `延迟 均值 ${mean(latencies).toFixed(0)}ms / 最大 ${Math.max(...latencies)}ms；` +
      `单帧耗时 均值 ${r.avgFrameMs.toFixed(2)}ms，P95 ${r.p95FrameMs.toFixed(2)}ms`
  );
  check(
    '正常跟随完成且无错漏',
    r.stats.completed && r.stats.matched === NOTES.length && r.stats.missed === 0 && wrongEvents === 0,
    JSON.stringify(r.stats)
  );
  check('端到端延迟（模拟）均值 ≤ 150ms', mean(latencies) <= 150, `均值 ${mean(latencies).toFixed(0)}ms`);
  check('端到端延迟（模拟）最大 ≤ 250ms', Math.max(...latencies) <= 250, `最大 ${Math.max(...latencies)}ms`);
  check('单帧检测耗时（PC 参考）≤ 20ms', r.avgFrameMs <= 20, `均值 ${r.avgFrameMs.toFixed(2)}ms`);
}

// 3. 漏音（相邻补救 lookahead=1）：第 5 个音不弹 → 弹到下一个音时计 1 次跳过并继续完成
{
  const melody = renderMelody(NOTES, 48000, { bpm: 100, replaceMap: { 4: null } });
  const r = runFollower(melody.samples, 48000, NOTES);
  console.log(`[漏音补救] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}，completed=${r.stats.completed}`);
  check('漏音后相邻音可补救完成（lookahead=1）', r.stats.completed && r.stats.missed === 1, JSON.stringify(r.stats));
}

// 4. 错音（相邻补救 lookahead=1）：第 9 个音弹成 D#4 → 错音只计数不推进，后续弹到下一个期望音时补救 1 格并完成
{
  const melody = renderMelody(NOTES, 48000, { bpm: 100, replaceMap: { 8: 63 } });
  const r = runFollower(melody.samples, 48000, NOTES);
  console.log(`[错音补救] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}，completed=${r.stats.completed}`);
  check('错音只计数不即时推进，后续可补救完成', r.stats.completed && r.stats.wrong >= 1 && r.stats.missed === 1, JSON.stringify(r.stats));
}

// 5. 噪声环境（20 dB SNR）
{
  const melody = renderMelody(NOTES, 48000, { bpm: 100, noiseSnrDb: 20 });
  const r = runFollower(melody.samples, 48000, NOTES);
  console.log(`[噪声 20dB] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}`);
  check('20dB 噪声下仍能完成', r.stats.completed, JSON.stringify(r.stats));
}

// 6. 慢速 70 BPM
{
  const melody = renderMelody(NOTES, 48000, { bpm: 70 });
  const r = runFollower(melody.samples, 48000, NOTES);
  console.log(`[慢速 70BPM] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}`);
  check('慢速弹奏仍能完成', r.stats.completed, JSON.stringify(r.stats));
}

// 7. 16 kHz 采样率下的旋律跟随
{
  const melody = renderMelody(NOTES, 16000, { bpm: 100 });
  const r = runFollower(melody.samples, 16000, NOTES);
  console.log(`[16kHz 跟随] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}`);
  check('16kHz 采样率下仍能完成', r.stats.completed, JSON.stringify(r.stats));
}

// 8. 严格模式语义与手动跳过（逻辑级单元验证）
{
  const seqNotes = [{ midi: 60 }, { midi: 62 }, { midi: 64 }];
  const follower = createFollower(seqNotes, { confirmFrames: 1, lookahead: 0 });
  const outs = [60, 62, 63, 64].map((midi, i) => follower.feed({ midi, voiced: true, rms: 0.3, timeMs: i * 300 }));
  console.log('[严格语义] ' + outs.map((o) => o.type + ':idx' + o.index).join(' → '));
  check(
    '错音不推进，重弹正确音可继续',
    outs[2].type === 'wrong' && outs[2].index === 2 && outs[3].type === 'match' && outs[3].index === 3,
    outs.map((o) => o.type).join(',')
  );

  const follower2 = createFollower(seqNotes, { confirmFrames: 1, lookahead: 0 });
  follower2.feed({ midi: 60, voiced: true, rms: 0.3, timeMs: 0 });
  const skipped = follower2.skip();
  const after = follower2.getSnapshot();
  console.log('[手动跳过] ' + JSON.stringify(after));
  check('手动跳过当前音', skipped.type === 'manual-skip' && after.index === 2 && after.missed === 1, JSON.stringify(after));
}

// 9. 更快弹奏：谱面 bpm=100 但实际按 160 BPM 弹（每音 375ms），不做锁定时应仍能完整跟随
{
  const melody = renderMelody(NOTES, 48000, { bpm: 160 });
  const r = runFollower(melody.samples, 48000, NOTES);
  console.log(`[快速 160BPM] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}`);
  check('快速弹奏（160BPM）仍能完成', r.stats.completed && r.stats.missed === 0, JSON.stringify(r.stats));
}

// 10. 快速同音连弹（150BPM，音符首尾相接无静音间隔）：E E E D D D 应通过重击检测逐个识别
{
  const fastNotes = [
    { midi: 64, durBeats: 1, startBeat: 0 },
    { midi: 64, durBeats: 1, startBeat: 1 },
    { midi: 64, durBeats: 1, startBeat: 2 },
    { midi: 62, durBeats: 1, startBeat: 3 },
    { midi: 62, durBeats: 1, startBeat: 4 },
    { midi: 62, durBeats: 1, startBeat: 5 },
  ];
  const melody = renderMelody(fastNotes, 48000, { bpm: 150, holdRatio: 1.0 });
  const r = runFollower(melody.samples, 48000, fastNotes);
  console.log(`[快速同音连弹 150BPM 无间隔] 匹配 ${r.stats.matched}/${r.stats.total}，漏 ${r.stats.missed}，错 ${r.stats.wrong}`);
  check('快速同音连弹可逐个识别', r.stats.completed && r.stats.matched === fastNotes.length, JSON.stringify(r.stats));
}

// 11. 同音重击防误触（单元）：下一期望音不是同音时，能量突增不产生新的起音
{
  const f = createFollower([
    { midi: 64, durBeats: 1, startBeat: 0 },
    { midi: 67, durBeats: 1, startBeat: 1 },
  ], FOLLOWER_OPTIONS);
  f.feed({ midi: null, voiced: false, rms: 0, timeMs: 0 });
  f.feed({ midi: 64, voiced: true, rms: 0.3, timeMs: 50 });
  const m = f.feed({ midi: 64, voiced: true, rms: 0.32, timeMs: 80 });
  const jump = f.feed({ midi: 64, voiced: true, rms: 0.5, timeMs: 220 });
  check('同音重击防误触（下一音不同时不误判）', m.type === 'match' && jump.type === 'none' && f.getSnapshot().index === 1, `${m.type}/${jump.type}`);
}

// 12. 最短时值限制（库能力保留，默认不启用）：提前按下被忽略（不计错），等够时值后可继续；更慢弹奏始终允许
{
  const seq = [{ midi: 60, durBeats: 2 }, { midi: 62, durBeats: 1 }];
  const opts = { confirmFrames: 1, lookahead: 0, beatMs: 600, minHoldRatio: 0.85 };
  const f = createFollower(seq, opts);
  const r1 = f.feed({ midi: 60, voiced: true, rms: 0.3, timeMs: 0 });
  const r2 = f.feed({ midi: 62, voiced: true, rms: 0.3, timeMs: 500 });
  const r3 = f.feed({ midi: null, voiced: false, rms: 0, timeMs: 900 });
  const r4 = f.feed({ midi: 62, voiced: true, rms: 0.3, timeMs: 1100 });
  console.log(`[最短时值] 2 拍音锁定 ${2 * 600 * 0.85}ms；提前 500ms → ${r2.type}，1100ms 重弹 → ${r4.type}`);
  check('最短时值限制：提前按下被忽略', r1.type === 'match' && r2.type === 'locked' && r2.index === 1, [r1.type, r2.type, r2.index].join(','));
  check('最短时值满足后可继续', r3.type === 'none' && r4.type === 'match' && r4.index === 2, [r3.type, r4.type, r4.index].join(','));

  const f2 = createFollower(seq, opts);
  f2.feed({ midi: 60, voiced: true, rms: 0.3, timeMs: 0 });
  const slow = f2.feed({ midi: 62, voiced: true, rms: 0.3, timeMs: 1200 });
  check('比谱面时值更慢时允许通过', slow.type === 'match' && slow.index === 2, slow.type + ',' + slow.index);
}

const failed = results.filter((r) => !r.pass);
console.log(`\n== 汇总：${results.length - failed.length}/${results.length} 项通过 ==`);
if (failed.length) {
  console.log('未通过项：' + failed.map((f) => f.name).join('；'));
  process.exitCode = 1;
}
