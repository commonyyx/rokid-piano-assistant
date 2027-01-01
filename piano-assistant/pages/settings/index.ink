<script def>
{
  "navigationBarTitleText": "设置",
  "target": "_blank",
  "description": "设置页：窄窗口焦点列表，可切换背景音乐、选择音符下落速度、进入弹奏校准、扫码登录网页端与查看关于说明。"
}
</script>

<script setup>
import wx from 'wx';
import { getCalibration, formatLatency } from '../../data/calibration';
import { readNoteSpeedMode, writeNoteSpeedMode, nextNoteSpeedMode, describeNoteSpeedMode, NOTE_SPEED_LABELS } from '../../data/note-speed';

const STORAGE_BGM = 'piano.bgm.v1';
const WINDOW_SIZE = 4;

const ABOUT_TEXT = '音符随节奏下落，对准判定线弹奏，麦克风实时识别音高并推进谱面。练习模式自由节奏，挑战模式按原速下落并实时判定准度。';

function readRaw(key) {
  try {
    return localStorage.getItem(key) || '';
  } catch (error) {
    return '';
  }
}

function writeRaw(key, value) {
  try {
    localStorage.setItem(key, value);
    return true;
  } catch (error) {
    return false;
  }
}

export default {
  data: {
    windowText: '',
    rows: [],
    aboutVisible: false,
    aboutText: ABOUT_TEXT,
    hint: '↑↓ / 滑动 选择 · 轻拍确认',
  },

  onLoad() {
    this._focus = 0;
    this._winStart = 0;
    this._about = false;
    this._lastRingAt = 0;
    this.refresh();
  },

  onShow() {
    this.refresh();
  },

  bgmEnabled() {
    return readRaw(STORAGE_BGM) !== '0';
  },

  buildItems() {
    const calib = getCalibration();
    const calibText = calib.calibrated ? formatLatency(calib.latencyMs) : '未校准';
    const speedMode = readNoteSpeedMode();
    return [
      { id: 'bgm', title: '背景音乐', desc: this.bgmEnabled() ? '开 · 首页演示曲随音符发声' : '已关闭', value: this.bgmEnabled() ? '开' : '关' },
      { id: 'speed', title: '音符下落速度', desc: describeNoteSpeedMode(speedMode) + ' · 轻拍切换', value: NOTE_SPEED_LABELS[speedMode] || '自适应' },
      { id: 'calib', title: '弹奏校准', desc: '按节拍器慢弹音阶 · ' + calibText, value: '进入' },
      { id: 'web', title: '扫码登录网页端', desc: '手机/电脑浏览器登录「我的空间」管理曲库', value: '进入' },
      { id: 'about', title: '关于', desc: '游戏玩法说明', value: this._about ? '收起' : '查看' },
    ];
  },

  refresh() {
    const items = this.buildItems();
    this._items = items;
    if (this._focus >= items.length) this._focus = items.length - 1;
    if (this._focus < this._winStart) this._winStart = this._focus;
    if (this._focus >= this._winStart + WINDOW_SIZE) this._winStart = this._focus - WINDOW_SIZE + 1;
    if (this._winStart < 0) this._winStart = 0;
    const rows = [];
    for (let i = this._winStart; i < items.length && i < this._winStart + WINDOW_SIZE; i++) {
      rows.push({
        key: items[i].id,
        idx: i,
        title: items[i].title,
        desc: items[i].desc,
        value: items[i].value,
        className: 'item' + (i === this._focus ? ' item-active' : ''),
      });
    }
    this.setData({
      rows: rows,
      windowText: this._winStart + 1 + '–' + (this._winStart + rows.length) + ' / ' + items.length,
      aboutVisible: this._about,
    });
  },

  move(delta) {
    const total = this._items ? this._items.length : 0;
    if (!total) return;
    this._focus = (this._focus + delta + total) % total;
    this.refresh();
  },

  activate() {
    const item = this._items && this._items[this._focus];
    if (!item) return;
    if (item.id === 'bgm') {
      writeRaw(STORAGE_BGM, this.bgmEnabled() ? '0' : '1');
      console.log('[Settings] bgm', this.bgmEnabled() ? 'on' : 'off');
      this.refresh();
      return;
    }
    if (item.id === 'speed') {
      const next = nextNoteSpeedMode(readNoteSpeedMode());
      writeNoteSpeedMode(next);
      console.log('[Settings] note speed', next);
      this.refresh();
      return;
    }
    if (item.id === 'calib') {
      console.log('[Settings] open calibrate');
      this.go('/pages/calibrate/index');
      return;
    }
    if (item.id === 'web') {
      console.log('[Settings] open web login');
      this.go('/pages/login/index?purpose=web&from=settings');
      return;
    }
    if (item.id === 'about') {
      this._about = !this._about;
      this.refresh();
    }
  },

  go(url) {
    wx.navigateTo({
      url: url,
      fail: (err) => {
        console.error('[Settings] navigate failed', err && err.errMsg ? err.errMsg : err);
      },
    });
  },

  onRowTap(event) {
    const dataset = event && event.target && event.target.dataset ? event.target.dataset : null;
    if (!dataset || dataset.idx === undefined) return;
    const idx = Number(dataset.idx);
    if (!Number.isFinite(idx) || idx < 0 || idx >= this._items.length) return;
    this._focus = idx;
    this.refresh();
    this.activate();
  },

  onKeyDown(event) {
    if (!event) return;
    if (event.code === 'ArrowUp' || event.code === 'ArrowDown') {
      event.preventDefault();
      this.move(event.code === 'ArrowUp' ? -1 : 1);
      return;
    }
    if (event.code === 'Enter') {
      event.preventDefault();
      this.activate();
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
    if (event.code !== 'Swipe' && event.code !== 'Tap') return;
    const now = Date.now();
    if (now - this._lastRingAt < 150) {
      event.preventDefault();
      return;
    }
    this._lastRingAt = now;
    event.preventDefault();
    if (event.code === 'Swipe') {
      const direction = event.parameters && event.parameters.direction;
      this.move(direction === 'right' ? 1 : -1);
      return;
    }
    this.activate();
  },
};
</script>

<page>
  <view class="page">
    <view class="card">
      <view class="card-head">
        <text class="card-title">设置</text>
        <text class="card-window">{{windowText}}</text>
      </view>

      <view class="list">
        <view ink:for="{{rows}}" class="{{item.className}}" data-idx="{{item.idx}}" bindtap="onRowTap">
          <view class="item-main">
            <text class="item-title">{{item.title}}</text>
            <text class="item-desc">{{item.desc}}</text>
          </view>
          <text class="item-value">{{item.value}}</text>
        </view>
      </view>

      <text ink:if="{{aboutVisible}}" class="about">{{aboutText}}</text>
    </view>

    <text class="hint">{{hint}}</text>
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

.item-title {
  font-size: 14px;
  font-weight: 700;
  color: var(--green);
}

.item-desc {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}

.item-value {
  font-size: 12px;
  font-weight: 600;
  color: var(--green-60);
}

.item-active .item-title,
.item-active .item-desc,
.item-active .item-value {
  color: #000000;
}

.about {
  font-size: 11px;
  font-weight: 400;
  line-height: 1.5;
  color: var(--green-60);
  padding: 4px 6px;
  border-radius: 6px;
  background-color: rgba(64, 255, 94, 0.08);
}

.hint {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}
</style>
