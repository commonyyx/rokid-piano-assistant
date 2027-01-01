import { buildNotes, concatNotes } from './melody-helper.js';

// 《小星星》（Twinkle Twinkle Little Star，公有领域）完整旋律，右手单音，C4–A4
// 每句 7 个音、8 拍（最后一个音 2 拍），共 6 句 48 拍
const LINE_1 = [[60, 1, 1], [60, 1, 1], [67, 1, 5], [67, 1, 5], [69, 1, 5], [69, 1, 5], [67, 2, 5]];
const LINE_2 = [[65, 1, 4], [65, 1, 4], [64, 1, 3], [64, 1, 3], [62, 1, 2], [62, 1, 2], [60, 2, 1]];
const LINE_3 = [[67, 1, 5], [67, 1, 5], [65, 1, 4], [65, 1, 4], [64, 1, 3], [64, 1, 3], [62, 2, 2]];

export default {
  id: 'twinkle',
  title: '小星星',
  bpm: 100,
  timeSignature: [4, 4],
  range: { low: 60, high: 69 },
  notes: concatNotes([
    buildNotes(LINE_1, 0),
    buildNotes(LINE_2, 8),
    buildNotes(LINE_3, 16),
    buildNotes(LINE_3, 24),
    buildNotes(LINE_1, 32),
    buildNotes(LINE_2, 40),
  ]),
};
