// 音符下落速度设置：默认自适应，也可手动选择慢 / 标准 / 快
export const NOTE_SPEED_KEY = 'piano.noteSpeed.v1';
export const NOTE_SPEED_MODES = ['auto', 'slow', 'standard', 'fast'];
export const NOTE_SPEED_LABELS = { auto: '自适应', slow: '慢', standard: '标准', fast: '快' };
// 手动模式的纵向像素/拍：数值越大，音符下落视觉上越快、同屏可见拍数越少
export const FIXED_BEAT_PX = { slow: 10, standard: 15, fast: 24 };
// 自适应范围：不低于原来 15px/拍；上限 36px/拍保证 3 拍倒计时内首音已进入视野
export const AUTO_MIN_BEAT_PX = 15;
export const AUTO_MAX_BEAT_PX = 36;
export const NOTE_GAP_PX = 4; // 音符块之间预留的纵向间距

export function isNoteSpeedMode(value) {
  return NOTE_SPEED_MODES.indexOf(value) !== -1;
}

export function readNoteSpeedMode() {
  try {
    const raw = localStorage.getItem(NOTE_SPEED_KEY) || '';
    return isNoteSpeedMode(raw) ? raw : 'auto';
  } catch (error) {
    return 'auto';
  }
}

export function writeNoteSpeedMode(mode) {
  try {
    localStorage.setItem(NOTE_SPEED_KEY, isNoteSpeedMode(mode) ? mode : 'auto');
    return true;
  } catch (error) {
    return false;
  }
}

export function nextNoteSpeedMode(mode) {
  const idx = NOTE_SPEED_MODES.indexOf(mode);
  return NOTE_SPEED_MODES[(idx + 1) % NOTE_SPEED_MODES.length];
}

export function describeNoteSpeedMode(mode) {
  if (mode === 'slow') return '慢 · 约 10 像素/拍';
  if (mode === 'standard') return '标准 · 约 15 像素/拍';
  if (mode === 'fast') return '快 · 约 24 像素/拍';
  return '自适应 · 按曲目疏密自动调整';
}

// 自适应速度：取较短时值的 20 分位（避免个别装饰音把速度拉爆），
// 让短音符高度至少达到其宽度的一半（高度公式：dur*beatPx - gap，不足时绘制阶段也会按半宽兜底）
export function adaptiveBeatPx(notes, minNoteWidth) {
  const durs = [];
  if (notes && notes.length) {
    for (let i = 0; i < notes.length; i++) {
      const d = notes[i] && notes[i].durBeats;
      if (typeof d === 'number' && d > 0) durs.push(d);
    }
  }
  if (!durs.length) return FIXED_BEAT_PX.standard;
  durs.sort((a, b) => a - b);
  const idx = Math.min(durs.length - 1, Math.floor(durs.length * 0.2));
  const shortDur = durs[idx];
  const minHeight = Math.max(4, (minNoteWidth || 10) * 0.5);
  const required = (minHeight + NOTE_GAP_PX) / shortDur;
  return Math.max(AUTO_MIN_BEAT_PX, Math.min(AUTO_MAX_BEAT_PX, Math.ceil(required)));
}

export function resolveBeatPx(mode, notes, minNoteWidth) {
  if (mode === 'slow' || mode === 'standard' || mode === 'fast') return FIXED_BEAT_PX[mode];
  return adaptiveBeatPx(notes, minNoteWidth);
}
