// 弹奏校准存储：记录“识别到的起音时间 - 节拍理想时间”的中位偏移（毫秒）
// 挑战模式判定时用 detectedOnset - latencyMs 还原玩家真实弹奏时刻，弥补硬件/识别链路延迟
// 上限放宽到 500ms：真机实测“视觉跟拍响应 + 识别链路”约 420–430ms，旧上限 300ms 会截断导致补偿不足
const STORAGE_KEY = 'piano.calibration.v1';
const MAX_LATENCY_MS = 500;

function clamp(value, min, max) {
  return Math.max(min, Math.min(max, value));
}

function readRaw() {
  try {
    if (typeof localStorage === 'undefined') return null;
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return null;
    return JSON.parse(raw);
  } catch (error) {
    console.warn('[Calibration] 读取失败', error && error.message ? error.message : error);
    return null;
  }
}

export function getCalibration() {
  const raw = readRaw();
  if (!raw || typeof raw.latencyMs !== 'number' || !Number.isFinite(raw.latencyMs)) {
    return { latencyMs: 0, calibrated: false };
  }
  return {
    latencyMs: clamp(Math.round(raw.latencyMs), -MAX_LATENCY_MS, MAX_LATENCY_MS),
    calibrated: true,
  };
}

export function saveCalibration(latencyMs) {
  const value = clamp(Math.round(Number(latencyMs) || 0), -MAX_LATENCY_MS, MAX_LATENCY_MS);
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(STORAGE_KEY, JSON.stringify({ latencyMs: value, updatedAt: Date.now() }));
    }
  } catch (error) {
    console.warn('[Calibration] 保存失败', error && error.message ? error.message : error);
  }
  console.log('[Calibration] saved', JSON.stringify({ latencyMs: value }));
  return value;
}

export function clearCalibration() {
  try {
    if (typeof localStorage !== 'undefined') localStorage.removeItem(STORAGE_KEY);
  } catch (error) {
    console.warn('[Calibration] 清除失败', error && error.message ? error.message : error);
  }
  console.log('[Calibration] cleared');
}

export function getLatencyMs() {
  return getCalibration().latencyMs;
}

export function formatLatency(latencyMs) {
  const rounded = Math.round(Number(latencyMs) || 0);
  return (rounded > 0 ? '+' : '') + rounded + 'ms';
}
