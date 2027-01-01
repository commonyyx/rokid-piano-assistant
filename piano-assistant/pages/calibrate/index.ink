<script def>
{
  "navigationBarTitleText": "弹奏校准",
  "target": "_blank",
  "description": "弹奏校准页面：播放节拍器，跟随慢速简单音阶（9 个音，C4–G4）弹奏，以节拍器为标准测量起音偏移并保存，挑战判分使用同一标准。"
}
</script>

<script setup>
import wx from 'wx';
import { detectPitch, noteName } from '../../lib/pitch-detector';
import { saveCalibration, formatLatency, getCalibration } from '../../data/calibration';

const HOP_MS = 30;
const FRAME_MS = 33;
const BEAT_MS = 1000; // 慢速 60 BPM：1 秒一拍，便于跟拍、减小误差
const LEAD_MS = 2000; // 2 拍节拍器引入：先听两拍进入节奏，再开始第一个音
// 慢速简单音阶（C4 D4 E4 F4 G4 F4 E4 D4 C4）：相邻音高均不同，避免同音连弹漏检；9 个样本取中位数更稳
const CALIB_NOTES = [
  { midi: 60, startBeat: 0 },
  { midi: 62, startBeat: 1 },
  { midi: 64, startBeat: 2 },
  { midi: 65, startBeat: 3 },
  { midi: 67, startBeat: 4 },
  { midi: 65, startBeat: 5 },
  { midi: 64, startBeat: 6 },
  { midi: 62, startBeat: 7 },
  { midi: 60, startBeat: 8 },
];
const NOTE_COUNT = CALIB_NOTES.length;
const MIN_VALID = 4; // 至少 4 个有效音才计算偏移
const MIN_KEPT = 3; // 过滤离群后至少保留 3 个样本
const MAX_DELTA_MS = 700; // 慢速音阶相邻音高不同、按音高匹配，时间窗放宽到 ±700ms，避免延迟偏大时漏采样
const MAX_SPREAD_MS = 200; // 样本一致性阈值：与中位数偏差超过该值视为误触离群，不参与最终计算
const DETECT_OPTIONS = { minFrequency: 130, maxFrequency: 2100 };
const CANVAS_W = 454;
const CANVAS_H = 176;
const TARGET_Y = 140;

function median(values) {
  const sorted = values.slice().sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  if (sorted.length % 2 === 1) return sorted[mid];
  return (sorted[mid - 1] + sorted[mid]) / 2;
}

