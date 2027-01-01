import twinkle from './twinkle.js';
import odeToJoy from './ode-to-joy.js';
import frereJacques from './frere-jacques.js';
import maryLamb from './mary-lamb.js';

// 内置曲库（均为公有领域旋律，右手单音）
export const SONGS = [twinkle, odeToJoy, frereJacques, maryLamb];

export function getSong(id) {
  for (let i = 0; i < SONGS.length; i++) {
    if (SONGS[i].id === id) return SONGS[i];
  }
  return SONGS[0];
}
