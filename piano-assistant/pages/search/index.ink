<script def>
{
  "navigationBarTitleText": "搜索曲目",
  "target": "_blank",
  "description": "搜索曲目页：长按说话或语音唤醒后说出曲名，识别文字实时显示在输入框中，松开或停顿后展示匹配的曲目列表供选择。"
}
</script>

<script setup>
import wx from 'wx';
import { getBuiltinSongs, getCustomSongs, getOnlineSongs, getSongById } from '../../data/songs/store';
import { searchCatalog, fetchSongDetail } from '../../data/songs/online';
import { summarizeSong } from '../../data/songs/summary';

const WINDOW_SIZE = 4;
const FOCUS_PRACTICE = 0;
const FOCUS_CHALLENGE = 1;
const FOCUS_COUNT = 2;
const LONG_PRESS_MS = 350; // 按住超过该时长视为长按说话
const VOICE_FINAL_WAIT_MS = 1600; // 松开后等待最终识别结果的最长时间

// 关键词归一化：只保留字母、数字与中文，忽略空格与标点
function normalize(text) {
  const src = String(text || '').toLowerCase();
  let out = '';
  for (let i = 0; i < src.length; i++) {
    const code = src.charCodeAt(i);
    const isDigit = code >= 48 && code <= 57;
    const isLatin = (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
    const isCjk = code >= 0x4e00 && code <= 0x9fff;
    if (isDigit || isLatin || isCjk) out += src.charAt(i);
  }
  return out;
}

export default {
  data: {
    windowText: '',
    rows: [],
    statusText: '长按说话，说出曲名',
    inputText: '',
    hasInput: false,
    inputPlaceholder: '长按说话，说出曲名',
    errorText: '',
    listening: false,
    hint: '长按说话 · ↑↓ 选择 · 轻拍确认',
    dialogVisible: false,
    dialogTitle: '',
    practiceCardClass: 'mode-row mode-row-active',
    challengeCardClass: 'mode-row',
    dialogHint: '↑↓ / 滑动 切换 · 轻拍确认',
  },

  onLoad() {
    this._all = [];
    this._results = [];
    this._focus = 0;
    this._winStart = 0;
    this._keyword = '';
    this._errorText = '';
    this._loadError = '';
    this._loadingId = '';
    this._listening = false;
    this._holdActive = false;
    this._ending = false;
    this._liveText = '';
    this._finalText = '';
    this._committed = false;
    this._recognizer = null;
    this._pressCode = '';
    this._pressTimer = null;
    this._finalTimer = null;
    this._longPressFired = false;
    this._lastRingAt = 0;
    this._dialogVisible = false;
    this._dialogFocus = FOCUS_PRACTICE;
    this._searchSeq = 0;
    this.buildAll();
    this.refreshView();
  },

  onShow() {
    // 曲库变化后重新过滤当前关键词（不自动重启语音）
    if (this._keyword) this.applyFilter(this._keyword);
    else this.refreshView();
  },

  onHide() {
    this.abortRecognition();
  },

  onUnload() {
    this.abortRecognition();
  },

  buildAll() {
    const builtin = getBuiltinSongs();
    const custom = getCustomSongs();
    const online = getOnlineSongs();
    const all = [];
    const seen = {};
    for (let i = 0; i < builtin.length; i++) {
      seen[builtin[i].id] = true;
      all.push({ song: builtin[i], tag: '推荐' });
    }
    for (let i = 0; i < custom.length; i++) {
      if (seen[custom[i].id]) continue;
      seen[custom[i].id] = true;
      all.push({ song: custom[i], tag: '我的' });
    }
    for (let i = 0; i < online.length; i++) {
      if (seen[online[i].id]) continue;
      seen[online[i].id] = true;
      all.push({ song: online[i], tag: '在线' });
    }
    this._all = all;
  },

  clearPressTimer() {
    if (this._pressTimer) {
      clearTimeout(this._pressTimer);
      this._pressTimer = null;
    }
  },

  clearFinalTimer() {
    if (this._finalTimer) {
      clearTimeout(this._finalTimer);
      this._finalTimer = null;
    }
  },

  abortRecognition() {
    this.clearPressTimer();
    this.clearFinalTimer();
    this._pressCode = '';
    this._longPressFired = false;
    this._holdActive = false;
    this._ending = false;
    this._listening = false;
    this._liveText = '';
    const rec = this._recognizer;
    this._recognizer = null;
    if (rec) {
      try {
        rec.abort();
      } catch (error) {
        // 忽略中止失败
      }
    }
  },

  // 开始一轮语音识别：hold 为按住说话（松手结束），auto 为唤醒词/轻拍进入（停顿后自动结束）
  startVoice(mode) {
    if (this._dialogVisible) return;
    if (typeof SpeechRecognition === 'undefined') {
      this._listening = false;
      this._errorText = '当前设备不支持语音识别，请从推荐曲目列表选择';
      this.refreshView();
      return;
    }
    if (this._listening) return;
    this.abortRecognition();
    const isHold = mode === 'hold';
    this._errorText = '';
    this._loadError = '';
    this._liveText = '';
    this._finalText = '';
    this._committed = false;
    this._holdActive = isHold;
    this._listening = true;
    this._ending = false;
    this._keyword = '';
    this._results = [];
    this._searchSeq = (this._searchSeq || 0) + 1;
    this._focus = 0;
    this._winStart = 0;
    this.refreshView();

    let rec = null;
    try {
      rec = new SpeechRecognition();
    } catch (error) {
      this._listening = false;
      this._holdActive = false;
      this._errorText = '语音识别初始化失败，请重试';
      this.refreshView();
      return;
    }
    rec.lang = 'zh-CN';
    rec.interimResults = true;
    rec.continuous = isHold;
    rec.maxAlternatives = 1;

    rec.onresult = (event) => {
      if (this._recognizer !== rec) return;
      const results = event && event.results ? event.results : [];
      let finalText = '';
      let interimText = '';
      for (let i = 0; i < results.length; i++) {
        const result = results[i];
        if (!result || !result[0]) continue;
        const transcript = String(result[0].transcript || '');
        if (!transcript) continue;
        if (result.isFinal) finalText += transcript;
        else interimText += transcript;
      }
      this._finalText = finalText;
      this._liveText = (finalText + interimText).trim();
      if (this._liveText) this._errorText = '';
      this.refreshView();
    };
    rec.onerror = (event) => {
      if (this._recognizer !== rec) return;
      const code = event && event.error ? String(event.error) : '';
      if (code === 'aborted') return;
      this._recognizer = null;
      this._listening = false;
      this._holdActive = false;
      this._ending = false;
      this._liveText = '';
      this.clearFinalTimer();
      if (code === 'not-allowed' || code === 'service-not-allowed') {
        this._errorText = '请允许麦克风访问后重试';
      } else if (code === 'no-speech') {
        this._errorText = '没有听清，请再说一次';
      } else {
        this._errorText = '语音识别失败，请重试';
      }
      console.error('[Search] voice error', JSON.stringify({ error: code, mode: mode }));
      this.refreshView();
    };
    rec.onend = () => {
      if (this._recognizer !== rec) return;
      this.finishRecognition(rec);
    };
    this._recognizer = rec;
    console.log('[Search] voice start', JSON.stringify({ mode: mode }));
    try {
      rec.start();
    } catch (error) {
      if (this._recognizer === rec) this._recognizer = null;
      this._listening = false;
      this._holdActive = false;
      this._ending = false;
      this._errorText = '语音识别启动失败，请重试';
      console.error('[Search] voice start failed', error && error.message ? error.message : error);
      this.refreshView();
    }
  },

  // 松开按键或手动结束：停止采集并等待最终结果（超时则用当前实时文字收尾）
  stopVoiceAndWait() {
    const rec = this._recognizer;
    if (!rec) return;
    this._holdActive = false;
    this._ending = true;
    this.refreshView();
    try {
      rec.stop();
    } catch (error) {
      console.warn('[Search] voice stop failed', error && error.message ? error.message : error);
    }
    this.clearFinalTimer();
    this._finalTimer = setTimeout(() => {
      if (this._recognizer !== rec) return;
      console.warn('[Search] voice final timeout');
      this.finishRecognition(rec);
      try {
        rec.abort();
      } catch (error) {
        // 忽略中止失败
      }
    }, VOICE_FINAL_WAIT_MS);
  },

  // 结束一轮语音：用最终文字（没有则用最后一次实时文字）发起搜索
  finishRecognition(rec) {
    if (rec && rec !== this._recognizer) return;
    if (this._committed) return;
    this._committed = true;
    this._recognizer = null;
    this._listening = false;
    this._holdActive = false;
    this._ending = false;
    this.clearFinalTimer();
    const text = String(this._finalText || this._liveText || '').trim();
    const hasError = Boolean(this._errorText);
    this._liveText = '';
    console.log('[Search] voice done', JSON.stringify({ text: text, hasError: hasError }));
    if (text) {
      this.applyFilter(text);
      return;
    }
    if (!hasError) this._errorText = '没有听清，请再说一次';
    this.refreshView();
  },

  // 按识别出的关键词过滤本地曲目；未识别到关键词时不展示推荐曲目
  applyFilter(keyword) {
    this._keyword = String(keyword || '').trim();
    const key = normalize(this._keyword);
    if (!key) {
      this._results = [];
    } else {
      const hits = [];
      const loose = [];
      for (let i = 0; i < this._all.length; i++) {
        const item = this._all[i];
        const title = normalize(item.song.title);
        if (title.indexOf(key) >= 0) hits.push(item);
        else if (key.indexOf(title) >= 0) loose.push(item);
      }
      this._results = hits.length ? hits : loose;
    }
    this._errorText = '';
    this._loadError = '';
    // 有结果时焦点直接落在第一首结果上，没有结果时落在「再说一次」
    this._focus = this._results.length ? 1 : 0;
    this._winStart = 0;
    this.refreshView();
    // 同时在线搜索已发布曲目：返回后合并去重，失败时保留本地结果
    this._searchSeq = (this._searchSeq || 0) + 1;
    const seq = this._searchSeq;
    if (key) {
      searchCatalog(this._keyword)
        .then((items) => {
          if (seq !== this._searchSeq) return;
          this.mergeOnlineResults(items);
        })
        .catch((error) => {
          console.warn('[Search] online search failed', error && error.message ? error.message : error);
        });
    }
  },

  // 合并在线搜索结果（本地已有/已缓存曲目去重后排在后面）
  mergeOnlineResults(items) {
    if (!items || !items.length) return;
    const seen = {};
    const merged = [];
    for (let i = 0; i < this._results.length; i++) {
      const r = this._results[i];
      const id = r.song ? r.song.id : r.id;
      if (!id || seen[id]) continue;
      seen[id] = true;
      merged.push(r);
    }
    let added = 0;
    for (let i = 0; i < items.length; i++) {
      const it = items[i];
      if (!it || !it.id || seen[it.id]) continue;
      seen[it.id] = true;
      added += 1;
      const cached = getSongById(it.id);
      // 在线结果标题以列表返回为准，避免旧缓存标题覆盖服务端改名
      if (cached) merged.push({ song: cached, title: it.title || cached.title, tag: '在线' });
      else merged.push({ online: true, id: it.id, title: it.title || '未命名曲目', summary: it.summary || '在线曲目', tag: '在线' });
    }
    if (!added) return;
    this._results = merged;
    if (this._focus === 0 && merged.length) this._focus = 1;
    this.refreshView();
  },

  refreshView() {
    const results = this._results || [];
    const total = 1 + results.length;
    let voiceTitle = '语音搜索';
    if (this._listening) {
      if (this._ending) voiceTitle = '正在整理识别结果…';
      else voiceTitle = this._holdActive ? '正在听…松开搜索' : '正在听…请说曲名';
    } else if (this._keyword) {
      voiceTitle = '再说一次';
    }
    const rows = [
      {
        key: '__voice__',
        idx: 0,
        title: voiceTitle,
        desc: '按住说话，文字实时显示',
        tag: '语音',
        className: 'item' + (this._focus === 0 ? ' item-active' : ''),
      },
    ];
    for (let i = 0; i < results.length; i++) {
      const item = results[i];
      rows.push({
        key: item.song ? item.song.id : item.id,
        idx: i + 1,
        title: item.title || (item.song ? item.song.title : '未命名曲目'),
        desc: item.song ? summarizeSong(item.song) : item.summary || '在线曲目 · 确认加载曲谱',
        tag: item.tag,
        className: 'item' + (this._focus === i + 1 ? ' item-active' : ''),
      });
    }
    this._total = total;
    if (this._focus >= total) this._focus = total - 1;
    if (this._focus < 0) this._focus = 0;
    if (this._focus < this._winStart) this._winStart = this._focus;
    if (this._focus >= this._winStart + WINDOW_SIZE) this._winStart = this._focus - WINDOW_SIZE + 1;
    if (this._winStart < 0) this._winStart = 0;
    const visible = [];
    for (let i = this._winStart; i < rows.length && i < this._winStart + WINDOW_SIZE; i++) visible.push(rows[i]);

    let statusText = '';
    if (this._loadingId) {
      statusText = '正在加载曲谱…';
    } else if (this._loadError) {
      statusText = this._loadError;
    } else if (this._listening) {
      if (this._ending) statusText = '正在整理识别结果…';
      else statusText = this._holdActive ? '正在听…松开结束并搜索' : '正在听，请说出曲名…';
    } else if (this._errorText) {
      statusText = '语音搜索未完成';
    } else if (this._keyword && results.length) {
      statusText = '识别到「' + this._keyword + '」 · 找到 ' + results.length + ' 首，轻拍进入';
    } else if (this._keyword) {
      statusText = '没有找到「' + this._keyword + '」相关曲目，请再说一次';
    } else {
      statusText = '长按说话，说出曲名';
    }

    const inputText = this._listening ? String(this._liveText || '') : String(this._keyword || '');
    const inputPlaceholder = this._listening ? '正在听，请说出曲名…' : '长按说话，说出曲名';

    this.setData({
      rows: visible,
      windowText: this._winStart + 1 + '–' + (this._winStart + visible.length) + ' / ' + total,
      statusText: statusText,
      inputText: inputText,
      hasInput: Boolean(inputText),
      inputPlaceholder: inputPlaceholder,
      errorText: this._errorText || '',
      listening: this._listening,
    });
  },

  move(delta) {
    if (this._dialogVisible) return;
    const total = this._total || 1;
    this._focus = (this._focus + delta + total) % total;
    this.refreshView();
  },

  onRowTap(event) {
    if (this._dialogVisible) return;
    const dataset = event && event.target && event.target.dataset ? event.target.dataset : null;
    if (!dataset || dataset.idx === undefined) return;
    const idx = Number(dataset.idx);
    if (!Number.isFinite(idx) || idx < 0 || idx >= this._total) return;
    this._focus = idx;
    this.refreshView();
    this.activate();
  },

  activate() {
    if (this._dialogVisible) return;
    if (this._focus === 0) {
      this.startVoice('auto');
      return;
    }
    const item = this._results[this._focus - 1];
    if (!item) return;
    if (item.song) {
      this.openModeDialog(item.song);
      return;
    }
    this.loadAndOpen(item);
  },

  // 在线搜索结果首次进入时拉取完整曲谱，成功后打开模式弹窗
  loadAndOpen(item) {
    if (!item || !item.id || this._loadingId) return;
    this._loadingId = item.id;
    this._loadError = '';
    this.refreshView();
    fetchSongDetail(item.id)
      .then((song) => {
        this._loadingId = '';
        if (!song) throw new Error('曲谱数据无效');
        item.song = song;
        this._loadError = '';
        this.refreshView();
        this.openModeDialog(song);
        console.log('[Search] online song loaded', JSON.stringify({ id: song.id, title: song.title }));
      })
      .catch((error) => {
        this._loadingId = '';
        console.warn('[Search] load song failed', item.id, error && error.message ? error.message : error);
        this._loadError = '曲谱加载失败，请检查网络后重试';
        this.refreshView();
      });
  },

  refreshDialog() {
    this.setData({
      practiceCardClass: 'mode-row' + (this._dialogFocus === FOCUS_PRACTICE ? ' mode-row-active' : ''),
      challengeCardClass: 'mode-row' + (this._dialogFocus === FOCUS_CHALLENGE ? ' mode-row-active' : ''),
    });
  },

  openModeDialog(song) {
    if (!song) return;
    this._dialogSong = song;
    this._dialogVisible = true;
    this._dialogFocus = FOCUS_PRACTICE;
    this.setData({ dialogVisible: true, dialogTitle: song.title });
    this.refreshDialog();
  },

  closeModeDialog() {
    if (!this._dialogVisible) return;
    this._dialogVisible = false;
    this.setData({ dialogVisible: false });
  },

  onModeTap(event) {
    if (!this._dialogVisible) return;
    const dataset = event && event.target && event.target.dataset ? event.target.dataset : null;
    if (!dataset || dataset.idx === undefined) return;
    const idx = Number(dataset.idx);
    if (!Number.isFinite(idx) || idx < 0 || idx >= FOCUS_COUNT) return;
    this._dialogFocus = idx;
    this.confirmModeDialog();
  },

  confirmModeDialog() {
    if (!this._dialogVisible || !this._dialogSong) return;
    const song = this._dialogSong;
    const mode = this._dialogFocus === FOCUS_CHALLENGE ? 'challenge' : 'practice';
    this.closeModeDialog();
    console.log('[Search] open practice', JSON.stringify({ id: song.id, mode }));
    wx.navigateTo({
      url: '/pages/practice/index?songId=' + song.id + '&mode=' + mode,
      fail: (err) => {
        console.error('[Search] navigateTo failed', err && err.errMsg ? err.errMsg : err);
      },
    });
  },

  onKeyDown(event) {
    if (!event) return;
    if (this._dialogVisible) {
      if (event.code === 'ArrowUp' || event.code === 'ArrowDown') {
        event.preventDefault();
        const delta = event.code === 'ArrowDown' ? 1 : -1;
        this._dialogFocus = (this._dialogFocus + delta + FOCUS_COUNT) % FOCUS_COUNT;
        this.refreshDialog();
        return;
      }
      if (event.code === 'Enter') {
        event.preventDefault();
        this.confirmModeDialog();
        return;
      }
      if (event.code === 'Backspace') {
        event.preventDefault();
        this.closeModeDialog();
      }
      return;
    }
    if (event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
      this.move(event.code === 'ArrowDown' ? 1 : -1);
      return;
    }
    if (event.code === 'Enter' || event.code === 'GlobalHook') {
      event.preventDefault();
      // 同一次按压的重复 keydown 不重复触发
      if (this._pressCode) return;
      // 识别进行中：再按一次确认键结束并等待结果
      if (this._listening) {
        if (!this._holdActive) this.stopVoiceAndWait();
        return;
      }
      const code = event.code;
      this._pressCode = code;
      this._longPressFired = false;
      this.clearPressTimer();
      this._pressTimer = setTimeout(() => {
        if (this._pressCode !== code) return;
        this._longPressFired = true;
        this.clearPressTimer();
        console.log('[Search] long press voice');
        this.startVoice('hold');
      }, LONG_PRESS_MS);
    }
  },

  onKeyUp(event) {
    if (!event) return;
    if (event.code === 'Enter' || event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
    }
    if (this._dialogVisible) return;
    if (event.code !== 'Enter' && event.code !== 'GlobalHook') return;
    if (this._pressCode !== event.code) return;
    const wasLong = this._longPressFired;
    this.clearPressTimer();
    this._pressCode = '';
    this._longPressFired = false;
    if (wasLong || this._listening) {
      this.stopVoiceAndWait();
      return;
    }
    if (event.code === 'Enter') this.activate();
  },

  // 语音唤醒（语音词或触控唤醒）：直接进入实时识别，停顿后自动结束
  onVoiceWakeup(event) {
    if (this._dialogVisible) return;
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    if (this._listening) return;
    this.startVoice('auto');
  },

  onRingEvent(event) {
    if (!event || event.type !== 'keyup') return;
    if (event.code !== 'Swipe' && event.code !== 'Tap' && event.code !== 'DoubleTap') return;
    const now = Date.now();
    if (now - this._lastRingAt < 150) {
      event.preventDefault();
      return;
    }
    this._lastRingAt = now;
    event.preventDefault();
    if (event.code === 'DoubleTap') {
      if (this._dialogVisible) this.closeModeDialog();
      return;
    }
    if (event.code === 'Swipe') {
      const direction = event.parameters && event.parameters.direction;
      const delta = direction === 'right' ? 1 : -1;
      if (this._dialogVisible) {
        this._dialogFocus = (this._dialogFocus + delta + FOCUS_COUNT) % FOCUS_COUNT;
        this.refreshDialog();
      } else {
        this.move(delta);
      }
      return;
    }
    if (this._dialogVisible) this.confirmModeDialog();
    else this.activate();
  },
};
</script>

<page>
  <view class="page">
    <view class="card">
      <view class="card-head">
        <text class="card-title">搜索曲目</text>
        <text class="card-window">{{windowText}}</text>
      </view>

      <view class="{{listening ? 'status status-listening' : 'status'}}">
        <text class="status-text">{{statusText}}</text>
        <text ink:if="{{errorText}}" class="status-error">{{errorText}}</text>
      </view>

      <view class="{{listening ? 'voice-box voice-box-active' : 'voice-box'}}">
        <text class="voice-label">语音输入</text>
        <text ink:if="{{hasInput}}" class="voice-input">{{inputText}}</text>
        <text ink:if="{{!hasInput}}" class="voice-placeholder">{{inputPlaceholder}}</text>
      </view>

      <view class="list">
        <view ink:for="{{rows}}" class="{{item.className}}" data-idx="{{item.idx}}" bindtap="onRowTap">
          <view class="item-main">
            <view class="item-line">
              <text class="item-title">{{item.title}}</text>
              <text class="item-tag">{{item.tag}}</text>
            </view>
            <text class="item-desc">{{item.desc}}</text>
          </view>
          <text class="item-dot">›</text>
        </view>
      </view>
    </view>

    <text class="hint">{{hint}}</text>

    <view ink:if="{{dialogVisible}}" class="dialog-mask">
      <view class="dialog">
        <text class="dialog-title">{{dialogTitle}}</text>

        <view class="{{practiceCardClass}}" data-idx="0" bindtap="onModeTap">
          <text class="mode-title" data-idx="0">练习模式</text>
          <text class="mode-desc" data-idx="0">自由节奏，弹对才推进</text>
        </view>

        <view class="{{challengeCardClass}}" data-idx="1" bindtap="onModeTap">
          <text class="mode-title" data-idx="1">挑战模式</text>
          <text class="mode-desc" data-idx="1">按原速下落，实时判定</text>
        </view>

        <text class="dialog-hint">{{dialogHint}}</text>
      </view>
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
  align-items: center;
  justify-content: space-between;
  width: 100%;
  height: 100%;
  padding: 10px;
  box-sizing: border-box;
  background-color: #000000;
  color: var(--green);
  font-family: sans-serif;
}

