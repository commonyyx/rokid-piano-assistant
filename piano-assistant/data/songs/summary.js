import { noteName } from '../../lib/pitch-detector';

// 曲目摘要：音数 / 小节数 / 音域，用于列表副标题
export function summarizeSong(song) {
  if (!song || !song.notes || !song.notes.length) return '暂无音符';
  let totalBeats = 0;
  let low = 127;
  let high = 0;
  for (let i = 0; i < song.notes.length; i++) {
    const n = song.notes[i];
    const end = n.startBeat + n.durBeats;
    if (end > totalBeats) totalBeats = end;
    if (n.midi < low) low = n.midi;
    if (n.midi > high) high = n.midi;
  }
  const beatsPerBar = song.timeSignature && song.timeSignature[0] ? song.timeSignature[0] : 4;
  const measures = Math.ceil(totalBeats / beatsPerBar);
  return song.notes.length + ' 音 · ' + measures + ' 小节 · ' + noteName(low) + '–' + noteName(high);
}
