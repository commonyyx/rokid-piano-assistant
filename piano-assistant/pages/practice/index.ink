<script def>
{
  "navigationBarTitleText": "钢琴助手",
  "target": "_blank",
  "description": "钢琴助手练习页面：以瀑布流音符块展示实时乐谱，下方为模拟琴键，通过听音识别跟随实际弹奏推进并给出对错反馈。",
  "schema": {
    "data": {
      "type": "object",
      "properties": {
        "songId": { "type": "string", "description": "要练习的曲目 ID，如 twinkle、ode-to-joy；缺省使用第一首" }
      }
    }
  }
}
</script>

<script setup>
import wx from 'wx';
import { detectPitch, noteName } from '../../lib/pitch-detector';
import { createFollower } from '../../lib/score-follower';
import { SONGS } from '../../data/songs/index';
import { getSongById } from '../../data/songs/store';
import { getCalibration, formatLatency } from '../../data/calibration';
import { reportSongPlay } from '../../data/songs/online';
import { readNoteSpeedMode, resolveBeatPx, NOTE_GAP_PX } from '../../data/note-speed';

// 性能：音高检测 25Hz（40ms）、动画 25fps；音符下落速度由设置决定（默认自适应），见 data/note-speed.js
const HOP_MS = 40;
const FRAME_MS = 40; // 动画帧间隔（25fps）
const FEEDBACK_MS = 420; // 琴键对错反馈持续时间
const DETECT_OPTIONS = { minFrequency: 130, maxFrequency: 2100 };
// 顺序跟随：优先匹配当前期望音；lookahead=1 允许相邻补救（漏识别/漏弹时弹到下一个音自动计 1 次跳过并接上）
// 不做最短时值锁定（可快可慢）：时值只用于下方“消耗动画”时长；弹得快时新音会立即接续推进
const CONSUME_RATIO = 0.85; // 消耗动画时长 = 时值 × (60000/bpm) × 该系数
// 挑战模式：音符按曲目原速下落，到线时按起音时间判定
// 倒计时 3 拍同时作为音符下落引入（scrollBeat 从 -3 滚到 0），倒计时结束（GO）正好第一音落到判定线；
// 不再在 GO 后额外加引入拍，避免用户把 GO 后的第一个节拍器音当成第一拍导致整体错位一拍
const CHALLENGE_PREROLL_BEATS = 3;
const CHALLENGE_LEAD_BEATS = 0; // 第一音的判定理想时刻 = startBeat * beatMs（0 拍引入）
// 真机实测校准后残差仍有 ±100~200ms 波动，nice/good 阈值略放宽（80/160ms）减少无谓的 delay
const CHALLENGE_NICE_MS = 80;
const CHALLENGE_GOOD_MS = 160;
const CHALLENGE_MAX_WINDOW_MS = 300; // 起音与理想时刻偏差超过 ±300ms 不计为该音
const EFFECT_MS = 560; // 评价动效时长
const RESULT_ANIM_MS = 1300; // 挑战结算动画时长（面板淡入、评级弹出、数字滚动、进度条填充）

// 挑战评级：nice 记 1 分、good 0.7、delay 0.35，miss 0 分，按加权完成率给 S/A/B/C/D
function challengeRankOf(nice, good, delay, total) {
  const ratio = total > 0 ? (nice + good * 0.7 + delay * 0.35) / total : 0;
  let rank = 'D';
  if (ratio >= 0.85) rank = 'S';
  else if (ratio >= 0.7) rank = 'A';
  else if (ratio >= 0.55) rank = 'B';
  else if (ratio >= 0.4) rank = 'C';
  return { rank: rank, ratio: ratio };
}

function followerOptionsFor() {
  return {
    confirmFrames: 2,
    lookahead: 1, // 相邻音补救：最多向前看 1 个音，误弹不会一次跳多格
    // 同音快速连弹：仅当下一期望音为同音时，按能量突增判定重新起音（1.55 倍 + 上次起音 35%，抑制长音重复起音）
    allowReattack: true,
    reattackRatio: 1.55,
    reattackLevel: 0.35,
    reattackMinRms: 0.03,
    minOnsetGapMs: 90,
  };
}

// 轨道画布参数（480 宽 - 左右 12px 内边距 - 轨道左右 1px 边框 = 454；高度 176）
const CANVAS_W = 454;
const CANVAS_H = 176;
const JUDGE_Y = 132; // 判定线距轨道顶部；下方 44px 为模拟琴键区
const KEYBOARD_H = 44;
const WHITE_PCS = [0, 2, 4, 5, 7, 9, 11];

function round1(value) {
  return Math.round(value * 10) / 10;
}

function isWhiteMidi(midi) {
  const pc = ((midi % 12) + 12) % 12;
  return WHITE_PCS.indexOf(pc) !== -1;
}

// 按曲目生成布局：4 个八度显示音域（居中于曲目音域）、琴键几何、小节与总拍数、下落速度
function createLayout(song, speedMode) {
  const notes = song.notes;
  let low = 127;
  let high = 0;
  for (let i = 0; i < notes.length; i++) {
    if (notes[i].midi < low) low = notes[i].midi;
    if (notes[i].midi > high) high = notes[i].midi;
  }
  const core = (low + high) / 2;
  let displayLow = Math.round((core - 24) / 12) * 12;
  while (displayLow > low) displayLow -= 12;
  while (displayLow + 48 < high) displayLow += 12;
  const displayHigh = displayLow + 48;

  const whiteIndex = {};
  let whiteCount = 0;
  for (let m = displayLow; m <= displayHigh; m++) {
    if (isWhiteMidi(m)) {
      whiteIndex[m] = whiteCount;
      whiteCount += 1;
    }
  }
  const whiteW = CANVAS_W / whiteCount;
  const blackW = whiteW * 0.56;
  // 下落速度：默认按曲目节奏自适应（短音符高度不小于其宽度的一半），也可用手动模式覆盖
  const noteWidth = whiteW - 6;
  const beatPx = resolveBeatPx(speedMode || 'auto', notes, noteWidth);
  const visibleAheadBeats = Math.ceil(JUDGE_Y / beatPx) + 2;

  const beatsPerBar = song.timeSignature && song.timeSignature[0] ? song.timeSignature[0] : 4;
  let totalBeats = 0;
  for (let i = 0; i < notes.length; i++) {
    const endBeat = notes[i].startBeat + notes[i].durBeats;
    if (endBeat > totalBeats) totalBeats = endBeat;
  }
  const totalMeasures = Math.ceil(totalBeats / beatsPerBar);

  const layout = {
    id: song.id,
    notes,
    displayLow,
    displayHigh,
    whiteIndex,
    whiteW,
    blackW,
    beatPx,
    visibleAheadBeats,
    beatsPerBar,
    totalMeasures,
  };
  // 预计算每个音符的横向位置、高度与圆角，避免逐帧计算与对象分配（降低 GC/CPU）
  // 音符纵向高度不小于其宽度的一半，避免短音符太扁看不清
  layout.geos = [];
  for (let i = 0; i < notes.length; i++) {
    const geo = noteGeometry(layout, notes[i].midi);
    const minHeight = Math.max(4, geo.width * 0.5);
    const height = Math.max(minHeight, notes[i].durBeats * beatPx - NOTE_GAP_PX);
    geo.height = height;
    geo.radius = Math.max(1, Math.min(12, geo.width / 2, height / 2));
    layout.geos.push(geo);
  }
  return layout;
}

// 某个音在键盘/瀑布流中对应的横向位置（白键对齐白键，黑键对齐黑键）
function noteGeometry(layout, midi) {
  if (isWhiteMidi(midi)) {
    const idx = layout.whiteIndex[midi];
    const rawWidth = layout.whiteW - 6;
    if (idx === undefined) return { left: 0, width: rawWidth };
    const keyCenter = idx * layout.whiteW + (layout.whiteW - 1) / 2;
    return { left: keyCenter - rawWidth / 2, width: rawWidth };
  }
  const before = layout.whiteIndex[midi - 1];
  if (before === undefined) return { left: 0, width: layout.blackW - 2 };
  return { left: (before + 1) * layout.whiteW - layout.blackW / 2 + 1, width: layout.blackW - 2 };
}

function anchorBeatFor(notes, activeIndex) {
  if (activeIndex >= notes.length) return notes[notes.length - 1].startBeat + 2;
  return notes[activeIndex].startBeat;
}

function barBeatFor(layout, activeIndex) {
  const notes = layout.notes;
  const idx = activeIndex < notes.length ? activeIndex : notes.length - 1;
  const beat = notes[idx].startBeat;
  const measure = Math.floor(beat / layout.beatsPerBar) + 1;
  const beatInBar = Math.floor(beat % layout.beatsPerBar) + 1;
  return { measure, beatInBar, text: measure + '/' + layout.totalMeasures + ' · ' + beatInBar };
}

// 固定 1024 帧：44.1kHz 下约 23ms（降低端到端延迟），16kHz 下 64ms（仍满足低频分辨率）
function chooseFftSize() {
  return 1024;
}

function fingerText(note) {
  return note && note.finger ? '指法 ' + note.finger : '--';
}

function headerTitleOf(song) {
  return '钢琴助手 · ' + song.title;
}

const FIRST_SONG = SONGS[0];
const FIRST_LAYOUT = createLayout(FIRST_SONG, 'auto');

