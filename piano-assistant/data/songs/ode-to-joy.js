import { buildNotes, concatNotes } from './melody-helper.js';

// 《欢乐颂》（贝多芬第九交响曲主题，公有领域），右手单音，C4–G4
// A 段 16 拍，B 段 16 拍，按 A-A-B-A 共 64 拍
const A = [
  [64, 1], [64, 1], [65, 1], [67, 1],
  [67, 1], [65, 1], [64, 1], [62, 1],
  [60, 1], [60, 1], [62, 1], [64, 1],
  [64, 1.5], [62, 0.5], [62, 2],
];
const B = [
  [64, 1], [64, 1], [65, 1], [67, 1],
  [67, 1], [65, 1], [64, 1], [62, 1],
  [60, 1], [60, 1], [62, 1], [64, 1],
  [62, 1.5], [60, 0.5], [60, 2],
];

export default {
  id: 'ode-to-joy',
  title: '欢乐颂',
  bpm: 100,
  timeSignature: [4, 4],
  range: { low: 60, high: 67 },
  notes: concatNotes([
    buildNotes(A, 0),
    buildNotes(A, 16),
    buildNotes(B, 32),
    buildNotes(A, 48),
  ]),
};
