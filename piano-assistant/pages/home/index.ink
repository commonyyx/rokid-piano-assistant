<script def>
{
  "navigationBarTitleText": "钢琴助手",
  "target": "_blank",
  "description": "钢琴助手首页：全屏循环播放带音频的钢琴演示视频作为虚化背景，菜单卡片居中悬浮在画面上方；可进入推荐曲目、我的曲库与设置。"
}
</script>

<script setup>
import wx from 'wx';

const STORAGE_BGM = 'piano.bgm.v1';
const STORAGE_DEVICE = 'piano.device.v1';
const WINDOW_SIZE = 4;

const MENU = [
  { id: 'recommend', title: '推荐曲目', desc: '热门与精选，直接开练' },
  { id: 'mine', title: '我的曲库', desc: '网页登录后管理我的曲库' },
  { id: 'settings', title: '设置', desc: '背景音乐、弹奏校准与关于' },
];

function readRaw(key) {
  try {
    return localStorage.getItem(key) || '';
  } catch (error) {
    return '';
  }
}

// 已扫码登录过（本地设备凭证里有 userCode）就直接进入我的曲库，不再重复要求登录
function readLogin() {
  const raw = readRaw(STORAGE_DEVICE);
  if (!raw) return null;
  try {
    const info = JSON.parse(raw);
    return info && info.userCode ? info : null;
  } catch (error) {
    return null;
  }
}

