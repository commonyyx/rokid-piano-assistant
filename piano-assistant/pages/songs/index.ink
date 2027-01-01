<script def>
{
  "navigationBarTitleText": "曲目列表",
  "target": "_blank",
  "description": "曲目列表页：窄窗口焦点列表展示推荐曲目或我的曲库，末尾为搜索曲目入口；选中曲目后选择练习模式或挑战模式。"
}
</script>

<script setup>
import wx from 'wx';
import { getBuiltinSongs, getCustomSongs, getSongById } from '../../data/songs/store';
import { loadCatalogCache, fetchCatalog, fetchPlayCounts, loadPlayCountsCache, fetchMySongs, fetchSongDetail } from '../../data/songs/online';
import { summarizeSong } from '../../data/songs/summary';
import { decorateAndSort } from '../../data/songs/ranking';

const WINDOW_SIZE = 4; // 窄窗口一次显示 4 行
const ACTION_SEARCH = '__search__';
const ACTION_WEB_LOGIN = '__web_login__';
const STORAGE_DEVICE = 'piano.device.v1';

const FOCUS_PRACTICE = 0;
const FOCUS_CHALLENGE = 1;
const FOCUS_COUNT = 2;

function readLogin() {
  try {
    const raw = localStorage.getItem(STORAGE_DEVICE) || '';
    if (!raw) return null;
    const info = JSON.parse(raw);
    return info && info.userCode ? info : null;
  } catch (error) {
    return null;
  }
}