export default {
  data: {
    status: 'idle',
    statusText: '待开始',
    buttonText: '开始练习',
    hint: '确认键开始 · 返回键选曲',
    mainBtnClass: 'btn btn-active',
    calibBtnClass: 'btn btn-ghost',
    showCalib: false,
    micInfo: '未启动 · omnidirectional',
    headerTitle: headerTitleOf(FIRST_SONG),
    currentName: noteName(FIRST_SONG.notes[0].midi),
    currentFinger: fingerText(FIRST_SONG.notes[0]),
    progressText: '0 / ' + FIRST_SONG.notes.length,
    judgeLabel: '错/跳',
    judgeText: '0 / 0',
    frameMs: '--',
    summaryText: '',
    countdownText: '',
    barText: barBeatFor(FIRST_LAYOUT, 0).text,
    errorText: '',
  },

  onLoad(query) {
    const songId = query && query.songId ? String(query.songId) : '';
    const picked = songId ? getSongById(songId) : null;
    this._song = picked || FIRST_SONG;
    // 上报一次调用（服务端累加所有用户总次数），失败静默不影响练习
    reportSongPlay(this._song.id);
    this._mode = query && query.mode === 'challenge' ? 'challenge' : 'practice';
    const calib = getCalibration();
    this._calibLatencyMs = calib.latencyMs;
    this._calibCalibrated = calib.calibrated;
    // 挑战模式待机时显示「开始挑战 / 弹奏校准」两个按钮，滑动/↑↓ 切换焦点后确认执行
    this._showCalib = this._mode === 'challenge';
    this._btnFocus = 0;
    this._lastRingAt = 0;
    // 防止上一页（模式弹窗/校准页）的确认键抬起事件泄漏到本页自动开始，需用户在本页重新操作
    this._inputGuardUntil = Date.now() + 600;
    this._enterDownSeen = false;
    // 第一个音的琴键提醒特效（挑战待机/倒计时）
    const firstNote = this._song.notes && this._song.notes[0] ? this._song.notes[0] : null;
    this._firstHintMidi = firstNote && typeof firstNote.midi === 'number' ? firstNote.midi : null;
    this._hintTimer = null;
    this._listening = false;
    this._countdownRunning = false;
    this._countdownStartedAt = 0;
    this._animFrames = 0;
    this._noteSpeedMode = readNoteSpeedMode();
    this._layout = createLayout(this._song, this._noteSpeedMode);
    this._beatMs = 60000 / (this._song.bpm || 100);
    this._follower = createFollower(this._song.notes, followerOptionsFor(this._song));
    this._rollCtx = null;
    this._keysCtx = null;
    // 挑战模式状态
    this._judgeNext = 0;
    this._nice = 0;
    this._good = 0;
    this._delayCount = 0;
    this._missCount = 0;
    this._combo = 0;
    this._maxCombo = 0;
    this._effect = null;
    this._challengeFinishAt = 0;
    // 挑战结算动画状态
    this._resultVisible = false;
    this._resultAnimAt = 0;
    this._resultRank = 'D';
    this._resultRatio = 0;
    this._resultTotal = 0;
    this._cPrevVoiced = false;
    this._cPrevMidi = null;
    this._cPrevRms = 0;
    this._cPendingMidi = null;
    this._cPendingCount = 0;
    this._cLastConfirmedMidi = null;
    this._cLastOnsetTime = -Infinity;
    this._cLastOnsetRms = 0;
    this._scrollBeat =
      this._mode === 'challenge' ? -CHALLENGE_PREROLL_BEATS : anchorBeatFor(this._song.notes, 0);
    this._scrollFrom = this._scrollBeat;
    this._scrollTo = this._scrollBeat;
    this._scrollStart = 0;
    this._scrollDuration = 0;
    this._scrollActive = false;
    this._animTimer = null;
    this._pendingFinish = null;
    this._feedbackUntil = 0;
    this._hitMidi = null;
    this._wrongMidi = null;
    this._timer = null;
    this._countdownTimer = null;
    this._countdownValue = 0;
    this._stream = null;
    this._context = null;
    this._source = null;
    this._analyser = null;
    this._frame = null;
    this._lastUiAt = 0;
    this._lastLogAt = 0;
    this._tickCount = 0;
    this._lastLoggedMidi = null;
    this._lastPitchLogAt = 0;
    this._startedAt = 0;
    // 挑战模式音效（倒计时提示音 + 节拍器），独立于麦克风分析上下文
    this._sfxContext = null;
    this._metroNextBeat = 0;
    this._metroAudioStart = 0;

    // 按传入的曲目与模式刷新初始界面（未传或找不到时回退到第一首）
    const patch = this._mode === 'challenge' ? this.buildChallengePatch() : this.buildStatsPatch(this._follower.getSnapshot());
    Object.assign(patch, {
      headerTitle: headerTitleOf(this._song) + (this._mode === 'challenge' ? ' · 挑战' : ''),
      status: 'idle',
      statusText: '待开始',
      buttonText: this._mode === 'challenge' ? '开始挑战' : '开始练习',
      hint: this._mode === 'challenge' ? this.idleActionHint() : '确认键开始 · 返回键选曲',
      summaryText: this._mode === 'challenge' ? 'nice 0 · good 0 · delay 0 · miss 0' : '',
      showCalib: this._showCalib,
      mainBtnClass: 'btn btn-active',
      calibBtnClass: 'btn btn-ghost',
      errorText: '',
    });
    this.setData(patch);
  },

  onReady() {
    this._rollCtx = wx.createCanvasContext('pianoRoll');
    this._keysCtx = wx.createCanvasContext('pianoKeys');
    if (!this._rollCtx) console.error('[Piano] 找不到画布 pianoRoll');
    if (!this._keysCtx) console.error('[Piano] 找不到画布 pianoKeys');
    this.drawLane();
    this.drawKeys();
    this.ensureHintLoop();
  },

  onShow() {
    // 从校准页返回等场景同样屏蔽上一页泄漏的确认键事件
    this._inputGuardUntil = Math.max(this._inputGuardUntil || 0, Date.now() + 300);
    this._enterDownSeen = false;
    // 从校准页返回时重新读取校准值（校准全局生效，挑战判分下次开始时使用）
    const calib = getCalibration();
    this._calibLatencyMs = calib.latencyMs;
    this._calibCalibrated = calib.calibrated;
    // 若设置里修改了音符下落速度，返回本页时重建布局立即生效
    const speedMode = readNoteSpeedMode();
    if (speedMode !== this._noteSpeedMode && this._song) {
      this._noteSpeedMode = speedMode;
      this._layout = createLayout(this._song, speedMode);
    }
    const status = this.data.status;
    if (this._mode === 'challenge' && (status === 'idle' || status === 'finished')) {
      this.setData({ hint: this.idleActionHint() });
    }
    this.drawLane();
    this.drawKeys();
    this.ensureHintLoop();
  },

  onHide() {
    this.stopHintLoop();
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'listening') {
      this.stopCapture('页面隐藏，已停止采集');
    }
  },

  onUnload() {
    this.stopHintLoop();
    if (this._timer) {
      clearInterval(this._timer);
      this._timer = null;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
    this.stopAnimLoop();
    this.releaseAudio();
  },

  // 记录本页真实按下的 Enter，并接管方向键默认滚动
  onKeyDown(event) {
    if (!event || !event.code) return;
    if (event.code === 'Enter' || event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
      if (event.code === 'Enter') this._enterDownSeen = true;
    }
  },

  // 挑战待机：↑↓ 在「开始挑战 / 弹奏校准」间切换焦点，确认键执行；练习中 ↓ 跳过当前音；返回键回选歌页
  onKeyUp(event) {
    if (!event) return;
    if (
      this._mode === 'challenge' &&
      this._showCalib &&
      (event.code === 'ArrowUp' || event.code === 'ArrowDown')
    ) {
      event.preventDefault();
      this.toggleActionFocus();
      return;
    }
    if (event.code === 'Enter') {
      event.preventDefault();
      const seen = this._enterDownSeen;
      this._enterDownSeen = false;
      if (!seen && Date.now() < (this._inputGuardUntil || 0)) {
        console.log('[Piano] ignore leaked enter keyup');
        return;
      }
      if (this._mode === 'challenge' && this._showCalib && this._btnFocus === 1) {
        this.openCalibration();
        return;
      }
      this.toggleCapture();
      return;
    }
    if (event.code === 'ArrowDown' && this.data.status === 'listening' && this._mode === 'practice') {
      event.preventDefault();
      this.skipCurrentNote();
    }
  },

  // Rokid Ring：挑战待机时左右滑动切换「开始挑战 / 弹奏校准」，点按执行（只在 keyup 处理，150ms 防抖）
  onRingEvent(event) {
    if (!event || event.type !== 'keyup') return;
    if (this._mode !== 'challenge' || !this._showCalib) return;
    if (event.code !== 'Swipe' && event.code !== 'Tap') return;
    const now = Date.now();
    if (now - this._lastRingAt < 150) {
      event.preventDefault();
      return;
    }
    this._lastRingAt = now;
    if (event.code === 'Swipe') {
      const direction = event.parameters && event.parameters.direction;
      if (direction === 'left' || direction === 'right') {
        event.preventDefault();
        this.toggleActionFocus();
      }
      return;
    }
    event.preventDefault();
    if (Date.now() < (this._inputGuardUntil || 0)) return;
    if (this._btnFocus === 1) this.openCalibration();
    else this.toggleCapture();
  },

  toggleActionFocus() {
    if (this._mode !== 'challenge' || !this._showCalib) return;
    this._btnFocus = this._btnFocus === 1 ? 0 : 1;
    this.refreshActionFocus();
  },

  refreshActionFocus() {
    const canCalib = this._mode === 'challenge' && this._showCalib;
    const calibFocused = canCalib && this._btnFocus === 1;
    this.setData({
      mainBtnClass: 'btn' + (calibFocused ? ' btn-ghost' : ' btn-active'),
      calibBtnClass: 'btn btn-ghost' + (calibFocused ? ' btn-active' : ''),
    });
  },

  // 挑战待机提示：直接显示当前已生效的校准值，便于确认校准/节拍器与判定使用同一偏移
  idleActionHint() {
    const calibText = this._calibCalibrated ? '校准 ' + formatLatency(this._calibLatencyMs) : '未校准';
    return calibText + ' · 确认键开始 · 滑动切换';
  },

  openCalibration() {
    if (this._mode !== 'challenge' || !this._showCalib) return;
    // 返回挑战页时焦点回到「开始挑战」，避免确认键再次进入校准
    this._btnFocus = 0;
    this.refreshActionFocus();
    console.log('[Piano] open calibrate', JSON.stringify({ song: this._song.id }));
    wx.navigateTo({
      url: '/pages/calibrate/index',
      fail: (err) => {
        console.error('[Piano] navigate calibrate failed', err && err.errMsg ? err.errMsg : err);
        this.setData({ errorText: '打开校准页失败，请重试' });
      },
    });
  },

  toggleCapture() {
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'listening') {
      this.stopCapture('已停止 · 确认键重来');
    } else {
      this.startCapture();
    }
  },

  // 动画循环：只在滚动/反馈期间运行，避免空转
  ensureAnimLoop() {
    if (this._animTimer) return;
    this._animTimer = setInterval(() => this.animStep(), FRAME_MS);
  },

  stopAnimLoop() {
    if (this._animTimer) {
      clearInterval(this._animTimer);
      this._animTimer = null;
    }
  },

  // 第一个音的琴键提醒：仅在挑战待机/请求权限/倒计时阶段显示（低频 8fps 重绘琴键画布）
  shouldShowFirstHint() {
    if (this._mode !== 'challenge' || typeof this._firstHintMidi !== 'number') return false;
    const status = this.data.status;
    return status === 'idle' || status === 'starting' || status === 'countdown';
  },

  ensureHintLoop() {
    if (!this.shouldShowFirstHint()) {
      this.stopHintLoop();
      return;
    }
    if (this._hintTimer) return;
    this._hintTimer = setInterval(() => {
      if (this.shouldShowFirstHint()) this.drawKeys();
      else this.stopHintLoop();
    }, 120);
  },

  stopHintLoop() {
    if (this._hintTimer) {
      clearInterval(this._hintTimer);
      this._hintTimer = null;
    }
  },

  startScroll(toBeat, durationMs) {
    this._scrollFrom = this._scrollBeat;
    this._scrollTo = toBeat;
    this._scrollStart = performance.now();
    this._scrollDuration = Math.max(80, durationMs);
    this._scrollActive = true;
    this.ensureAnimLoop();
  },

  animStep() {
    const now = performance.now();
    if (this._mode === 'challenge') {
      this.challengeAnimStep(now);
      return;
    }
    let needRoll = false;
    if (this._scrollActive) {
      const progress = Math.min(1, (now - this._scrollStart) / this._scrollDuration);
      const eased = 1 - Math.pow(1 - progress, 3); // ease-out：先快后稳
      this._scrollBeat = this._scrollFrom + (this._scrollTo - this._scrollFrom) * eased;
      if (progress >= 1) {
        this._scrollBeat = this._scrollTo;
        this._scrollActive = false;
      }
      needRoll = true;
    }
    if (this._feedbackUntil && now >= this._feedbackUntil) {
      this._hitMidi = null;
      this._wrongMidi = null;
      this._feedbackUntil = 0;
      this.drawKeys();
    }
    if (needRoll) this.drawLane();
    if (!this._scrollActive && !this._feedbackUntil) {
      this.stopAnimLoop();
      if (this._pendingFinish) {
        const stats = this._pendingFinish;
        this._pendingFinish = null;
        this.completeRun(stats);
      }
    }
  },

  buildStatsPatch(stats) {
    const notes = this._song.notes;
    const layout = this._layout;
    return {
      currentName: stats.index < notes.length ? noteName(notes[stats.index].midi) : '--',
      currentFinger: stats.index < notes.length ? fingerText(notes[stats.index]) : '--',
      progressText: stats.matched + ' / ' + stats.total,
      judgeLabel: '错/跳',
      judgeText: stats.wrong + ' / ' + stats.missed,
      barText: barBeatFor(layout, stats.index).text,
    };
  },

  buildChallengePatch() {
    const notes = this._song.notes;
    const nextIdx = Math.min(this._judgeNext, Math.max(0, notes.length - 1));
    const hits = this._nice + this._good + this._delayCount;
    return {
      currentName: this._judgeNext < notes.length ? noteName(notes[nextIdx].midi) : '--',
      currentFinger: this._judgeNext < notes.length ? fingerText(notes[nextIdx]) : '--',
      progressText: hits + ' / ' + notes.length,
      judgeLabel: '连击',
      judgeText: String(this._combo),
      barText: barBeatFor(this._layout, nextIdx).text,
      headerTitle: headerTitleOf(this._song) + ' · 挑战',
      summaryText:
        'nice ' + this._nice + ' · good ' + this._good + ' · delay ' + this._delayCount + ' · miss ' + this._missCount,
    };
  },

  // 挑战模式动画帧：轨道按曲目原速匀速下落，检查超时 miss 与评价动效
  challengeAnimStep(now) {
    // 注意：不能用 this.data.status 判断（setData 异步，首帧会读到旧值并提前停掉循环），使用同步内部标志 _listening
    if (!this._listening) {
      if (this._countdownRunning) {
        // 倒计时 3 拍预滚动：轨道按曲目节拍下落，到 GO 时 scrollBeat 正好到 0（第一音压线）
        const cdElapsed = Math.max(0, now - this._countdownStartedAt);
        const beat = Math.min(0, -CHALLENGE_PREROLL_BEATS + cdElapsed / this._beatMs);
        this._scrollBeat = beat;
        this.drawLane();
        return;
      }
      if (this._resultVisible && this._resultAnimAt) {
        // 结算动画播放中：持续重绘直到动画结束，再画一帧最终静止画面并停止循环
        if (now - this._resultAnimAt <= RESULT_ANIM_MS) {
          this.drawLane();
          return;
        }
        this._resultAnimAt = 0;
        this.drawLane();
      }
      if (this._feedbackUntil && now >= this._feedbackUntil) {
        this._hitMidi = null;
        this._wrongMidi = null;
        this._feedbackUntil = 0;
        this.drawKeys();
      }
      if (!this._feedbackUntil) this.stopAnimLoop();
      return;
    }
    this._animFrames += 1;
    const elapsed = Math.max(0, now - this._startedAt);
    this._scrollBeat = elapsed / this._beatMs - CHALLENGE_LEAD_BEATS;
    this.scheduleMetronome();
    const latency = this._calibLatencyMs || 0;
    // 判定时间统一使用相对 listening 开始的毫秒数（与 tIdeal 同一时间基准）
    this.flushChallengeMisses(elapsed - latency);
    if (this._feedbackUntil && now >= this._feedbackUntil) {
      this._hitMidi = null;
      this._wrongMidi = null;
      this._feedbackUntil = 0;
      this.drawKeys();
    }
    this.drawLane();
    if (this._challengeFinishAt && now >= this._challengeFinishAt) {
      this._challengeFinishAt = 0;
      this.completeChallengeRun();
    }
  },

  // 超过判定窗口仍未弹奏的音记为 miss（adjustedNow：相对 listening 开始并扣除校准延迟的毫秒数）
  flushChallengeMisses(adjustedNow) {
    const notes = this._song.notes;
    const leadMs = CHALLENGE_LEAD_BEATS * this._beatMs;
    while (this._judgeNext < notes.length) {
      const ideal = leadMs + notes[this._judgeNext].startBeat * this._beatMs;
      if (adjustedNow <= ideal + CHALLENGE_MAX_WINDOW_MS) break;
      this.applyChallengeGrade('miss', 0, this._judgeNext, performance.now());
    }
  },

  applyChallengeGrade(grade, deltaMs, index, now) {
    const notes = this._song.notes;
    if (grade === 'miss') {
      this._missCount += 1;
      this._combo = 0;
    } else {
      if (grade === 'nice') this._nice += 1;
      else if (grade === 'good') this._good += 1;
      else this._delayCount += 1;
      this._combo += 1;
      if (this._combo > this._maxCombo) this._maxCombo = this._combo;
      if (index >= 0 && index < notes.length) this.showFeedback('hit', notes[index].midi);
    }
    this._judgeNext = Math.max(this._judgeNext, index + 1);
    this._effect = { label: grade, deltaMs: deltaMs || 0, bornAt: now };
    const total = notes.length;
    const hits = this._nice + this._good + this._delayCount;
    const nextIdx = this._judgeNext;
    this.setData({
      progressText: hits + ' / ' + total,
      judgeLabel: '连击',
      judgeText: String(this._combo),
      summaryText:
        'nice ' + this._nice + ' · good ' + this._good + ' · delay ' + this._delayCount + ' · miss ' + this._missCount,
      currentName: nextIdx < total ? noteName(notes[nextIdx].midi) : '--',
      currentFinger: nextIdx < total ? fingerText(notes[nextIdx]) : '--',
      barText: barBeatFor(this._layout, Math.min(nextIdx, total - 1)).text,
    });
    console.log(
      '[Piano] judge',
      JSON.stringify({
        song: this._song.id,
        mode: 'challenge',
        grade: grade,
        deltaMs: Math.round(deltaMs || 0),
        rawDeltaMs: grade === 'miss' ? 0 : Math.round((deltaMs || 0) + (this._calibLatencyMs || 0)),
        index: index,
        midi: index >= 0 && index < total ? notes[index].midi : null,
        nice: this._nice,
        good: this._good,
        delay: this._delayCount,
        miss: this._missCount,
        combo: this._combo,
        maxCombo: this._maxCombo,
        next: this._judgeNext,
        latencyMs: this._calibLatencyMs || 0,
      })
    );
    if (this._judgeNext >= total && !this._challengeFinishAt) {
      this._challengeFinishAt = now + 600;
    }
  },

  // 挑战模式起音判定：用校准延迟补偿后与理想时刻比较
  handleChallengeOnset(midi, now) {
    const notes = this._song.notes;
    const latency = this._calibLatencyMs || 0;
    // 相对 listening 开始的毫秒数，再减去校准延迟，与 tIdeal 同一时间基准
    const adjusted = now - this._startedAt - latency;
    const leadMs = CHALLENGE_LEAD_BEATS * this._beatMs;
    this.flushChallengeMisses(adjusted);
    const j = this._judgeNext;
    if (j >= notes.length) return;
    let found = -1;
    let bestAbs = Infinity;
    let bestDelta = 0;
    const maxLook = Math.min(notes.length - 1, j + 2);
    for (let k = j; k <= maxLook; k++) {
      if (notes[k].midi !== midi) continue;
      const ideal = leadMs + notes[k].startBeat * this._beatMs;
      const delta = adjusted - ideal;
      const abs = Math.abs(delta);
      if (abs > CHALLENGE_MAX_WINDOW_MS) continue;
      if (abs < bestAbs) {
        bestAbs = abs;
        bestDelta = delta;
        found = k;
      }
    }
    if (found === -1) {
      // 附近没有对应音符：仅做琴键错误反馈，不计评价
      console.log(
        '[Piano] judge ignore',
        JSON.stringify({ midi: midi, name: noteName(midi), adjustedMs: Math.round(adjusted), next: j })
      );
      this.showFeedback('wrong', midi);
      return;
    }
    for (let k = j; k < found; k++) {
      this.applyChallengeGrade('miss', 0, k, now);
    }
    const grade = bestAbs <= CHALLENGE_NICE_MS ? 'nice' : bestAbs <= CHALLENGE_GOOD_MS ? 'good' : 'delay';
    this.applyChallengeGrade(grade, bestDelta, found, now);
  },

  challengeTick(result, frameMs, now) {
    const rawMidi = result.voiced ? result.midi : null;
    if (rawMidi === null) {
      this._cPendingMidi = null;
      this._cPendingCount = 0;
    } else if (rawMidi === this._cPendingMidi) {
      this._cPendingCount += 1;
    } else {
      this._cPendingMidi = rawMidi;
      this._cPendingCount = 1;
    }
    const voiced = this._cPendingMidi !== null && this._cPendingCount >= 2;
    const midi = voiced ? this._cPendingMidi : null;
    let onset = false;
    if (voiced && !this._cPrevVoiced) {
      if (!(midi === this._cLastConfirmedMidi && now - this._cLastOnsetTime < 90)) onset = true;
    } else if (voiced && this._cPrevVoiced && midi !== this._cPrevMidi) {
      onset = true;
    } else if (voiced && this._cPrevVoiced && midi === this._cPrevMidi) {
      const rms = result.rms;
      if (
        now - this._cLastOnsetTime >= 90 &&
        rms > 0.03 &&
        rms > this._cPrevRms * 1.55 &&
        rms > this._cLastOnsetRms * 0.35
      ) {
        onset = true;
      }
    }
    this._cPrevVoiced = voiced;
    this._cPrevMidi = midi;
    this._cPrevRms = result.rms;
    if (voiced) this._cLastConfirmedMidi = midi;
    if (onset) {
      this._cLastOnsetTime = now;
      this._cLastOnsetRms = result.rms;
      this.handleChallengeOnset(midi, now);
    }
    if (now - this._lastLogAt >= 3000) {
      this._lastLogAt = now;
      console.log(
        '[Piano] stats',
        JSON.stringify({
          song: this._song.id,
          mode: 'challenge',
          judge: {
            next: this._judgeNext,
            nice: this._nice,
            good: this._good,
            delay: this._delayCount,
            miss: this._missCount,
            combo: this._combo,
            maxCombo: this._maxCombo,
            latencyMs: this._calibLatencyMs || 0,
          },
          rms: Number(result.rms.toFixed(4)),
          frameMs: Number(frameMs.toFixed(2)),
          tick: this._tickCount,
          animFrames: this._animFrames,
          scrollBeat: Number(this._scrollBeat.toFixed(2)),
          listeningFlag: this._listening,
        })
      );
    }
  },

  completeChallengeRun() {
    const notes = this._song.notes;
    const total = notes.length;
    const hits = this._nice + this._good + this._delayCount;
    const elapsed = this._startedAt ? ((performance.now() - this._startedAt) / 1000).toFixed(1) : '--';
    this._listening = false;
    this.stopAnimLoop();
    this.stopHintLoop();
    this._challengeFinishAt = 0;
    this._pendingFinish = null;
    this._feedbackUntil = 0;
    this._hitMidi = null;
    this._wrongMidi = null;
    this._effect = null;
    this._showCalib = true;
    this._btnFocus = 0;
    const rankInfo = challengeRankOf(this._nice, this._good, this._delayCount, total);
    this._resultVisible = true;
    this._resultAnimAt = performance.now();
    this._resultRank = rankInfo.rank;
    this._resultRatio = rankInfo.ratio;
    this._resultTotal = total;
    const base = this.buildChallengePatch();
    const patch = Object.assign(base, {
      status: 'finished',
      statusText: '已完成',
      buttonText: '再来一次',
      hint: this.idleActionHint(),
      showCalib: true,
      currentName: '--',
      currentFinger: '--',
      progressText: hits + ' / ' + total,
      summaryText:
        'nice ' +
        this._nice +
        ' · good ' +
        this._good +
        ' · delay ' +
        this._delayCount +
        ' · miss ' +
        this._missCount +
        ' · 最大连击 ' +
        this._maxCombo,
      countdownText: '',
    });
    this.setData(patch);
    this.refreshActionFocus();
    this.drawLane();
    this.drawKeys();
    console.log(
      '[Piano] challenge done',
      JSON.stringify({
        song: this._song.id,
        nice: this._nice,
        good: this._good,
        delay: this._delayCount,
        miss: this._missCount,
        maxCombo: this._maxCombo,
        rank: rankInfo.rank,
        ratio: Number(rankInfo.ratio.toFixed(3)),
        elapsed: elapsed + 's',
        latencyMs: this._calibLatencyMs || 0,
      })
    );
    this.finishRun();
    this.ensureAnimLoop();
  },

  // 绘制滚动层（拍点/小节线、音符块、判定线）；anchorBeat 由动画插值得到，实现平滑下落
  drawLane() {
    const ctx = this._rollCtx;
    if (!ctx) return;
    const layout = this._layout;
    const notes = this._song.notes;
    const activeIndex = this._mode === 'challenge' ? this._judgeNext : this._follower.getSnapshot().index;
    const anchorBeat = this._scrollBeat;
    const showConsumed = this._mode !== 'challenge' && this._scrollActive;

    // 背景
    ctx.fillStyle = '#000000';
    ctx.fillRect(0, 0, CANVAS_W, CANVAS_H);

    // 小节线与拍点线：小节起点用 40% 线 + 小节编号，其余拍用 8% 细线；只画在判定线上方
    const beatPx = layout.beatPx;
    const visibleAheadBeats = layout.visibleAheadBeats;
    const firstBeat = Math.max(0, Math.floor(anchorBeat) - 1);
    const lastBeat = Math.floor(anchorBeat + visibleAheadBeats);
    for (let b = firstBeat; b <= lastBeat; b++) {
      const y = JUDGE_Y - (b - anchorBeat) * beatPx;
      if (y < 0 || y >= JUDGE_Y - 2) continue;
      const isMeasure = b % layout.beatsPerBar === 0;
      ctx.fillStyle = isMeasure ? 'rgba(64,255,94,0.4)' : 'rgba(64,255,94,0.08)';
      ctx.fillRect(0, y, CANVAS_W, 1);
      if (isMeasure) {
        ctx.fillStyle = 'rgba(64,255,94,0.4)';
        ctx.font = '11px monospace';
        ctx.textAlign = 'left';
        ctx.textBaseline = 'top';
        ctx.fillText(String(Math.floor(b / layout.beatsPerBar) + 1), 4, y - 15 > 0 ? y - 15 : 2);
      }
    }

    // 音符块：当前及之后的音；滚动中额外绘制刚消耗的音（滑入琴键被遮挡）
    // 按可见拍数窗口绘制（不再按 120 音分块），长曲目也不会在块边界漏画即将进入视野的音符
    const firstNote = Math.max(0, showConsumed ? activeIndex - 1 : activeIndex);
    for (let i = firstNote; i < notes.length; i++) {
      const note = notes[i];
      if (note.startBeat - anchorBeat > visibleAheadBeats) break;
      const geo = layout.geos[i] || noteGeometry(layout, note.midi);
      const height = geo.height ? geo.height : Math.max(4, note.durBeats * beatPx - NOTE_GAP_PX);
      const bottomY = JUDGE_Y - (note.startBeat - anchorBeat) * beatPx;
      if (bottomY <= 0 || bottomY - height >= CANVAS_H) continue;
      const top = bottomY - height;
      const radius = geo.radius ? geo.radius : Math.max(1, Math.min(12, geo.width / 2, height / 2));
      ctx.beginPath();
      ctx.roundRect(geo.left, top, geo.width, height, radius);
      if (i === activeIndex) {
        // 当前音：高亮实心 + 粗描边
        ctx.fillStyle = 'rgba(64,255,94,0.85)';
        ctx.strokeStyle = '#40ff5e';
        ctx.lineWidth = 2;
      } else if (i < activeIndex) {
        // 正在消耗/落入琴键的音符
        ctx.fillStyle = 'rgba(64,255,94,0.55)';
        ctx.strokeStyle = 'rgba(64,255,94,0.9)';
        ctx.lineWidth = 1.5;
      } else {
        // 待弹音符：亮色半透明填充，提升在黑色轨道上的可见度
        ctx.fillStyle = 'rgba(64,255,94,0.35)';
        ctx.strokeStyle = 'rgba(64,255,94,0.85)';
        ctx.lineWidth = 1.5;
      }
      ctx.fill();
      ctx.stroke();
    }

    // 判定线
    ctx.fillStyle = 'rgba(64,255,94,0.6)';
    ctx.fillRect(0, JUDGE_Y - 1, CANVAS_W, 1);

    // 挑战模式评价动效：NICE/GOOD/DELAY/MISS 文字上浮渐隐 + 扩散圆环（Canvas 绘制，避免动态 style）
    if (this._mode === 'challenge' && this._effect) {
      const age = performance.now() - this._effect.bornAt;
      if (age >= 0 && age <= EFFECT_MS) {
        const p = Math.min(1, age / EFFECT_MS);
        const alpha = Math.max(0, 1 - p * p);
        const label = String(this._effect.label || '').toUpperCase();
        let size = 16;
        if (label === 'NICE') size = 24;
        else if (label === 'GOOD') size = 19;
        const cx = CANVAS_W / 2;
        const cy = 92 - p * 22;
        ctx.strokeStyle = 'rgba(64,255,94,' + (alpha * 0.5).toFixed(3) + ')';
        ctx.lineWidth = 2;
        ctx.beginPath();
        ctx.arc(cx, cy, 20 + p * 22, 0, Math.PI * 2);
        ctx.stroke();
        ctx.fillStyle = 'rgba(64,255,94,' + alpha.toFixed(3) + ')';
        ctx.font = size + 'px monospace';
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.fillText(label, cx, cy);
        if (label !== 'MISS') {
          const d = Math.round(this._effect.deltaMs || 0);
          ctx.font = '11px monospace';
          ctx.fillText((d > 0 ? '+' : '') + d + 'ms', cx, cy + size / 2 + 10);
        }
      }
    }
    // 挑战结算动画（Canvas 绘制，静态停留在最后一帧直到再来一次/离开）
    if (this._mode === 'challenge' && this._resultVisible) {
      this.drawResultPanel(ctx);
    }
    ctx.flush();
  },

  // 结算面板：黑底绿框卡片 + 评级圆环/弹出 + 四档计数滚动 + 完成率进度条（单一绿色通道）
  drawResultPanel(ctx) {
    const now = performance.now();
    const t = this._resultAnimAt > 0 ? Math.max(0, now - this._resultAnimAt) : RESULT_ANIM_MS;
    const fade = Math.min(1, t / 220);
    const pop = Math.min(1, t / 320);
    const countP = Math.min(1, t / 760);
    const eased = 1 - Math.pow(1 - countP, 3);
    const total = this._resultTotal || this._song.notes.length || 1;
    const hits = this._nice + this._good + this._delayCount;
    const cardX = 36;
    const cardY = 8;
    const cardW = CANVAS_W - 72;
    const cardH = 116;

    // 卡片底层（先压黑轨道，避免文字与音符/拍点线重叠）
    ctx.fillStyle = 'rgba(0,0,0,0.88)';
    ctx.fillRect(0, 0, CANVAS_W, JUDGE_Y - 2);
    ctx.beginPath();
    ctx.roundRect(cardX, cardY, cardW, cardH, 12);
    ctx.fillStyle = '#000000';
    ctx.fill();
    ctx.strokeStyle = 'rgba(64,255,94,' + (0.4 + 0.6 * fade).toFixed(3) + ')';
    ctx.lineWidth = 2;
    ctx.stroke();

    // 左侧：评级圆环 + 扩散环 + 评级字母
    const rankCx = cardX + 56;
    const rankCy = cardY + 64;
    ctx.fillStyle = 'rgba(64,255,94,' + (0.6 * fade).toFixed(3) + ')';
    ctx.font = '10px monospace';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText('RANK', rankCx, cardY + 17);
    if (t < 620) {
      const pulse = t / 620;
      ctx.strokeStyle = 'rgba(64,255,94,' + ((1 - pulse) * 0.5).toFixed(3) + ')';
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(rankCx, rankCy, 26 + pulse * 20, 0, Math.PI * 2);
      ctx.stroke();
    }
    const rankR = 26 * (0.72 + 0.28 * pop);
    ctx.beginPath();
    ctx.arc(rankCx, rankCy, rankR, 0, Math.PI * 2);
    ctx.fillStyle = 'rgba(64,255,94,0.4)';
    ctx.fill();
    ctx.strokeStyle = '#40ff5e';
    ctx.lineWidth = 2;
    ctx.stroke();
    ctx.fillStyle = 'rgba(64,255,94,' + fade.toFixed(3) + ')';
    ctx.font = Math.round(24 + 14 * pop) + 'px monospace';
    ctx.fillText(this._resultRank || 'D', rankCx, rankCy + 1);

    // 右侧：标题 + 分档统计（数字滚动到最终值）+ 完成率进度条
    const leftX = cardX + 100;
    const rightX = cardX + cardW - 14;
    ctx.textAlign = 'left';
    ctx.textBaseline = 'top';
    ctx.fillStyle = 'rgba(64,255,94,' + fade.toFixed(3) + ')';
    ctx.font = '18px monospace';
    ctx.fillText('挑战完成', leftX, cardY + 11);

    const niceShown = Math.round(this._nice * eased);
    const goodShown = Math.round(this._good * eased);
    const delayShown = Math.round(this._delayCount * eased);
    const missShown = Math.round(this._missCount * eased);
    ctx.font = '13px monospace';
    ctx.fillStyle = 'rgba(64,255,94,' + (0.9 * fade).toFixed(3) + ')';
    ctx.fillText('NICE ' + niceShown + '   GOOD ' + goodShown, leftX, cardY + 38);
    ctx.fillStyle = 'rgba(64,255,94,' + (0.6 * fade).toFixed(3) + ')';
    ctx.fillText('DELAY ' + delayShown + '   MISS ' + missShown, leftX, cardY + 57);
    ctx.font = '11px monospace';
    const comboShown = Math.round(this._maxCombo * eased);
    const hitsShown = Math.round(hits * eased);
    ctx.fillText('最大连击 ' + comboShown + ' · 命中 ' + hitsShown + ' / ' + total, leftX, cardY + 76);

    const barX = leftX;
    const barY = cardY + 96;
    const barW = 196;
    const barH = 6;
    ctx.beginPath();
    ctx.roundRect(barX, barY, barW, barH, 3);
    ctx.fillStyle = 'rgba(64,255,94,0.08)';
    ctx.fill();
    ctx.strokeStyle = 'rgba(64,255,94,' + (0.4 * fade).toFixed(3) + ')';
    ctx.lineWidth = 1;
    ctx.stroke();
    const fillW = Math.max(0, barW * this._resultRatio * eased);
    if (fillW > 2) {
      ctx.beginPath();
      ctx.roundRect(barX, barY, fillW, barH, 3);
      ctx.fillStyle = 'rgba(64,255,94,' + (0.9 * fade).toFixed(3) + ')';
      ctx.fill();
    }
    ctx.textAlign = 'right';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = 'rgba(64,255,94,' + (0.9 * fade).toFixed(3) + ')';
    ctx.font = '11px monospace';
    ctx.fillText(Math.round(this._resultRatio * 100 * eased) + '%', rightX, barY + barH / 2);
  },

  // 绘制琴键层（独立 Canvas，仅在初始化或对错反馈变化时重绘）
  drawKeys() {
    const ctx = this._keysCtx;
    if (!ctx) return;
    const layout = this._layout;
    const hit = this._hitMidi;
    const wrong = this._wrongMidi;
    ctx.fillStyle = '#000000';
    ctx.fillRect(0, 0, CANVAS_W, KEYBOARD_H);

    // 白键
    for (let m = layout.displayLow; m <= layout.displayHigh; m++) {
      if (!isWhiteMidi(m)) continue;
      const idx = layout.whiteIndex[m];
      const x = idx * layout.whiteW;
      const w = layout.whiteW - 1;
      let fill = '#40ff5e';
      let stroke = '';
      let labelColor = '#000000';
      if (m === hit) {
        fill = '#000000';
        stroke = '#40ff5e';
        labelColor = '#40ff5e';
      } else if (m === wrong) {
        fill = '#40ff5e';
        stroke = '#000000';
      }
      ctx.fillStyle = fill;
      ctx.fillRect(x, 0, w, KEYBOARD_H);
      if (stroke) {
        ctx.strokeStyle = stroke;
        ctx.lineWidth = 2;
        ctx.strokeRect(x + 1, 1, w - 2, KEYBOARD_H - 2);
      }
      ctx.fillStyle = labelColor;
      ctx.font = '10px monospace';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'bottom';
      ctx.fillText(noteName(m), x + w / 2, KEYBOARD_H - 4);
    }
    // 黑键
    for (let m = layout.displayLow; m <= layout.displayHigh; m++) {
      if (isWhiteMidi(m)) continue;
      const before = layout.whiteIndex[m - 1];
      if (before === undefined) continue;
      const x = (before + 1) * layout.whiteW - layout.blackW / 2;
      const w = layout.blackW;
      const h = 27;
      let fill = '#000000';
      let stroke = 'rgba(64,255,94,0.4)';
      let lineWidth = 1;
      if (m === hit) {
        fill = '#40ff5e';
        stroke = '#40ff5e';
      } else if (m === wrong) {
        fill = 'rgba(64,255,94,0.08)';
        stroke = 'rgba(64,255,94,0.6)';
        lineWidth = 2;
      }
      ctx.fillStyle = fill;
      ctx.fillRect(x, 0, w, h);
      ctx.strokeStyle = stroke;
      ctx.lineWidth = lineWidth;
      ctx.strokeRect(x + lineWidth / 2, lineWidth / 2, w - lineWidth, h - lineWidth);
    }
    // 挑战待机/倒计时：第一个音的琴键呼吸提醒
    this.drawFirstKeyHint(ctx, layout);
    ctx.flush();
  },

  // 给第一个音对应的琴键加提醒特效：白键压黑呼吸+亮框+音名，黑键点亮呼吸+亮框，顶部倒三角随呼吸下沉
  drawFirstKeyHint(ctx, layout) {
    if (!this.shouldShowFirstHint()) return;
    const midi = this._firstHintMidi;
    if (typeof midi !== 'number') return;
    if (midi < layout.displayLow || midi > layout.displayHigh) return;
    const pulse = (Math.sin(performance.now() / 150) + 1) / 2;
    const isWhite = isWhiteMidi(midi);
    let x = 0;
    let w = 0;
    let h = 0;
    if (isWhite) {
      const idx = layout.whiteIndex[midi];
      if (idx === undefined) return;
      x = idx * layout.whiteW;
      w = layout.whiteW - 1;
      h = KEYBOARD_H;
    } else {
      const before = layout.whiteIndex[midi - 1];
      if (before === undefined) return;
      x = (before + 1) * layout.whiteW - layout.blackW / 2;
      w = layout.blackW;
      h = 27;
    }
    if (isWhite) {
      ctx.fillStyle = 'rgba(0,0,0,' + (0.15 + 0.45 * pulse).toFixed(3) + ')';
      ctx.fillRect(x, 0, w, h);
      ctx.strokeStyle = 'rgba(64,255,94,' + (0.5 + 0.5 * pulse).toFixed(3) + ')';
      ctx.lineWidth = 2;
      ctx.strokeRect(x + 1, 1, w - 2, h - 2);
      ctx.fillStyle = '#40ff5e';
      ctx.font = '10px monospace';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'bottom';
      ctx.fillText(noteName(midi), x + w / 2, h - 4);
    } else {
      ctx.fillStyle = 'rgba(64,255,94,' + (0.3 + 0.6 * pulse).toFixed(3) + ')';
      ctx.fillRect(x + 1, 1, w - 2, h - 2);
      ctx.strokeStyle = 'rgba(64,255,94,' + (0.5 + 0.5 * pulse).toFixed(3) + ')';
      ctx.lineWidth = 2;
      ctx.strokeRect(x + 1, 1, w - 2, h - 2);
    }
    // 顶部倒三角提示：白键用绿色、黑键用黑色保证对比
    const cx = x + w / 2;
    const my = 4 + pulse * 4;
    ctx.fillStyle = isWhite ? '#40ff5e' : '#000000';
    ctx.beginPath();
    ctx.moveTo(cx - 5, my);
    ctx.lineTo(cx + 5, my);
    ctx.lineTo(cx, my + 6);
    ctx.closePath();
    ctx.fill();
  },

  // 琴键反馈：对 = 白键反色 / 黑键点亮；错 = 白键黑边 / 黑键轻填充描边（420ms 后恢复）
  showFeedback(kind, midi) {
    // 挑战模式按键反馈延迟无法消除，先关闭琴键按压/错误高亮反馈，只保留判分与评价动效
    if (this._mode === 'challenge') return;
    if (typeof midi !== 'number') return;
    const layout = this._layout;
    if (midi < layout.displayLow || midi > layout.displayHigh) return;
    if (kind === 'hit') {
      this._hitMidi = midi;
      this._wrongMidi = null;
    } else {
      this._wrongMidi = midi;
    }
    this._feedbackUntil = performance.now() + FEEDBACK_MS;
    this.drawKeys();
    this.ensureAnimLoop();
  },

  skipCurrentNote() {
    if (this.data.status !== 'listening') return;
    const outcome = this._follower.skip();
    if (outcome.type !== 'manual-skip') return;
    const stats = this._follower.getSnapshot();
    console.log(
      '[Piano] event',
      JSON.stringify({
        type: 'manual-skip',
        song: this._song.id,
        midi: outcome.midi,
        index: stats.index,
        matched: stats.matched,
        missed: stats.missed,
        wrong: stats.wrong,
      })
    );
    this.startScroll(anchorBeatFor(this._song.notes, stats.index), 160);
    this.setData(this.buildStatsPatch(stats));
    if (stats.completed) this._pendingFinish = stats;
  },

  completeRun(stats) {
    const elapsed = this._startedAt ? ((performance.now() - this._startedAt) / 1000).toFixed(1) : '--';
    this._listening = false;
    this.stopAnimLoop();
    this._scrollActive = false;
    this._pendingFinish = null;
    this._feedbackUntil = 0;
    this._hitMidi = null;
    this._wrongMidi = null;
    const patch = this.buildStatsPatch(stats);
    patch.status = 'finished';
    patch.statusText = '已完成';
    patch.buttonText = '重新开始';
    patch.hint = '已完成 · 确认键重来 · 返回键选曲';
    patch.summaryText = '用时 ' + elapsed + 's · 错音 ' + stats.wrong + ' · 跳过 ' + stats.missed;
    patch.countdownText = '';
    this.setData(patch);
    this.drawLane();
    this.drawKeys();
    this.finishRun();
  },

  // 采集约束保持字面量，便于 aix check 静态确认权限使用；真机实测 omnidirectional 最稳定
  requestStream() {
    return navigator.mediaDevices.getUserMedia({
      audio: { captureSource: 'microphone', microphoneMode: 'omnidirectional' },
    });
  },

  // 初始化音效输出上下文（仅挑战模式的倒计时与节拍器使用；失败不影响主流程）
  async prepareSfx() {
    try {
      if (!this._sfxContext || this._sfxContext.state === 'closed') {
        this._sfxContext = new AudioContext();
      }
      if (this._sfxContext.state === 'suspended') {
        await this._sfxContext.resume();
      }
    } catch (error) {
      console.warn('[Piano] 音效输出初始化失败', error && error.message ? error.message : error);
      this._sfxContext = null;
    }
  },

  // 立即播放短提示音（倒计时 / 开始提示）；type 默认 sine
  playCue(frequency, durationMs, volume, type) {
    const ctx = this._sfxContext;
    if (!ctx || ctx.state === 'closed') return;
    try {
      const now = ctx.currentTime;
      const dur = durationMs / 1000;
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.type = type || 'sine';
      osc.frequency.value = frequency;
      gain.gain.setValueAtTime(0.0001, now);
      gain.gain.exponentialRampToValueAtTime(volume, now + 0.008);
      gain.gain.exponentialRampToValueAtTime(0.0001, now + dur);
      osc.connect(gain);
      gain.connect(ctx.destination);
      osc.start(now);
      osc.stop(now + dur + 0.01);
    } catch (error) {
      console.warn('[Piano] 提示音播放失败', error && error.message ? error.message : error);
    }
  },

  // 按音频时钟精确排程节拍器“嗒”声；频率高于音高检测上限且时长很短，降低麦克风拾取干扰
  playTickAt(when, accent) {
    const ctx = this._sfxContext;
    if (!ctx || ctx.state === 'closed') return;
    try {
      const dur = accent ? 0.034 : 0.024;
      const volume = accent ? 0.45 : 0.32;
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.type = 'square';
      osc.frequency.value = accent ? 3000 : 2500;
      gain.gain.setValueAtTime(0.0001, when);
      gain.gain.exponentialRampToValueAtTime(volume, when + 0.004);
      gain.gain.exponentialRampToValueAtTime(0.0001, when + dur);
      osc.connect(gain);
      gain.connect(ctx.destination);
      osc.start(when);
      osc.stop(when + dur + 0.012);
    } catch (error) {
      console.warn('[Piano] 节拍器播放失败', error && error.message ? error.message : error);
    }
  },

  // 启动节拍器：第 0 拍位置由“开始提示音”占位，从第 1 个引入拍开始按 bpm 打拍，小节首拍重音
  startMetronome() {
    const ctx = this._sfxContext;
    if (!ctx || ctx.state === 'closed') return;
    this._metroAudioStart = ctx.currentTime + 0.02;
    this._metroNextBeat = 1;
    console.log(
      '[Piano] metronome on',
      JSON.stringify({
        song: this._song.id,
        bpm: this._song.bpm || 100,
        beatMs: Math.round(this._beatMs),
        beatsPerBar: this._layout.beatsPerBar,
      })
    );
    this.scheduleMetronome();
  },

  scheduleMetronome() {
    const ctx = this._sfxContext;
    if (!ctx || ctx.state === 'closed' || !this._metroAudioStart) return;
    const beatSec = this._beatMs / 1000;
    const totalBeats = this._layout.totalMeasures * this._layout.beatsPerBar;
    const horizon = ctx.currentTime + 0.18;
    let guard = 0;
    while (guard < 4) {
      guard += 1;
      const songBeat = this._metroNextBeat - CHALLENGE_LEAD_BEATS;
      if (songBeat >= totalBeats) break;
      const when = this._metroAudioStart + this._metroNextBeat * beatSec;
      if (when > horizon) break;
      if (when >= ctx.currentTime - 0.05) {
        const accent = songBeat >= 0 && songBeat % this._layout.beatsPerBar === 0;
        this.playTickAt(when, accent);
      }
      this._metroNextBeat += 1;
    }
  },

  async startCapture() {
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'listening') return;
    this._showCalib = false;
    this._btnFocus = 0;
    // 开始新一局前清除上一局结算面板
    if (this._resultVisible) {
      this._resultVisible = false;
      this._resultAnimAt = 0;
      this.drawLane();
    }
    this.setData({
      status: 'starting',
      statusText: '请求权限',
      buttonText: '取消',
      hint: '正在请求麦克风权限',
      errorText: '',
      summaryText: '',
      countdownText: '',
      showCalib: false,
      mainBtnClass: 'btn btn-active',
      calibBtnClass: 'btn btn-ghost',
    });

    let stream = null;
    try {
      if (this._mode === 'challenge') {
        await this.prepareSfx();
      }
      if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== 'function') {
        throw new Error('当前环境不支持 getUserMedia');
      }
      try {
        stream = await this.requestStream();
      } catch (constraintError) {
        console.warn('[Piano] 指定采集约束失败，回退默认约束：', constraintError && constraintError.message);
        stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      }
      if (this.data.status !== 'starting') {
        stream.getTracks().forEach((track) => track.stop());
        return;
      }
      this._stream = stream;
      const track = stream.getAudioTracks()[0];
      const settings = track && typeof track.getSettings === 'function' ? track.getSettings() : {};

      const context = new AudioContext();
      this._context = context;
      if (context.state === 'suspended') await context.resume();
      const source = context.createMediaStreamSource(stream);
      const analyser = context.createAnalyser();
      analyser.fftSize = chooseFftSize(context.sampleRate);
      analyser.smoothingTimeConstant = 0;
      // 仅做分析，不连接 destination，避免扬声器回声
      source.connect(analyser);
      this._source = source;
      this._analyser = analyser;
      this._frame = new Float32Array(analyser.fftSize);

      this._follower = createFollower(this._song.notes, followerOptionsFor(this._song));
      const calib = getCalibration();
      this._calibLatencyMs = calib.latencyMs;
      this._calibCalibrated = calib.calibrated;
      this._listening = false;
      this._countdownRunning = false;
      this._countdownStartedAt = 0;
      this._animFrames = 0;
      this._tickCount = 0;
      this._lastUiAt = 0;
      this._lastLogAt = 0;
      this._lastLoggedMidi = null;
      this._lastPitchLogAt = 0;
      this._startedAt = 0;
      this._metroNextBeat = 0;
      this._metroAudioStart = 0;
      this._hitMidi = null;
      this._wrongMidi = null;
      this._feedbackUntil = 0;
      this._pendingFinish = null;
      // 挑战模式状态重置
      this._judgeNext = 0;
      this._nice = 0;
      this._good = 0;
      this._delayCount = 0;
      this._missCount = 0;
      this._combo = 0;
      this._maxCombo = 0;
      this._effect = null;
      this._challengeFinishAt = 0;
      this._resultVisible = false;
      this._resultAnimAt = 0;
      this._resultRank = 'D';
      this._resultRatio = 0;
      this._resultTotal = 0;
      this._cPrevVoiced = false;
      this._cPrevMidi = null;
      this._cPrevRms = 0;
      this._cPendingMidi = null;
      this._cPendingCount = 0;
      this._cLastConfirmedMidi = null;
      this._cLastOnsetTime = -Infinity;
      this._cLastOnsetRms = 0;
      this._scrollBeat =
        this._mode === 'challenge' ? -CHALLENGE_PREROLL_BEATS : anchorBeatFor(this._song.notes, 0);
      this._scrollActive = false;
      this.stopAnimLoop();
      console.log(
        '[Piano] capture started',
        JSON.stringify(
          Object.assign({}, settings, {
            song: this._song.id,
            mode: 'omnidirectional',
            playMode: this._mode,
            latencyMs: this._calibLatencyMs || 0,
            contextSampleRate: context.sampleRate,
            fftSize: analyser.fftSize,
          })
        )
      );

      const initial =
        this._mode === 'challenge'
          ? this.buildChallengePatch()
          : this.buildStatsPatch(this._follower.getSnapshot());
      if (this._mode === 'challenge') {
        // 挑战模式：3 拍倒计时同时作为音符下落引入（按曲目节拍），倒计时结束 GO 即第一音压线
        this._countdownValue = 3;
        this._countdownRunning = true;
        this._countdownStartedAt = performance.now();
        this._scrollBeat = -CHALLENGE_PREROLL_BEATS;
        this.setData(
          Object.assign(initial, {
            status: 'countdown',
            statusText: '预备',
            buttonText: '取消',
            hint: '3-2-1 后第一音开始',
            micInfo: context.sampleRate + ' Hz · omnidirectional',
            countdownText: '3',
            frameMs: '--',
            errorText: '',
            summaryText: 'nice 0 · good 0 · delay 0 · miss 0',
          })
        );
        this.drawLane();
        this.drawKeys();
        this.playCue(880, 130, 0.42);
        this.ensureAnimLoop();
        // 倒计时每拍显示一个数字，与后面的节拍器/曲目节奏保持同一速度
        const countdownStepMs = Math.max(240, Math.round(this._beatMs));
        console.log(
          '[Piano] countdown start',
          JSON.stringify({
            song: this._song.id,
            bpm: this._song.bpm || 100,
            stepMs: countdownStepMs,
            prerollBeats: CHALLENGE_PREROLL_BEATS,
          })
        );
        this._countdownTimer = setInterval(() => this.tickCountdown(), countdownStepMs);
      } else {
        // 练习模式去掉倒计时：立即开始识别，只显示“开始演奏，音符自动跟随”提示
        this.setData(
          Object.assign(initial, {
            status: 'listening',
            statusText: '练习中',
            buttonText: '停止采集',
            hint: '开始演奏，音符自动跟随',
            micInfo: context.sampleRate + ' Hz · omnidirectional',
            countdownText: '',
            frameMs: '--',
            errorText: '',
            summaryText: '',
          })
        );
        this._startedAt = performance.now();
        this._listening = true;
        this.stopHintLoop();
        this.drawLane();
        this.drawKeys();
        console.log('[Piano] practice listening started', JSON.stringify({ song: this._song.id }));
        this._timer = setInterval(() => this.tick(), HOP_MS);
      }
    } catch (error) {
      console.error('[Piano] 启动采集失败', error && error.message ? error.message : error);
      if (stream) {
        try {
          stream.getTracks().forEach((track) => track.stop());
        } catch (stopError) {
          console.warn('[Piano] stop stream', stopError && stopError.message);
        }
      }
      await this.releaseAudio();
      this._countdownRunning = false;
      this._countdownStartedAt = 0;
      this._showCalib = this._mode === 'challenge';
      this._btnFocus = 0;
      this.stopHintLoop();
      this.setData({
        status: 'error',
        statusText: '采集失败',
        buttonText: '重试',
        hint: '检查权限后确认键重试',
        errorText: error && error.message ? error.message : String(error),
        showCalib: this._showCalib,
      });
      this.refreshActionFocus();
      this.drawKeys();
    }
  },

  tickCountdown() {
    this._countdownValue -= 1;
    if (this._countdownValue > 0) {
      this.setData({ countdownText: String(this._countdownValue) });
      if (this._mode === 'challenge') this.playCue(880, 130, 0.42);
      return;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
    this._countdownRunning = false;
    this._countdownStartedAt = 0;
    this._startedAt = performance.now();
    this._listening = true;
    this._scrollBeat = 0;
    if (this._mode === 'challenge') {
      this.setData({
        status: 'listening',
        statusText: '挑战中',
        buttonText: '停止采集',
        hint: '第一拍已到 · 跟着节拍器弹',
        countdownText: '',
      });
      // 第 0 拍（GO）与第一音同拍：使用与校准首音/小节重音相同的 3000Hz 重音节拍器声，之后从第 1 拍继续
      if (this._sfxContext && this._sfxContext.state !== 'closed') {
        this.playTickAt(this._sfxContext.currentTime + 0.005, true);
      }
      this.startMetronome();
      this.stopHintLoop();
      this.drawLane();
      this.drawKeys();
      this.ensureAnimLoop();
    } else {
      // 兜底：练习模式不走倒计时，若触发则直接进入监听
      this.setData({
        status: 'listening',
        statusText: '练习中',
        buttonText: '停止采集',
        hint: '开始演奏，音符自动跟随',
        countdownText: '',
      });
    }
    this._timer = setInterval(() => this.tick(), HOP_MS);
  },

  async stopCapture(message) {
    if (this._timer) {
      clearInterval(this._timer);
      this._timer = null;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
    this._listening = false;
    this._countdownRunning = false;
    this._countdownStartedAt = 0;
    this.stopAnimLoop();
    this._scrollActive = false;
    this._pendingFinish = null;
    this._challengeFinishAt = 0;
    this._effect = null;
    this._feedbackUntil = 0;
    this._hitMidi = null;
    this._wrongMidi = null;
    this._showCalib = this._mode === 'challenge';
    this._btnFocus = 0;
    await this.releaseAudio();
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'listening') {
      const base =
        this._mode === 'challenge'
          ? this.buildChallengePatch()
          : this.buildStatsPatch(this._follower.getSnapshot());
      this.setData(
        Object.assign(base, {
          status: 'idle',
          statusText: '已停止',
          buttonText: this._mode === 'challenge' ? '开始挑战' : '开始练习',
          hint: message || '已停止',
          countdownText: '',
          showCalib: this._showCalib,
        })
      );
      this.refreshActionFocus();
      this.drawLane();
      this.drawKeys();
      // 停止后回到待机：挑战模式重新显示第一个音的琴键提醒
      this.ensureHintLoop();
    }
  },

  async releaseAudio() {
    if (this._source) {
      try {
        this._source.disconnect();
      } catch (error) {
        console.warn('[Piano] source.disconnect', error && error.message);
      }
      this._source = null;
    }
    this._analyser = null;
    this._frame = null;
    if (this._stream) {
      const stream = this._stream;
      this._stream = null;
      try {
        stream.getTracks().forEach((track) => track.stop());
      } catch (error) {
        console.warn('[Piano] stop tracks', error && error.message);
      }
    }
    if (this._context) {
      const context = this._context;
      this._context = null;
      try {
        await context.close();
      } catch (error) {
        console.warn('[Piano] context.close', error && error.message);
      }
    }
    if (this._sfxContext) {
      const sfxCtx = this._sfxContext;
      this._sfxContext = null;
      try {
        await sfxCtx.close();
      } catch (error) {
        console.warn('[Piano] sfx context.close', error && error.message);
      }
    }
    this._metroAudioStart = 0;
    this._metroNextBeat = 0;
  },

  finishRun() {
    this._listening = false;
    this._countdownRunning = false;
    this._countdownStartedAt = 0;
    if (this._timer) {
      clearInterval(this._timer);
      this._timer = null;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
    this.releaseAudio();
  },

  tick() {
    const analyser = this._analyser;
    const context = this._context;
    const frame = this._frame;
    if (!analyser || !context || !frame) return;

    let frameMs = 0;
    let result = null;
    try {
      const t0 = performance.now();
      analyser.getFloatTimeDomainData(frame);
      result = detectPitch(frame, context.sampleRate, DETECT_OPTIONS);
      frameMs = performance.now() - t0;
    } catch (error) {
      console.error('[Piano] 检测异常', error && error.message ? error.message : error);
      return;
    }

    const now = performance.now();
    this._tickCount += 1;

    // 音高细节日志：音高变化或持续发声时每 500ms 记录一次
    if (result.voiced) {
      if (now - this._lastPitchLogAt >= 1500) {
        this._lastLoggedMidi = result.midi;
        this._lastPitchLogAt = now;
        console.log(
          '[Piano] pitch',
          JSON.stringify({
            midi: result.midi,
            name: noteName(result.midi),
            freq: Number(result.frequency.toFixed(1)),
            conf: Number(result.confidence.toFixed(2)),
            rms: Number(result.rms.toFixed(4)),
            frameMs: Number(frameMs.toFixed(1)),
          })
        );
      }
    } else {
      this._lastLoggedMidi = null;
    }

    // 挑战模式：按原速下落 + 时间判定，不阻塞
    if (this._mode === 'challenge') {
      this.challengeTick(result, frameMs, now);
      return;
    }

    const outcome = this._follower.feed({
      midi: result.voiced ? result.midi : null,
      voiced: result.voiced,
      rms: result.rms,
      timeMs: now,
    });

    // 每 3 秒一条统计日志，减少高频 JSON 序列化与日志开销
    if (now - this._lastLogAt >= 3000) {
      this._lastLogAt = now;
      console.log(
        '[Piano] stats',
        JSON.stringify({
          song: this._song.id,
          stats: this._follower.getSnapshot(),
          rms: Number(result.rms.toFixed(4)),
          frameMs: Number(frameMs.toFixed(2)),
          tick: this._tickCount,
          det: result.voiced
            ? { midi: result.midi, freq: Number(result.frequency.toFixed(1)), conf: Number(result.confidence.toFixed(2)) }
            : null,
        })
      );
    }
    if (outcome.type !== 'none') {
      console.log(
        '[Piano] event',
        JSON.stringify({
          song: this._song.id,
          type: outcome.type,
          midi: outcome.midi,
          matchedIndex: outcome.matchedIndex,
          index: outcome.index,
          matched: outcome.matched,
          missed: outcome.missed,
          wrong: outcome.wrong,
        })
      );
    }

    const stats = this._follower.getSnapshot();

    if (outcome.type === 'match' || outcome.type === 'skip') {
      const notes = this._song.notes;
      const matchedNote =
        outcome.type === 'match' && typeof outcome.matchedIndex === 'number' ? notes[outcome.matchedIndex] : null;
      // 音符消耗动画：按谱面时值决定当前块滑入琴键的时长；弹得慢时看完整消耗，弹得快时新音会立即中断动画并接续推进
      const consumeMs = matchedNote
        ? Math.max(120, matchedNote.durBeats * this._beatMs * CONSUME_RATIO)
        : 160;
      if (outcome.type === 'match') this.showFeedback('hit', outcome.midi);
      this.startScroll(anchorBeatFor(notes, stats.index), consumeMs);
      this.drawLane(); // 立即刷新高亮与消耗起点，不等下一帧
      this._lastUiAt = now;
      this.setData(this.buildStatsPatch(stats));
      if (stats.completed) this._pendingFinish = stats;
      return;
    }
    if (outcome.type === 'wrong') {
      this.showFeedback('wrong', outcome.midi);
      this.setData({ judgeText: stats.wrong + ' / ' + stats.missed });
      return;
    }
    if (now - this._lastUiAt >= 500) {
      this._lastUiAt = now;
      this.setData({ frameMs: frameMs.toFixed(1) });
    }
  },
};
</script>

<page>
  <view class="page">
    <view class="bar">
      <text class="title">{{headerTitle}}</text>
      <text class="status">{{statusText}}</text>
    </view>

    <view class="readout">
      <view class="cell">
        <text class="label">当前音</text>
        <text class="value">{{currentName}}</text>
      </view>
      <view class="cell">
        <text class="label">指法</text>
        <text class="value-small">{{currentFinger}}</text>
      </view>
      <view class="cell">
        <text class="label">小节/拍</text>
        <text class="value-small">{{barText}}</text>
      </view>
      <view class="cell">
        <text class="label">进度</text>
        <text class="value-small">{{progressText}}</text>
      </view>
      <view class="cell">
        <text class="label">{{judgeLabel}}</text>
        <text class="value-small">{{judgeText}}</text>
      </view>
    </view>

    <view class="lane">
      <canvas id="pianoRoll" class="roll-canvas" width="454" height="176"></canvas>
      <canvas id="pianoKeys" class="keys-canvas" width="454" height="44"></canvas>
      <view ink:if="{{countdownText}}" class="countdown">
        <text class="countdown-text">{{countdownText}}</text>
      </view>
    </view>

    <view class="actions">
      <button class="{{mainBtnClass}}" bindtap="toggleCapture">{{buttonText}}</button>
      <button ink:if="{{showCalib}}" class="{{calibBtnClass}}" bindtap="openCalibration">弹奏校准</button>
      <text class="hint">{{hint}}</text>
    </view>

    <text ink:if="{{errorText}}" class="error">{{errorText}}</text>

    <view class="caption-row">
      <text class="caption mic">{{micInfo}}</text>
      <text ink:if="{{summaryText}}" class="caption">{{summaryText}}</text>
    </view>
  </view>
</page>

<style>
.page {
  --green: #40ff5e;
  --green-60: rgba(64, 255, 94, 0.6);
  --green-40: rgba(64, 255, 94, 0.4);
  --green-08: rgba(64, 255, 94, 0.08);
  display: flex;
  flex-direction: column;
  width: 100%;
  height: 100%;
  padding: 12px;
  gap: 8px;
  box-sizing: border-box;
  background-color: #000000;
  color: var(--green);
  font-family: sans-serif;
}

.bar {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
}

.title {
  font-family: monospace;
  font-size: 18px;
  font-weight: 700;
  color: var(--green);
}

.status {
  font-size: 13px;
  font-weight: 600;
  color: var(--green-60);
}

.readout {
  display: flex;
  flex-direction: row;
  align-items: flex-end;
  gap: 12px;
}

.cell {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.label {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.value {
  font-family: monospace;
  font-size: 24px;
  font-weight: 700;
  color: var(--green);
}

.value-small {
  font-family: monospace;
  font-size: 15px;
  font-weight: 700;
  color: var(--green);
}

.lane {
  position: relative;
  width: 100%;
  height: 178px;
  overflow: hidden;
  border: 1px solid var(--green-40);
  border-radius: 12px;
  box-sizing: border-box;
}

.roll-canvas {
  width: 454px;
  height: 176px;
}

.keys-canvas {
  position: absolute;
  left: 0;
  top: 132px;
  width: 454px;
  height: 44px;
}

.countdown {
  position: absolute;
  left: 0;
  right: 0;
  top: 44px;
  display: flex;
  flex-direction: row;
  justify-content: center;
  z-index: 4;
}

.countdown-text {
  font-family: monospace;
  font-size: 24px;
  font-weight: 700;
  color: #000000;
  background-color: var(--green-40);
  border: 2px solid var(--green);
  border-radius: 12px;
  padding: 6px 16px;
}

.actions {
  display: flex;
  flex-direction: row;
  align-items: center;
  gap: 12px;
}

.btn {
  border: 2px solid var(--green);
  border-radius: 9999px;
  background-color: #000000;
  color: var(--green);
  font-size: 13px;
  font-weight: 600;
  padding: 5px 16px;
}

.btn:focus {
  background-color: var(--green-40);
  color: #000000;
  outline: 2px solid var(--green-60);
}

.btn-ghost {
  border-color: var(--green-40);
  color: var(--green-60);
}

.btn-active {
  border-color: var(--green);
  background-color: var(--green-40);
  color: #000000;
}

.hint {
  font-size: 13px;
  font-weight: 400;
  color: var(--green-60);
}

.error {
  font-size: 13px;
  color: var(--green);
  background-color: var(--green-08);
  border: 1px solid var(--green-40);
  border-radius: 12px;
  padding: 4px 8px;
}

.caption-row {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
}

.caption {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.mic {
  color: var(--green-40);
}
</style>
