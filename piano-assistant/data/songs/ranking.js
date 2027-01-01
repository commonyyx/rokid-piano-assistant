// 曲目难度估算与推荐排序（调用次数来自服务端全局统计）
const LABELS = ['', '入门', '简单', '中等', '较难', '挑战'];

// 根据曲谱或目录摘要估算难度：密度（音/秒）、速度、音域跨度、时长
// 输入可以是完整 song（含 notes），也可以是服务端摘要（bpm/noteCount/totalBeats/range）
export function difficultyInfo(source) {
  let totalBeats = 0;
  let noteCount = 0;
  let low = 127;
  let high = 0;
  if (source && Array.isArray(source.notes) && source.notes.length) {
    noteCount = source.notes.length;
    for (let i = 0; i < source.notes.length; i++) {
      const n = source.notes[i];
      if (!n) continue;
      const end = (Number(n.startBeat) || 0) + (Number(n.durBeats) || 0);
      if (end > totalBeats) totalBeats = end;
      const midi = Number(n.midi) || 0;
      if (midi < low) low = midi;
      if (midi > high) high = midi;
    }
  } else if (source) {
    noteCount = Number(source.noteCount) || 0;
    totalBeats = Number(source.totalBeats) || 0;
    if (source.range) {
      low = Number(source.range.low) || 0;
      high = Number(source.range.high) || 0;
    }
  }
  if (!noteCount || !totalBeats) return { level: 2, label: LABELS[2], raw: 0 };

  const bpm = Math.max(40, Math.min(240, Number(source.bpm) || 90));
  const durationSec = (totalBeats * 60) / bpm;
  const density = noteCount / Math.max(4, durationSec);
  const span = Math.max(0, high - low);
  const raw =
    density * 0.9 +
    ((bpm - 60) / 100) * 0.8 +
    (span / 24) * 0.6 +
    Math.min(durationSec / 120, 1) * 0.4;

  let level = 1;
  if (raw > 4.3) level = 5;
  else if (raw > 3.6) level = 4;
  else if (raw > 3.0) level = 3;
  else if (raw > 2.4) level = 2;
  return { level: level, label: LABELS[level], raw: raw };
}

// 推荐排序：热度 = log(2 + 全局调用次数) * 2.2 + 推荐位加成；难度 = 越简单基础分略高
export function rankScore(item, playCounts) {
  const plays = playCounts ? Math.max(0, Number(playCounts[item && item.id]) || 0) : 0;
  const difficulty = Number(item && item.difficulty) || 3;
  const featured = item && (item.featured || (item.meta && item.meta.featured)) ? 1 : 0;
  const hot = Math.log(2 + plays) * 2.2 + featured * 1.2;
  const ease = (5 - difficulty) * 0.3;
  return hot + ease;
}

// 为推荐列表写入难度与全局调用次数，并按热度+难度排序（稳定排序，同分保持原顺序）
export function decorateAndSort(items, playCounts) {
  const counts = playCounts || {};
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const info = difficultyInfo(item.song || item.meta);
    item.difficulty = info.level;
    item.difficultyLabel = info.label;
    item.plays = Math.max(0, Number(counts[item.id]) || 0);
    item._rankOrder = i;
  }
  items.sort((a, b) => {
    const diff = rankScore(b, counts) - rankScore(a, counts);
    if (Math.abs(diff) > 1e-9) return diff;
    return (a._rankOrder || 0) - (b._rankOrder || 0);
  });
  return items;
}