.card {
  width: 320px;
  padding: 8px;
  box-sizing: border-box;
  display: flex;
  flex-direction: column;
  gap: 6px;
  border: 1px solid var(--green-40);
  border-radius: 12px;
}

.card-head {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
}

.card-title {
  font-family: monospace;
  font-size: 15px;
  font-weight: 700;
  color: var(--green);
}

.card-window {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.status {
  display: flex;
  flex-direction: column;
  gap: 2px;
  padding: 4px 6px;
  border-radius: 6px;
  background-color: var(--green-08);
  border: 1px solid transparent;
}

.status-listening {
  border: 1px solid var(--green);
}

.status-text {
  font-size: 12px;
  font-weight: 600;
  line-height: 1.35;
  color: var(--green);
}

.status-error {
  font-size: 11px;
  font-weight: 600;
  color: var(--green);
}

.voice-box {
  display: flex;
  flex-direction: row;
  align-items: center;
  gap: 6px;
  padding: 5px 8px;
  min-height: 30px;
  box-sizing: border-box;
  border: 1px solid var(--green-40);
  border-radius: 8px;
  background-color: var(--green-08);
}

.voice-box-active {
  border: 2px solid var(--green);
  background-color: var(--green-40);
}

.voice-label {
  font-size: 10px;
  font-weight: 600;
  color: var(--green-60);
}

.voice-input {
  flex: 1;
  font-size: 14px;
  font-weight: 700;
  color: var(--green);
}

.voice-placeholder {
  flex: 1;
  font-size: 12px;
  font-weight: 400;
  color: var(--green-60);
}

.voice-box-active .voice-label,
.voice-box-active .voice-input,
.voice-box-active .voice-placeholder {
  color: #000000;
}

.list {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.item {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
  gap: 6px;
  padding: 5px 8px;
  border: 1px solid rgba(64, 255, 94, 0.28);
  border-radius: 8px;
}

.item-active {
  border: 2px solid var(--green);
  background-color: var(--green-40);
}

.item-main {
  display: flex;
  flex-direction: column;
}

.item-line {
  display: flex;
  flex-direction: row;
  align-items: center;
  gap: 6px;
}

.item-title {
  font-size: 14px;
  font-weight: 700;
  color: var(--green);
}

.item-tag {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.item-desc {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.item-dot {
  font-size: 14px;
  font-weight: 700;
  color: var(--green-60);
}

.item-active .item-title,
.item-active .item-tag,
.item-active .item-desc,
.item-active .item-dot {
  color: #000000;
}

.hint {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.dialog-mask {
  position: fixed;
  left: 0;
  right: 0;
  top: 0;
  bottom: 0;
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: center;
  background-color: rgba(0, 0, 0, 0.86);
  z-index: 50;
}

.dialog {
  display: flex;
  flex-direction: column;
  gap: 6px;
  width: 300px;
  padding: 10px;
  box-sizing: border-box;
  background-color: #000000;
  border: 1px solid var(--green);
  border-radius: 12px;
}

.dialog-title {
  font-family: monospace;
  font-size: 14px;
  font-weight: 700;
  color: var(--green);
}

.mode-row {
  display: flex;
  flex-direction: column;
  padding: 6px 8px;
  border: 1px solid rgba(64, 255, 94, 0.28);
  border-radius: 8px;
}

.mode-row-active {
  border: 2px solid var(--green);
  background-color: var(--green-40);
}

.mode-title {
  font-size: 14px;
  font-weight: 700;
  color: var(--green);
}

.mode-desc {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.mode-row-active .mode-title,
.mode-row-active .mode-desc {
  color: #000000;
}

.dialog-hint {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}
</style>
