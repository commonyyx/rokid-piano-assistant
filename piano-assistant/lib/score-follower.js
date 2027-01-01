// 谱面跟随：把逐帧的音高检测结果与期望音符序列做单调对齐
// 仅面向单音旋律：允许漏音（lookahead 内跳过并计数）、错音（计数不推进）、停顿（不自动跳过）

const DEFAULT_OPTIONS = {
  lookahead: 2, // 允许向后跳过的最大音符数
  reattackRatio: 1.55, // 同音重击判定：能量相对上一帧的回升倍数（兼顾快速连弹与抑制长音抖动）
  reattackLevel: 0.35, // 同音重击判定：能量需回升到上一次起音能量的该比例以上（抑制长音衰减/AGC 抖动）
  reattackMinRms: 0.03, // 同音重击判定：最低能量
  minOnsetGapMs: 90, // 两次起音的最小间隔（支持快速连弹）
  confirmFrames: 1, // 连续多少帧识别为同一音高才视为有效（真机建议 2）
  allowReattack: false, // 是否允许按能量突增判定同音重复起音（仅下一期望音为同音时生效）
  beatMs: 0, // 每拍毫秒数（60000 / bpm）；>0 时启用“最短时值限制”
  minHoldRatio: 0.85, // 最短时值容差：匹配后需等待 durBeats * beatMs * 该系数，期间忽略新起音
};

export function createFollower(notes, options = {}) {
  const opts = Object.assign({}, DEFAULT_OPTIONS, options);
  const expected = notes.slice();

  let index = 0;
  let matched = 0;
  let missed = 0;
  let wrong = 0;
  let prevVoiced = false;
  let prevMidi = null;
  let prevRms = 0;
  let lastOnsetTime = -Infinity;
  let lastOnsetRms = 0;
  let lastConfirmedMidi = null;
  let pendingMidi = null;
  let pendingCount = 0;
  let lockedUntil = 0; // 最短时值限制截止时间（毫秒，基于时间戳）
  const matchTimes = [];

  function snapshot() {
    return {
      index,
      matched,
      missed,
      wrong,
      total: expected.length,
      completed: index >= expected.length,
    };
  }

  function reset() {
    index = 0;
    matched = 0;
    missed = 0;
    wrong = 0;
    prevVoiced = false;
    prevMidi = null;
    prevRms = 0;
    lastOnsetTime = -Infinity;
    lastOnsetRms = 0;
    lastConfirmedMidi = null;
    pendingMidi = null;
    pendingCount = 0;
    lockedUntil = 0;
    matchTimes.length = 0;
  }

  // 手动跳过当前期望音（错音/漏音卡住时使用），返回 { type: 'manual-skip', midi } 或 none
  function skip() {
    if (index >= expected.length) {
      return Object.assign({ type: 'none' }, snapshot());
    }
    const skippedMidi = expected[index].midi;
    missed += 1;
    index += 1;
    pendingMidi = null;
    pendingCount = 0;
    lockedUntil = 0;
    return Object.assign({ type: 'manual-skip', midi: skippedMidi }, snapshot());
  }

  // frame: { midi: number|null, voiced: boolean, rms: number, timeMs: number }
  // 返回：{ type: 'none'|'match'|'skip'|'wrong', ...snapshot(), ... }
  function feed(frame) {
    const now = typeof frame.timeMs === 'number' ? frame.timeMs : 0;
    const rawMidi = frame.voiced && frame.midi !== null && frame.midi !== undefined ? frame.midi : null;
    const rms = typeof frame.rms === 'number' ? frame.rms : 0;

    // 稳定性确认：连续 confirmFrames 帧识别为同一音高才视为有效，抑制偶发误判
    if (rawMidi === null) {
      pendingMidi = null;
      pendingCount = 0;
    } else if (rawMidi === pendingMidi) {
      pendingCount += 1;
    } else {
      pendingMidi = rawMidi;
      pendingCount = 1;
    }
    const voiced = rawMidi !== null && pendingCount >= opts.confirmFrames;
    const midi = voiced ? pendingMidi : null;

    // 起音检测：声部出现、音高变化，或同音能量明显回升（重复音）
    let onset = false;
    if (voiced && !prevVoiced) {
      // 同一音在极短间隔内再次出现，视为抖动，不重复起音
      if (!(midi === lastConfirmedMidi && now - lastOnsetTime < opts.minOnsetGapMs)) {
        onset = true;
      }
    } else if (voiced && prevVoiced && midi !== prevMidi) {
      onset = true;
    } else if (voiced && prevVoiced && midi === prevMidi) {
      // 只有下一个期望音与当前持续音相同（重复音）时，才允许按能量回升判定重新起音，
      // 避免长音衰减/抖动被误判成新音符
      const nextExpected = index < expected.length ? expected[index] : null;
      const wantsRepeat = nextExpected !== null && nextExpected.midi === midi;
      if (
        opts.allowReattack &&
        wantsRepeat &&
        now - lastOnsetTime >= opts.minOnsetGapMs &&
        rms > opts.reattackMinRms &&
        rms > prevRms * opts.reattackRatio &&
        rms > lastOnsetRms * opts.reattackLevel
      ) {
        onset = true;
      }
    }
    prevVoiced = voiced;
    prevMidi = midi;
    prevRms = rms;
    if (voiced) lastConfirmedMidi = midi;

    if (!onset) {
      return Object.assign({ type: 'none' }, snapshot());
    }
    // 最短时值限制：上一个匹配音的时值未走完前，忽略新的起音（可慢不可抢）
    if (now < lockedUntil) {
      return Object.assign({ type: 'locked', midi }, snapshot());
    }
    lastOnsetTime = now;
    lastOnsetRms = rms;

    if (index >= expected.length) {
      return Object.assign({ type: 'none' }, snapshot());
    }

    const startIndex = index;
    const endIndex = Math.min(expected.length - 1, startIndex + opts.lookahead);
    let found = -1;
    for (let k = startIndex; k <= endIndex; k++) {
      if (expected[k].midi === midi) {
        found = k;
        break;
      }
    }

    if (found === -1) {
      wrong += 1;
      return Object.assign(
        { type: 'wrong', midi, expectedMidi: expected[startIndex].midi },
        snapshot()
      );
    }

    const skipped = found - startIndex;
    missed += skipped;
    index = found + 1;
    matched += 1;
    matchTimes[found] = now;
    // 按匹配音的谱面时值设置最短等待时长（从起音时刻起算）；minHoldRatio=0 时不锁定，可快可慢
    if (opts.beatMs > 0 && opts.minHoldRatio > 0) {
      const holdBeats = expected[found].durBeats > 0 ? expected[found].durBeats : 1;
      lockedUntil = now + holdBeats * opts.beatMs * opts.minHoldRatio;
    }
    return Object.assign(
      {
        type: skipped === 0 ? 'match' : 'skip',
        midi,
        matchedIndex: found,
        skipped,
      },
      snapshot()
    );
  }

  return {
    feed,
    reset,
    skip,
    getSnapshot: snapshot,
    getMatchTimes() {
      return matchTimes;
    },
    getExpected() {
      return expected;
    },
  };
}
