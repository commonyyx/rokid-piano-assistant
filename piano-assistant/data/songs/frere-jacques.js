import { buildNotes, concatNotes } from './melody-helper.js';

// 《两只老虎》（Frère Jacques，公有领域），右手单音，G3–A4
// 四句各 8 拍，共 32 拍
const P1 = [[60, 1], [62, 1], [64, 1], [60, 1]];
const P2 = [[64, 1], [65, 1], [67, 2]];
const P3 = [[67, 0.5], [69, 0.5], [67, 0.5], [65, 0.5], [64, 1], [60, 1]];
const P4 = [[60, 1], [55, 1], [60, 2]];

export default {
  id: 'frere-jacques',
  title: '两只老虎',
  bpm: 110,
  timeSignature: [4, 4],
  range: { low: 55, high: 69 },
  notes: concatNotes([
    buildNotes(P1, 0),
    buildNotes(P1, 4),
    buildNotes(P2, 8),
    buildNotes(P2, 12),
    buildNotes(P3, 16),
    buildNotes(P3, 20),
    buildNotes(P4, 24),
    buildNotes(P4, 28),
  ]),
};