export default {
  data: {
    status: 'idle',
    statusText: '待开始',
    buttonText: '开始校准',
    hint: '听节拍器按音名慢弹 ' + NOTE_COUNT + ' 个音（C4=中央C）',
    progressText: '0 / ' + NOTE_COUNT,
    resultText: '',
    savedText: '未校准',
    countdownText: '',
    errorText: '',
    canRetry: false,
    mainBtnClass: 'btn btn-active',
    retryBtnClass: 'btn btn-ghost',
  },

  onLoad() {
    this._ctx = null;
    this._animTimer = null;
    this._tickTimer = null;
    this._countdownTimer = null;
    this._countdownValue = 0;
    this._stream = null;
    this._context = null;
    this._sfxContext = null;
    this._source = null;
    this._analyser = null;
    this._frame = null;
    this._startAt = 0;
    this._focus = 0;
    this._canRetry = false;
    this._lastRingAt = 0;
    this._hitDeltas = [];
    this._prevVoiced = false;
    this._prevMidi = null;
    this._prevRms = 0;
    this._pendingMidi = null;
    this._pendingCount = 0;
    this._lastConfirmedMidi = null;
    this._lastOnsetTime = -Infinity;
    this._lastOnsetRms = 0;
    this._lastLogAt = 0;
    const calib = getCalibration();
    this.setData({
      savedText: calib.calibrated ? '当前已保存 ' + formatLatency(calib.latencyMs) : '尚未校准',
    });
  },

  onReady() {
    this._ctx = wx.createCanvasContext('calibLane');
    if (!this._ctx) console.error('[Calib] 找不到画布 calibLane');
    this.drawScene(performance.now());
  },

  onShow() {
    const calib = getCalibration();
    this.setData({
      savedText: calib.calibrated ? '当前已保存 ' + formatLatency(calib.latencyMs) : '尚未校准',
    });
    this.drawScene(performance.now());
  },

  onHide() {
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'running') {
      this.stopCalibration('页面隐藏，已停止');
    }
  },

  onUnload() {
    this.stopTimers();
    this.releaseAudio();
  },

  onKeyUp(event) {
    if (!event) return;
    if (
      this._canRetry &&
      (event.code === 'ArrowUp' ||
        event.code === 'ArrowDown' ||
        event.code === 'ArrowLeft' ||
        event.code === 'ArrowRight')
    ) {
      event.preventDefault();
      this.toggleFocus();
      return;
    }
    if (event.code === 'Enter') {
      event.preventDefault();
      if (this._canRetry && this._focus === 1) {
        this.onRetryTap();
        return;
      }
      if (this.data.status === 'done') {
        wx.navigateBack({ fail: () => {} });
        return;
      }
      this.toggle();
    }
  },

  // Rokid Ring：完成后左右滑动在「返回挑战 / 重新校准」间切换焦点，点按执行（只在 keyup 处理，150ms 防抖）
  onRingEvent(event) {
    if (!event || event.type !== 'keyup') return;
    if (event.code !== 'Swipe' && event.code !== 'Tap') return;
    const now = Date.now();
    if (now - this._lastRingAt < 150) {
      event.preventDefault();
      return;
    }
    this._lastRingAt = now;
    if (!this._canRetry) return;
    if (event.code === 'Swipe') {
      const direction = event.parameters && event.parameters.direction;
      if (direction === 'left' || direction === 'right') {
        event.preventDefault();
        this.toggleFocus();
      }
      return;
    }
    event.preventDefault();
    if (this._focus === 1) this.onRetryTap();
    else wx.navigateBack({ fail: () => {} });
  },

  toggleFocus() {
    if (!this._canRetry) return;
    this._focus = this._focus === 1 ? 0 : 1;
    this.refreshActionFocus();
  },

  refreshActionFocus() {
    const retryFocused = this._canRetry && this._focus === 1;
    this.setData({
      mainBtnClass: 'btn' + (retryFocused ? ' btn-ghost' : ' btn-active'),
      retryBtnClass: 'btn btn-ghost' + (retryFocused ? ' btn-active' : ''),
    });
  },

  toggle() {
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'running') {
      this.stopCalibration('已停止 · 确认键重试');
    } else {
      this.startCalibration();
    }
  },

  onMainTap() {
    if (this.data.status === 'done') {
      wx.navigateBack({ fail: () => {} });
      return;
    }
    this.toggle();
  },

  onRetryTap() {
    if (this.data.status === 'starting' || this.data.status === 'countdown' || this.data.status === 'running') {
      this.stopCalibration('');
    }
    this.startCalibration();
  },

  stopTimers() {
    if (this._animTimer) {
      clearInterval(this._animTimer);
      this._animTimer = null;
    }
    if (this._tickTimer) {
      clearInterval(this._tickTimer);
      this._tickTimer = null;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
  },

  // 采集约束保持字面量，便于 aix check 静态确认权限使用
  requestStream() {
    return navigator.mediaDevices.getUserMedia({
      audio: { captureSource: 'microphone', microphoneMode: 'omnidirectional' },
    });
  },

  // 初始化节拍器音效输出上下文（独立于麦克风分析；失败只告警不影响校准流程）
  async prepareSfx() {
    try {
      if (!this._sfxContext || this._sfxContext.state === 'closed') {
        this._sfxContext = new AudioContext();
      }
      if (this._sfxContext.state === 'suspended') {
        await this._sfxContext.resume();
      }
    } catch (error) {
      console.warn('[Calib] 音效输出初始化失败', error && error.message ? error.message : error);
      this._sfxContext = null;
    }
  },

  // 按音频时钟排程节拍器“嗒”声；与挑战模式使用相同频率/时长/音量，高频且短促避免被麦克风识别为琴音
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
      console.warn('[Calib] 节拍器播放失败', error && error.message ? error.message : error);
    }
  },

  // 先打 2 拍引入，再在音阶每个音的拍点播放节拍器（首音重音），与判定线理想时刻共用时间轴
  scheduleMetronomeTicks() {
    const ctx = this._sfxContext;
    if (!ctx || ctx.state === 'closed') return;
    const base = ctx.currentTime + 0.02;
    const beatSec = BEAT_MS / 1000;
    const leadBeats = Math.round(LEAD_MS / BEAT_MS);
    for (let i = 0; i < leadBeats; i++) {
      this.playTickAt(base + i * beatSec, false);
    }
    for (let i = 0; i < NOTE_COUNT; i++) {
      const when = base + (LEAD_MS + CALIB_NOTES[i].startBeat * BEAT_MS) / 1000;
      this.playTickAt(when, i === 0);
    }
    console.log(
      '[Calib] metronome scheduled',
      JSON.stringify({
        bpm: Math.round(60000 / BEAT_MS),
        beatMs: BEAT_MS,
        leadBeats: leadBeats,
        notes: NOTE_COUNT,
      })
    );
  },

  async startCalibration() {
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'running') return;
    this._canRetry = false;
    this._focus = 0;
    this.setData({
      status: 'starting',
      statusText: '请求权限',
      buttonText: '取消',
      hint: '正在请求麦克风权限',
      progressText: '0 / ' + NOTE_COUNT,
      resultText: '',
      countdownText: '',
      errorText: '',
      canRetry: false,
      mainBtnClass: 'btn btn-active',
      retryBtnClass: 'btn btn-ghost',
    });

    let stream = null;
    try {
      await this.prepareSfx();
      if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== 'function') {
        throw new Error('当前环境不支持 getUserMedia');
      }
      try {
        stream = await this.requestStream();
      } catch (constraintError) {
        console.warn('[Calib] 指定采集约束失败，回退默认约束：', constraintError && constraintError.message);
        stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      }
      if (this.data.status !== 'starting') {
        stream.getTracks().forEach((track) => track.stop());
        return;
      }
      this._stream = stream;
      const context = new AudioContext();
      this._context = context;
      if (context.state === 'suspended') await context.resume();
      const source = context.createMediaStreamSource(stream);
      const analyser = context.createAnalyser();
      analyser.fftSize = 1024;
      analyser.smoothingTimeConstant = 0;
      source.connect(analyser);
      this._source = source;
      this._analyser = analyser;
      this._frame = new Float32Array(analyser.fftSize);
      this._hitDeltas = [];
      this._startAt = 0;
      this._prevVoiced = false;
      this._prevMidi = null;
      this._prevRms = 0;
      this._pendingMidi = null;
      this._pendingCount = 0;
      this._lastConfirmedMidi = null;
      this._lastOnsetTime = -Infinity;
      this._lastOnsetRms = 0;
      this._lastLogAt = 0;
      console.log(
        '[Calib] capture started',
        JSON.stringify({
          contextSampleRate: context.sampleRate,
          fftSize: analyser.fftSize,
        })
      );

      // 3 秒预备倒计时
      this._countdownValue = 3;
      this.setData({
        status: 'countdown',
        statusText: '预备',
        buttonText: '取消',
        hint: '倒计时结束后跟随节拍器弹奏',
        countdownText: '3',
      });
      this.drawScene(performance.now());
      this._countdownTimer = setInterval(() => this.tickCountdown(), 1000);
    } catch (error) {
      console.error('[Calib] 启动失败', error && error.message ? error.message : error);
      if (stream) {
        try {
          stream.getTracks().forEach((track) => track.stop());
        } catch (stopError) {
          console.warn('[Calib] stop stream', stopError && stopError.message);
        }
      }
      await this.releaseAudio();
      this.setData({
        status: 'error',
        statusText: '采集失败',
        buttonText: '重试',
        hint: '检查麦克风权限后确认键重试',
        errorText: error && error.message ? error.message : String(error),
      });
    }
  },

  tickCountdown() {
    this._countdownValue -= 1;
    if (this._countdownValue > 0) {
      this.setData({ countdownText: String(this._countdownValue) });
      return;
    }
    if (this._countdownTimer) {
      clearInterval(this._countdownTimer);
      this._countdownTimer = null;
    }
    this._startAt = performance.now();
    this.setData({
      status: 'running',
      statusText: '校准中',
      buttonText: '取消',
      hint: '听到滴声时弹音符上标注的音',
      countdownText: '',
      progressText: '0 / ' + NOTE_COUNT,
    });
    this.scheduleMetronomeTicks();
    this._animTimer = setInterval(() => this.animStep(), FRAME_MS);
    this._tickTimer = setInterval(() => this.tick(), HOP_MS);
  },

  async stopCalibration(message) {
    this.stopTimers();
    await this.releaseAudio();
    this._canRetry = false;
    this._focus = 0;
    const status = this.data.status;
    if (status === 'starting' || status === 'countdown' || status === 'running') {
      this.setData({
        status: 'idle',
        statusText: '已停止',
        buttonText: '开始校准',
        hint: message || '已停止',
        countdownText: '',
        canRetry: false,
        mainBtnClass: 'btn btn-active',
        retryBtnClass: 'btn btn-ghost',
      });
      this.drawScene(performance.now());
    }
  },

  async releaseAudio() {
    if (this._source) {
      try {
        this._source.disconnect();
      } catch (error) {
        console.warn('[Calib] source.disconnect', error && error.message);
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
        console.warn('[Calib] stop tracks', error && error.message);
      }
    }
    if (this._context) {
      const context = this._context;
      this._context = null;
      try {
        await context.close();
      } catch (error) {
        console.warn('[Calib] context.close', error && error.message);
      }
    }
    if (this._sfxContext) {
      const sfxCtx = this._sfxContext;
      this._sfxContext = null;
      try {
        await sfxCtx.close();
      } catch (error) {
        console.warn('[Calib] sfx context.close', error && error.message);
      }
    }
  },

  animStep() {
    const now = performance.now();
    this.drawScene(now);
    if (this._startAt > 0) {
      // 留足最后一个音的有效采样窗口（±480ms + 音频输出/调度余量）
      const endTime = this._startAt + LEAD_MS + (NOTE_COUNT - 1) * BEAT_MS + 800;
      if (now > endTime) this.finishCalibration();
    }
  },

  drawScene(now) {
    const ctx = this._ctx;
    if (!ctx) return;
    ctx.fillStyle = '#000000';
    ctx.fillRect(0, 0, CANVAS_W, CANVAS_H);
    // 目标判定线：拍点时刻附近闪亮加粗，帮助对齐
    let flash = false;
    if (this._startAt > 0) {
      for (let i = 0; i < NOTE_COUNT; i++) {
        const tIdeal = this._startAt + LEAD_MS + CALIB_NOTES[i].startBeat * BEAT_MS;
        if (Math.abs(now - tIdeal) <= 80) {
          flash = true;
          break;
        }
      }
    }
    ctx.fillStyle = flash ? '#40ff5e' : 'rgba(64,255,94,0.6)';
    ctx.fillRect(0, TARGET_Y - (flash ? 1 : 0), CANVAS_W, flash ? 3 : 1);
    ctx.fillStyle = 'rgba(64,255,94,0.4)';
    ctx.font = '11px monospace';
    ctx.textAlign = 'right';
    ctx.textBaseline = 'bottom';
    ctx.fillText('听到滴声弹奏', CANVAS_W - 10, TARGET_Y - 6);

    if (this._startAt > 0) {
      // 引入拍期间音符条还没进入视野，先提示听节拍器
      if (now - this._startAt < LEAD_MS - BEAT_MS) {
        ctx.fillStyle = 'rgba(64,255,94,0.4)';
        ctx.font = '15px monospace';
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.fillText('听节拍器准备', CANVAS_W / 2, 64);
      }
      for (let i = 0; i < NOTE_COUNT; i++) {
        const note = CALIB_NOTES[i];
        const tIdeal = this._startAt + LEAD_MS + note.startBeat * BEAT_MS;
        const y = TARGET_Y - ((tIdeal - now) / BEAT_MS) * (TARGET_Y + 14);
        if (y < -30 || y > TARGET_Y + 14) continue;
        const w = 240;
        const h = 26;
        const x = (CANVAS_W - w) / 2;
        const top = y - h / 2;
        const hit = this._hitDeltas[i] !== undefined;
        const near = Math.abs(y - TARGET_Y) < 10;
        const radius = 12;
        ctx.beginPath();
        ctx.roundRect(x, top, w, h, radius);
        if (hit) {
          ctx.fillStyle = 'rgba(64,255,94,0.4)';
          ctx.strokeStyle = 'rgba(64,255,94,0.4)';
          ctx.lineWidth = 1;
        } else if (near) {
          ctx.fillStyle = 'rgba(64,255,94,0.4)';
          ctx.strokeStyle = '#40ff5e';
          ctx.lineWidth = 2;
        } else {
          ctx.fillStyle = '#000000';
          ctx.strokeStyle = 'rgba(64,255,94,0.4)';
          ctx.lineWidth = 1;
        }
        ctx.fill();
        ctx.stroke();
        ctx.fillStyle = hit ? '#000000' : 'rgba(64,255,94,0.6)';
        ctx.font = '15px monospace';
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.fillText(noteName(note.midi), CANVAS_W / 2, top + h / 2);
      }
    } else {
      ctx.fillStyle = 'rgba(64,255,94,0.4)';
      ctx.font = '15px monospace';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText('跟随节拍器慢弹音阶', CANVAS_W / 2, 64);
    }
    ctx.flush();
  },

  recordOnset(now, midi, rms) {
    if (this._startAt <= 0) return;
    const elapsed = now - this._startAt;
    // 慢速音阶按“音高匹配 + 时间窗”归属到对应音符，错音/多弹忽略，不影响后续音符
    let best = -1;
    let bestAbs = Infinity;
    let bestDelta = 0;
    for (let i = 0; i < NOTE_COUNT; i++) {
      if (this._hitDeltas[i] !== undefined) continue;
      const note = CALIB_NOTES[i];
      if (note.midi !== midi) continue;
      const ideal = LEAD_MS + note.startBeat * BEAT_MS;
      const delta = elapsed - ideal;
      const abs = Math.abs(delta);
      if (abs > MAX_DELTA_MS) continue;
      if (abs < bestAbs) {
        bestAbs = abs;
        best = i;
        bestDelta = delta;
      }
    }
    if (best === -1) {
      console.log(
        '[Calib] onset ignored',
        JSON.stringify({ midi, name: noteName(midi), rms: Number(rms.toFixed(3)), reason: 'no-match' })
      );
      return;
    }
    this._hitDeltas[best] = Math.round(bestDelta);
    let count = 0;
    for (let i = 0; i < NOTE_COUNT; i++) {
      if (this._hitDeltas[i] !== undefined) count += 1;
    }
    console.log(
      '[Calib] hit',
      JSON.stringify({
        index: best + 1,
        midi: midi,
        name: noteName(midi),
        deltaMs: Math.round(bestDelta),
        count: count,
      })
    );
    this.setData({ progressText: count + ' / ' + NOTE_COUNT });
  },

  finishCalibration() {
    this.stopTimers();
    this.releaseAudio();
    const collected = [];
    for (let i = 0; i < NOTE_COUNT; i++) {
      if (this._hitDeltas[i] !== undefined) collected.push(this._hitDeltas[i]);
    }
    if (collected.length < MIN_VALID) {
      console.log(
        '[Calib] insufficient',
        JSON.stringify({ deltas: this._hitDeltas, count: collected.length, required: MIN_VALID })
      );
      this._canRetry = false;
      this._focus = 0;
      this.setData({
        status: 'error',
        statusText: '校准失败',
        buttonText: '重新校准',
        hint: '有效音不足，请跟随节拍器慢弹完整音阶后重试',
        resultText: '',
        errorText: '需要至少 ' + MIN_VALID + ' 个有效音（当前 ' + collected.length + ' 个）',
        canRetry: false,
        mainBtnClass: 'btn btn-active',
        retryBtnClass: 'btn btn-ghost',
      });
      return;
    }
    const rawMedian = median(collected);
    // 过滤明显离群样本（如误触/错音）：避免个别异常值把偏移带偏
    const kept = collected.filter((value) => Math.abs(value - rawMedian) <= MAX_SPREAD_MS);
    if (kept.length < MIN_KEPT) {
      console.log(
        '[Calib] rejected',
        JSON.stringify({
          deltas: this._hitDeltas,
          rawMedian: Math.round(rawMedian),
          kept: kept,
        })
      );
      this._canRetry = false;
      this._focus = 0;
      this.setData({
        status: 'error',
        statusText: '校准失败',
        buttonText: '重新校准',
        hint: '采样偏差较大，请重新校准',
        resultText: '',
        errorText: '有效样本不一致，需要至少 ' + MIN_KEPT + ' 个接近的音',
        canRetry: false,
        mainBtnClass: 'btn btn-active',
        retryBtnClass: 'btn btn-ghost',
      });
      return;
    }
    const offset = Math.round(median(kept));
    const saved = saveCalibration(offset);
    console.log(
      '[Calib] result',
      JSON.stringify({
        deltas: this._hitDeltas,
        rawMedian: Math.round(rawMedian),
        kept: kept,
        median: offset,
        saved,
      })
    );
    this._canRetry = true;
    this._focus = 0;
    this.setData({
      status: 'done',
      statusText: '校准完成',
      buttonText: '返回挑战',
      hint: '滑动切换 · 确认键执行',
      resultText: '校准偏移 ' + formatLatency(saved),
      savedText: '当前已保存 ' + formatLatency(saved),
      errorText: '',
      canRetry: true,
      mainBtnClass: 'btn btn-active',
      retryBtnClass: 'btn btn-ghost',
    });
  },

  tick() {
    const analyser = this._analyser;
    const context = this._context;
    const frame = this._frame;
    if (!analyser || !context || !frame) return;
    let result = null;
    let frameMs = 0;
    try {
      const t0 = performance.now();
      analyser.getFloatTimeDomainData(frame);
      result = detectPitch(frame, context.sampleRate, DETECT_OPTIONS);
      frameMs = performance.now() - t0;
    } catch (error) {
      console.error('[Calib] 检测异常', error && error.message ? error.message : error);
      return;
    }
    const now = performance.now();

    // 连续 2 帧确认音高
    const rawMidi = result.voiced ? result.midi : null;
    if (rawMidi === null) {
      this._pendingMidi = null;
      this._pendingCount = 0;
    } else if (rawMidi === this._pendingMidi) {
      this._pendingCount += 1;
    } else {
      this._pendingMidi = rawMidi;
      this._pendingCount = 1;
    }
    const voiced = this._pendingMidi !== null && this._pendingCount >= 2;
    const midi = voiced ? this._pendingMidi : null;

    // 起音检测：声部出现、音高变化，或同音重击（能量回升）
    let onset = false;
    if (voiced && !this._prevVoiced) {
      if (!(midi === this._lastConfirmedMidi && now - this._lastOnsetTime < 90)) onset = true;
    } else if (voiced && this._prevVoiced && midi !== this._prevMidi) {
      onset = true;
    } else if (voiced && this._prevVoiced && midi === this._prevMidi) {
      const rms = result.rms;
      if (
        now - this._lastOnsetTime >= 90 &&
        rms > 0.03 &&
        rms > this._prevRms * 1.55 &&
        rms > this._lastOnsetRms * 0.35
      ) {
        onset = true;
      }
    }
    this._prevVoiced = voiced;
    this._prevMidi = midi;
    this._prevRms = result.rms;
    if (voiced) this._lastConfirmedMidi = midi;
    if (onset) {
      this._lastOnsetTime = now;
      this._lastOnsetRms = result.rms;
      this.recordOnset(now, midi, result.rms);
    }

    if (now - this._lastLogAt >= 1000) {
      this._lastLogAt = now;
      console.log(
        '[Calib] stats',
        JSON.stringify({
          rms: Number(result.rms.toFixed(4)),
          frameMs: Number(frameMs.toFixed(1)),
          det: result.voiced ? { midi: result.midi, conf: Number(result.confidence.toFixed(2)) } : null,
        })
      );
    }
  },
};
</script>

