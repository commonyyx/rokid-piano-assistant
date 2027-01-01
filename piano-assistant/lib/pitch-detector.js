// YIN 音高检测（纯 JS，AIUI 页面与 Node 离线验证共用）
// 参考：de Cheveigné & Kawahara, "YIN, a fundamental frequency estimator for speech and music" (2002)

const DEFAULT_OPTIONS = {
  minFrequency: 130, // 支持的最低基频（Hz），约 C3
  maxFrequency: 2100, // 支持的最高基频（Hz），约 C7
  threshold: 0.15, // YIN 绝对阈值
  maxAperiodicity: 0.22, // 未命中阈值时，全局最小值高于此值则判定为清音
  silenceRms: 0.006, // 低于该 RMS 视为静音
  targetSampleRate: 8000, // 降采样目标：8kHz 对 C4–C6 旋律足够，可大幅降低真机算力
  maxDecimation: 8,
};

const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

export function midiToFrequency(midi) {
  return 440 * Math.pow(2, (midi - 69) / 12);
}

export function frequencyToMidi(frequency) {
  return 69 + 12 * Math.log2(frequency / 440);
}

export function noteName(midi) {
  if (midi === null || midi === undefined || !Number.isFinite(midi)) return '--';
  const rounded = Math.round(midi);
  const name = NOTE_NAMES[((rounded % 12) + 12) % 12];
  const octave = Math.floor(rounded / 12) - 1;
  return name + octave;
}

// 盒式平均降采样，降低 YIN 的 O(N * tau) 计算量
function decimate(input, factor) {
  if (factor <= 1) return input;
  const outLength = Math.floor(input.length / factor);
  const out = new Float32Array(outLength);
  for (let i = 0; i < outLength; i++) {
    let sum = 0;
    const base = i * factor;
    for (let k = 0; k < factor; k++) sum += input[base + k];
    out[i] = sum / factor;
  }
  return out;
}

// 输入：时域 PCM 帧（Float32Array，[-1, 1]），sampleRate 为原始采样率
// 输出：{ voiced, frequency, midi, midiFloat, confidence, rms }
export function detectPitch(buffer, sampleRate, options = {}) {
  const opts = Object.assign({}, DEFAULT_OPTIONS, options);

  // 1. 降采样（保证降采样后至少 256 个采样，避免高采样率下分析窗过短）
  let factor = Math.max(1, Math.min(opts.maxDecimation, Math.floor(sampleRate / opts.targetSampleRate)));
  while (factor > 1 && Math.floor(buffer.length / factor) < 256) factor -= 1;
  const signal = decimate(buffer, factor);
  const sr = sampleRate / factor;
  const n = signal.length;

  // 2. 能量门限（在降采样信号上计算，减少真机上的循环开销）
  let sumSquares = 0;
  for (let i = 0; i < n; i++) sumSquares += signal[i] * signal[i];
  const rms = Math.sqrt(sumSquares / Math.max(1, n));
  if (rms < opts.silenceRms) {
    return { voiced: false, frequency: 0, midi: null, confidence: 0, rms };
  }

  // 3. 差分函数与累积均值归一化（CMNDF）
  const tauMax = Math.min(Math.floor(sr / opts.minFrequency), Math.floor(n / 2) - 1);
  if (tauMax < 2) {
    return { voiced: false, frequency: 0, midi: null, confidence: 0, rms };
  }
  // 差分窗口只需覆盖约 3 个最低音周期，避免在慢速 JS 引擎上做无谓的长循环
  const windowLength = Math.min(n - tauMax, Math.max(128, 3 * tauMax));
  const diff = new Float32Array(tauMax + 1);
  for (let tau = 1; tau <= tauMax; tau++) {
    let sum = 0;
    for (let j = 0; j < windowLength; j++) {
      const delta = signal[j] - signal[j + tau];
      sum += delta * delta;
    }
    diff[tau] = sum;
  }

  const cmndf = new Float32Array(tauMax + 1);
  cmndf[0] = 1;
  let runningSum = 0;
  for (let tau = 1; tau <= tauMax; tau++) {
    runningSum += diff[tau];
    cmndf[tau] = runningSum > 0 ? (diff[tau] * tau) / runningSum : 1;
  }

  // 4. 取第一个低于阈值的谷；否则回退到全局最小
  let tauEstimate = -1;
  for (let tau = 1; tau < tauMax; tau++) {
    if (cmndf[tau] < opts.threshold) {
      while (tau + 1 < tauMax && cmndf[tau + 1] < cmndf[tau]) tau++;
      tauEstimate = tau;
      break;
    }
  }
  if (tauEstimate === -1) {
    let minValue = Infinity;
    for (let tau = 1; tau <= tauMax; tau++) {
      if (cmndf[tau] < minValue) {
        minValue = cmndf[tau];
        tauEstimate = tau;
      }
    }
    if (tauEstimate === -1 || minValue > opts.maxAperiodicity) {
      return { voiced: false, frequency: 0, midi: null, confidence: 0, rms };
    }
  }

  // 5. 抛物线插值细化周期，减小量化误差
  let betterTau = tauEstimate;
  if (tauEstimate > 1 && tauEstimate < tauMax) {
    const s0 = cmndf[tauEstimate - 1];
    const s1 = cmndf[tauEstimate];
    const s2 = cmndf[tauEstimate + 1];
    const denom = s0 - 2 * s1 + s2;
    if (denom !== 0) betterTau = tauEstimate + (s0 - s2) / (2 * denom);
  }
  if (betterTau <= 0) betterTau = tauEstimate;

  const frequency = sr / betterTau;
  if (frequency < opts.minFrequency * 0.94 || frequency > opts.maxFrequency * 1.06) {
    return { voiced: false, frequency: 0, midi: null, confidence: 0, rms };
  }
  const confidence = Math.max(0, Math.min(1, 1 - cmndf[tauEstimate]));
  const exactMidi = frequencyToMidi(frequency);
  return {
    voiced: true,
    frequency,
    midi: Math.round(exactMidi),
    midiFloat: exactMidi,
    confidence,
    rms,
  };
}