export default {
  data: {
    titleText: '推荐曲目',
    windowText: '',
    rows: [],
    emptyText: '',
    statusText: '',
    hint: '↑↓ / 滑动 选择 · 轻拍进入',
    dialogVisible: false,
    dialogTitle: '',
    practiceCardClass: 'mode-row mode-row-active',
    challengeCardClass: 'mode-row',
    dialogHint: '↑↓ / 滑动 切换 · 轻拍确认',
  },

  onLoad(query) {
    this._tab = query && query.tab === 'mine' ? 'mine' : 'recommend';
    this._focus = 0;
    this._winStart = 0;
    this._lastRingAt = 0;
    this._dialogVisible = false;
    this._dialogFocus = FOCUS_PRACTICE;
    this._items = [];
    this._onlineItems = [];
    this._playCounts = loadPlayCountsCache();
    this._myOnline = [];
    this._loadingId = '';
    this._remoteSeq = 0;
    // 我的曲库需要登录：未登录时直接进入扫码登录页（返回本页后 onShow 会重新判断）
    if (this._tab === 'mine' && !readLogin()) {
      console.log('[Songs] mine requires login');
      wx.navigateTo({
        url: '/pages/login/index?need=mine',
        fail: (err) => {
          console.error('[Songs] navigate login failed', err && err.errMsg ? err.errMsg : err);
        },
      });
    }
    this.reload();
  },

  onShow() {
    this.reload();
  },

  reload() {
    const isMine = this._tab === 'mine';
    if (isMine && !readLogin()) {
      // 未登录时不能查看我的曲库内容
      this._items = [];
      this.setData({ titleText: '我的曲库', emptyText: '请先扫码登录后查看我的曲库', statusText: '' });
      this.refreshView();
      return;
    }
    this.buildItems();
    this.refreshView();
    this.refreshRemote();
  },

  // 拼装列表：内置/本地自定义 + 已同步的在线条目 + 末尾搜索入口
  buildItems() {
    const isMine = this._tab === 'mine';
    const items = [];
    const seen = {};
    if (isMine) {
      const online = this._myOnline || [];
      for (let i = 0; i < online.length; i++) {
        const it = online[i];
        if (!it || !it.id || seen[it.id]) continue;
        seen[it.id] = true;
        let tag = '待审核';
        if (it.status === 'published') tag = '已发布';
        else if (it.status === 'rejected') tag = '未通过';
        let summary = it.summary || '在线曲目';
        if (it.status === 'rejected') summary += it.reviewNote ? ' · ' + it.reviewNote : ' · 未通过审核';
        else if (it.status === 'pending') summary += ' · 等待审核';
        items.push({
          id: it.id,
          song: getSongById(it.id) || null,
          online: true,
          action: '',
          tag: tag,
          status: it.status || 'pending',
          title: it.title || '未命名曲目',
          summary: summary,
        });
      }
      const custom = getCustomSongs();
      for (let i = 0; i < custom.length; i++) {
        const s = custom[i];
        if (seen[s.id]) continue;
        seen[s.id] = true;
        items.push({ id: s.id, song: s, online: false, action: '', tag: '本地', status: 'published', title: s.title, summary: '' });
      }
    } else {
      const builtin = getBuiltinSongs();
      for (let i = 0; i < builtin.length; i++) {
        const s = builtin[i];
        seen[s.id] = true;
        items.push({ id: s.id, song: s, meta: s, online: false, action: '', tag: '推荐', status: 'published', title: s.title, summary: '' });
      }
      const online = this._onlineItems && this._onlineItems.length ? this._onlineItems : loadCatalogCache();
      for (let i = 0; i < online.length; i++) {
        const it = online[i];
        if (!it || !it.id || seen[it.id]) continue;
        seen[it.id] = true;
        items.push({
          id: it.id,
          song: getSongById(it.id) || null,
          meta: it,
          online: true,
          action: '',
          tag: '在线',
          status: 'published',
          title: it.title || '未命名曲目',
          summary: it.summary || '在线曲目',
        });
      }
      // 推荐列表：按「全局调用次数（热度）+ 推荐位 + 难度」排序，并给每首标注难度
      decorateAndSort(items, this._playCounts);
    }
    // 搜索入口作为列表项，和曲目一样可被焦点选中；我的曲库为空时只显示空态，不展示搜索入口
    const hasSongs = items.length > 0;
    if (!isMine || hasSongs) {
      items.push({ id: ACTION_SEARCH, song: null, action: 'search', tag: '搜索', title: '搜索曲目', desc: '说出曲名，快速找到想弹的曲子' });
    }
    // 已注册用户总是能打开我的曲库；需要在新网页登录管理后台时，从这里打开网页端扫码登录
    if (isMine) {
      items.push({
        id: ACTION_WEB_LOGIN,
        song: null,
        action: 'web-login',
        tag: '登录',
        title: '扫码登录网页端',
        desc: '手机/电脑打开网页登录页展示二维码后，用这里扫码',
      });
    }
    this._items = items;
    if (this._focus >= items.length) this._focus = 0;
    const emptyText = isMine && !hasSongs ? '我的曲库还是空的，可在网页「我的空间」上传 MIDI' : '';
    this.setData({ titleText: isMine ? '我的曲库' : '推荐曲目', emptyText: emptyText });
  },

  // 异步同步在线数据：推荐拉在线目录、我的曲库拉当前设备的曲目；失败时保留本地数据
  refreshRemote() {
    const isMine = this._tab === 'mine';
    if (isMine && !readLogin()) return;
    const seq = (this._remoteSeq = (this._remoteSeq || 0) + 1);
    if (isMine) {
      fetchMySongs()
        .then((items) => {
          if (seq !== this._remoteSeq) return;
          this._myOnline = items;
          this.applyRemoteItems();
          this.setData({ statusText: items.length ? '已同步我的曲库 · ' + items.length + ' 首' : '' });
        })
        .catch((error) => {
          if (seq !== this._remoteSeq) return;
          console.warn('[Songs] sync my songs failed', error && error.message ? error.message : error);
          this.setData({ statusText: error && error.status === 401 ? '登录状态已失效，请重新扫码登录' : '我的曲库未连接，显示本地内容' });
        });
      return;
    }
    // 同时拉在线目录与全局调用次数；任一失败都回退到各自本地缓存
    const catalogTask = fetchCatalog()
      .then((items) => ({ ok: true, items: items }))
      .catch((error) => ({ ok: false, error: error }));
    const playsTask = fetchPlayCounts().catch(() => loadPlayCountsCache());
    Promise.all([catalogTask, playsTask]).then((results) => {
      if (seq !== this._remoteSeq) return;
      const cat = results[0];
      this._playCounts = results[1] || {};
      if (cat.ok) {
        this._onlineItems = cat.items;
        this.applyRemoteItems();
        this.setData({ statusText: cat.items.length ? '在线曲库已更新 · ' + cat.items.length + ' 首' : '' });
        return;
      }
      const error = cat.error;
      console.warn('[Songs] sync catalog failed', error && error.message ? error.message : error);
      const cached = loadCatalogCache();
      this._onlineItems = cached;
      this.applyRemoteItems();
      this.setData({ statusText: cached.length ? '在线曲库未连接，显示本地缓存' : '' });
    });
  },

  // 在线数据更新后重建列表，并按 id 保持当前焦点
  applyRemoteItems() {
    const focusItem = this._items && this._items[this._focus] ? this._items[this._focus] : null;
    const focusId = focusItem ? focusItem.id : '';
    this.buildItems();
    if (focusId) {
      for (let i = 0; i < this._items.length; i++) {
        if (this._items[i].id === focusId) {
          this._focus = i;
          break;
        }
      }
    }
    this.refreshView();
  },

  refreshView() {
    const items = this._items || [];
    const total = items.length;
    if (!total) {
      this.setData({ rows: [], windowText: '' });
      return;
    }
    if (this._focus >= total) this._focus = total - 1;
    const focus = Math.max(0, Math.min(this._focus, total - 1));
    this._focus = focus;
    if (focus < this._winStart) this._winStart = focus;
    if (focus >= this._winStart + WINDOW_SIZE) this._winStart = focus - WINDOW_SIZE + 1;
    if (this._winStart < 0) this._winStart = 0;

    const rows = [];
    for (let i = this._winStart; i < total && i < this._winStart + WINDOW_SIZE; i++) {
      const item = items[i];
      const isAction = Boolean(item.action);
      let title = item.title;
      let desc = item.desc;
      if (!isAction) {
        // 在线曲目标题以最新列表为准，避免本地曲谱缓存里的旧标题盖住服务端改名
        title = item.online && item.title ? item.title : item.song ? item.song.title : item.title;
        desc = item.song ? summarizeSong(item.song) : item.summary || '在线曲目 · 确认加载曲谱';
      }
      rows.push({
        key: item.id,
        idx: i,
        title: title,
        desc: desc,
        tag: item.difficultyLabel || item.tag || (isAction ? '搜索' : ''),
        className: 'item' + (i === focus ? ' item-active' : ''),
      });
    }
    this.setData({
      rows: rows,
      windowText: this._winStart + 1 + '–' + (this._winStart + rows.length) + ' / ' + total,
    });
  },

  move(delta) {
    if (this._dialogVisible) return;
    const total = this._items ? this._items.length : 0;
    if (!total) return;
    this._focus = (this._focus + delta + total) % total;
    this.refreshView();
  },

  onRowTap(event) {
    if (this._dialogVisible) return;
    const dataset = event && event.target && event.target.dataset ? event.target.dataset : null;
    if (!dataset || dataset.idx === undefined) return;
    const idx = Number(dataset.idx);
    if (!Number.isFinite(idx) || idx < 0 || idx >= this._items.length) return;
    this._focus = idx;
    this.refreshView();
    this.activate();
  },

  activate() {
    if (this._dialogVisible) return;
    const item = this._items && this._items[this._focus];
    if (!item) return;
    if (item.action === 'search') {
      console.log('[Songs] open search');
      wx.navigateTo({
        url: '/pages/search/index',
        fail: (err) => {
          console.error('[Songs] navigate search failed', err && err.errMsg ? err.errMsg : err);
        },
      });
      return;
    }
    if (item.action === 'web-login') {
      console.log('[Songs] open web login');
      wx.navigateTo({
        url: '/pages/login/index?purpose=web&from=songs',
        fail: (err) => {
          console.error('[Songs] navigate web login failed', err && err.errMsg ? err.errMsg : err);
        },
      });
      return;
    }
    if (item.status && item.status !== 'published') {
      const text = item.status === 'rejected' ? '该曲目未通过审核，无法练习' : '该曲目待审核，通过后可练习';
      console.log('[Songs] not playable', JSON.stringify({ id: item.id, status: item.status }));
      this.setData({ statusText: text });
      return;
    }
    if (item.song) {
      this.openModeDialog(item.song);
      return;
    }
    this.loadAndOpen(item);
  },

  // 在线曲目首次练习时拉取完整曲谱并写入本地缓存
  loadAndOpen(item) {
    if (!item || !item.id || this._loadingId) return;
    this._loadingId = item.id;
    this.setData({ statusText: '正在加载曲谱…' });
    fetchSongDetail(item.id)
      .then((song) => {
        this._loadingId = '';
        if (!song) throw new Error('曲谱数据无效');
        if (this._items) {
          for (let i = 0; i < this._items.length; i++) {
            if (this._items[i].id === song.id) this._items[i].song = song;
          }
        }
        this.setData({ statusText: '' });
        this.openModeDialog(song);
        console.log('[Songs] online song loaded', JSON.stringify({ id: song.id, title: song.title }));
      })
      .catch((error) => {
        this._loadingId = '';
        console.warn('[Songs] load song failed', item.id, error && error.message ? error.message : error);
        this.setData({ statusText: '曲谱加载失败，请检查网络后重试' });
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
    console.log('[Songs] mode dialog open', JSON.stringify({ id: song.id, title: song.title }));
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
    console.log('[Songs] open practice', JSON.stringify({ id: song.id, title: song.title, mode }));
    wx.navigateTo({
      url: '/pages/practice/index?songId=' + song.id + '&mode=' + mode,
      fail: (err) => {
        console.error('[Songs] navigateTo failed', err && err.errMsg ? err.errMsg : err);
      },
    });
  },

  onKeyDown(event) {
    if (!event) return;
    if (event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
      const delta = event.code === 'ArrowDown' ? 1 : -1;
      if (this._dialogVisible) {
        this._dialogFocus = (this._dialogFocus + delta + FOCUS_COUNT) % FOCUS_COUNT;
        this.refreshDialog();
      } else {
        this.move(delta);
      }
      return;
    }
    if (event.code === 'Enter') {
      event.preventDefault();
      if (this._dialogVisible) this.confirmModeDialog();
      else this.activate();
      return;
    }
    if (event.code === 'Backspace' && this._dialogVisible) {
      event.preventDefault();
      this.closeModeDialog();
    }
  },

  onKeyUp(event) {
    if (!event) return;
    if (event.code === 'Enter' || event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
    }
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
        <text class="card-title">{{titleText}}</text>
        <text class="card-window">{{windowText}}</text>
      </view>
      <text ink:if="{{statusText}}" class="status-line">{{statusText}}</text>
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
        <text ink:if="{{emptyText}}" class="empty">{{emptyText}}</text>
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

.status-line {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
  padding: 0 2px;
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

.empty {
  font-size: 12px;
  font-weight: 400;
  color: var(--green-60);
  padding: 4px 2px;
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