<page>
  <view class="page">
    <view class="bar">
      <text class="title">弹奏校准</text>
      <text class="status">{{statusText}}</text>
    </view>

    <view class="readout">
      <view class="cell">
        <text class="label">采集进度</text>
        <text class="value">{{progressText}}</text>
      </view>
      <view class="cell">
        <text class="label">校准结果</text>
        <text class="value-small">{{resultText}}</text>
      </view>
      <view class="cell">
        <text class="label">已保存</text>
        <text class="value-small">{{savedText}}</text>
      </view>
    </view>

    <view class="lane">
      <canvas id="calibLane" class="lane-canvas" width="454" height="176"></canvas>
      <view ink:if="{{countdownText}}" class="countdown">
        <text class="countdown-text">{{countdownText}}</text>
      </view>
    </view>

    <view class="actions">
      <button class="{{mainBtnClass}}" bindtap="onMainTap">{{buttonText}}</button>
      <button ink:if="{{canRetry}}" class="{{retryBtnClass}}" bindtap="onRetryTap">重新校准</button>
      <text class="hint">{{hint}}</text>
    </view>

    <text ink:if="{{errorText}}" class="error">{{errorText}}</text>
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
  align-items: flex-start;
  gap: 18px;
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

.lane-canvas {
  width: 454px;
  height: 176px;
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
</style>
