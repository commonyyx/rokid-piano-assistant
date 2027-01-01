// 内置曲目数据小工具：把 [[midi, durBeats, finger?], ...] 转为带 startBeat 的 notes 数组
export function buildNotes(rows, startBeat = 0) {
  const notes = [];
  let beat = startBeat;
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i];
    const note = { midi: row[0], startBeat: beat, durBeats: row[1] };
    if (row[2]) note.finger = row[2];
    notes.push(note);
    beat += row[1];
  }
  return notes;
}

export function concatNotes(parts) {
  const out = [];
  for (let i = 0; i < parts.length; i++) {
    for (let j = 0; j < parts[i].length; j++) out.push(parts[i][j]);
  }
  return out;
}
