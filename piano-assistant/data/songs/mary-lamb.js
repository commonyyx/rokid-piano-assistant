import { buildNotes, concatNotes } from './melody-helper.js';

// 《玛丽有只小羊羔》（Mary Had a Little Lamb，公有领域），右手单音，C4–G4
// 四句各 8 拍，共 32 拍
const L1 = [[64, 1], [62, 1], [60, 1], [62, 1], [64, 1], [64, 1], [64, 2]];
const L2 = [[62, 1], [62, 1], [62, 2], [64, 1], [67, 1], [67, 2]];
const L3 = [[64, 1], [62, 1], [60, 1], [62, 1], [64, 1], [64, 1], [64, 1], [64, 1]];
const L4 = [[62, 1], [62, 1], [64, 1], [62, 1], [60, 4]];

export default {
  id: 'mary-lamb',
  title: '玛丽有只小羊羔',
  bpm: 100,
  timeSignature: [4, 4],
  range: { low: 60, high: 67 },
  notes: concatNotes([
    buildNotes(L1, 0),
    buildNotes(L2, 8),
    buildNotes(L3, 16),
    buildNotes(L4, 24),
  ]),
};