export default {
  data: {
    rows: [],
    windowText: '',
    hint: '↑↓ / 滑动 选择 · 轻拍确认',
    videoMuted: false,
  },

  onLoad() {
    try {
      this._focus = 0;
      this._winStart = 0;
      this._lastRingAt = 0;
      // 背景音乐已内嵌在 home-demo.mp4 中，无需运行时音频排程；只用静音开关控制
      this.setData({ videoMuted: !this.bgmEnabled() });
      this.refreshList();
      console.log('[Home] ready', JSON.stringify({ bgm: this.bgmEnabled(), videoAudio: true }));
    } catch (error) {
      const message = error && error.message ? error.message : String(error);
      console.error('[Home] init failed', message);
      this.setData({ hint: '初始化失败：' + message.slice(0, 30) });
    }
  },

  onShow() {
    try {
      // 从设置返回时同步背景音乐开关
      const muted = !this.bgmEnabled();
      if (muted !== this.data.videoMuted) this.setData({ videoMuted: muted });
      this.refreshList();
      this.resumeVideo();
    } catch (error) {
      console.error('[Home] onShow error', error && error.message ? error.message : error);
    }
  },

  onHide() {
    try {
      const ctx = this.getVideoContext();
      if (ctx && typeof ctx.pause === 'function') ctx.pause();
    } catch (error) {
      console.warn('[Home] pause video failed', error && error.message ? error.message : error);
    }
  },

  // 视频上下文延迟获取并缓存；环境不支持时返回 null，不影响菜单
  getVideoContext() {
    if (this._videoCtx !== undefined) return this._videoCtx;
    try {
      this._videoCtx = typeof wx.createVideoContext === 'function' ? wx.createVideoContext('homeDemo') : null;
    } catch (error) {
      this._videoCtx = null;
    }
    return this._videoCtx;
  },

  resumeVideo() {
    try {
      const ctx = this.getVideoContext();
      if (ctx && typeof ctx.play === 'function') ctx.play();
    } catch (error) {
      console.warn('[Home] resume video failed', error && error.message ? error.message : error);
    }
  },

  onVideoError(event) {
    const detail = event && event.detail ? event.detail : null;
    const message = detail && detail.message ? detail.message : 'unknown';
    console.error('[Home] video error', message);
    this.setData({ hint: '背景演示加载失败，菜单仍可正常使用' });
  },

  bgmEnabled() {
    return readRaw(STORAGE_BGM) !== '0';
  },

  // 首页菜单：我的曲库未登录时走网页登录引导页，已登录直接进入我的曲库
  refreshList() {
    const rows = [];
    for (let i = this._winStart; i < MENU.length && i < this._winStart + WINDOW_SIZE; i++) {
      const base = MENU[i];
      rows.push({
        id: base.id,
        idx: i,
        title: base.title,
        desc: base.desc,
        className: 'item' + (i === this._focus ? ' item-active' : ''),
      });
    }
    this.setData({
      rows: rows,
      windowText: this._winStart + 1 + '–' + (this._winStart + rows.length) + ' / ' + MENU.length,
    });
  },

  move(delta) {
    this._focus = (this._focus + delta + MENU.length) % MENU.length;
    if (this._focus < this._winStart) this._winStart = this._focus;
    if (this._focus >= this._winStart + WINDOW_SIZE) this._winStart = this._focus - WINDOW_SIZE + 1;
    this.refreshList();
  },

  activate() {
    const item = MENU[this._focus];
    if (!item) return;
    console.log('[Home] open', item.id);
    if (item.id === 'recommend') this.go('/pages/songs/index?tab=recommend');
    else if (item.id === 'mine') {
      const login = readLogin();
      if (login) this.go('/pages/songs/index?tab=mine');
      else this.go('/pages/login/index?need=mine&from=home');
    } else this.go('/pages/settings/index');
  },

  go(url) {
    wx.navigateTo({
      url: url,
      fail: (err) => {
        console.error('[Home] navigate failed', err && err.errMsg ? err.errMsg : err);
        this.setData({ hint: '打开页面失败，请重试' });
      },
    });
  },

  onItemTap(event) {
    const dataset = event && event.target && event.target.dataset ? event.target.dataset : null;
    if (!dataset || dataset.idx === undefined) return;
    const idx = Number(dataset.idx);
    if (!Number.isFinite(idx) || idx < 0 || idx >= MENU.length) return;
    this._focus = idx;
    this.refreshList();
    this.activate();
  },

  // 普通用户主路径：↑↓ / 镜腿滑动移动焦点、轻拍/确认键进入、返回键退出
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

  // 戒指用户：左右滑动切换焦点、点按确认（只在 keyup 处理一次，150ms 防抖）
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
    <video
      id="homeDemo"
      class="demo-video"
      src="/assets/home-demo.mp4"
      autoplay="true"
      loop="true"
      muted="{{videoMuted}}"
      object-fit="fill"
      binderror="onVideoError"
    ></video>

    <view class="overlay">
      <view class="card-ring">
        <view class="card">
          <view class="card-head">
            <text class="card-title">钢琴助手</text>
            <text class="card-window">{{windowText}}</text>
          </view>
          <view class="list">
            <view ink:for="{{rows}}" class="{{item.className}}" data-idx="{{item.idx}}" bindtap="onItemTap">
              <view class="item-main">
                <text class="item-title">{{item.title}}</text>
                <text class="item-desc">{{item.desc}}</text>
              </view>
              <text class="item-dot">›</text>
            </view>
          </view>
        </view>
      </view>

      <text class="hint">{{hint}}</text>
    </view>
  </view>
</page>

<style>
.page {
  position: relative;
  width: 100%;
  height: 100%;
  overflow: hidden;
  background-color: #000000;
}

.demo-video {
  position: absolute;
  left: 0;
  top: 0;
  width: 480px;
  height: 352px;
  z-index: 1;
}

.overlay {
  position: absolute;
  left: 0;
  top: 0;
  width: 100%;
  height: 100%;
  z-index: 2;
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 8px;
  padding: 8px 12px;
  box-sizing: border-box;
}

/* 外圈细描边形成双层轮廓，让卡片看起来悬浮在虚化背景之上 */
.card-ring {
  padding: 3px;
  border: 1px solid rgba(64, 255, 94, 0.24);
  border-radius: 18px;
  background-color: rgba(0, 0, 0, 0.35);
}

.card {
  width: 320px;
  padding: 10px 12px;
  box-sizing: border-box;
  display: flex;
  flex-direction: column;
  gap: 5px;
  background-color: rgba(2, 9, 4, 0.82);
  border: 1px solid rgba(64, 255, 94, 0.65);
  border-radius: 14px;
}

.card-head {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
}

.card-title {
  font-family: monospace;
  font-size: 16px;
  font-weight: 700;
  color: #40ff5e;
}

.card-window {
  font-size: 11px;
  font-weight: 400;
  color: rgba(64, 255, 94, 0.6);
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
  gap: 8px;
  padding: 6px 10px;
  border: 1px solid rgba(64, 255, 94, 0.32);
  border-radius: 10px;
  background-color: rgba(0, 0, 0, 0.35);
}

.item-active {
  border: 2px solid #40ff5e;
  background-color: rgba(64, 255, 94, 0.42);
}

.item-main {
  display: flex;
  flex-direction: row;
  align-items: baseline;
  gap: 8px;
}

.item-title {
  font-size: 14px;
  font-weight: 700;
  color: #40ff5e;
}

.item-desc {
  font-size: 11px;
  font-weight: 400;
  color: rgba(64, 255, 94, 0.6);
}

.item-dot {
  font-size: 14px;
  font-weight: 700;
  color: rgba(64, 255, 94, 0.6);
}

.item-active .item-title,
.item-active .item-desc,
.item-active .item-dot {
  color: #000000;
}

.hint {
  font-size: 11px;
  font-weight: 400;
  color: rgba(64, 255, 94, 0.85);
  background-color: rgba(0, 0, 0, 0.6);
  border: 1px solid rgba(64, 255, 94, 0.2);
  padding: 3px 12px;
  border-radius: 9999px;
}
</style>
