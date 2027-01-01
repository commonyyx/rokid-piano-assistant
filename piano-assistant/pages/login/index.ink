<script def>
{
  "navigationBarTitleText": "扫码登录",
  "target": "_blank",
  "description": "扫码登录页：我的曲库入口先显示文字与语音指引（告知先打开网页登录入口），确认后再用眼镜扫描网页端登录二维码；首次自动注册、之后直接登录并进入我的空间。"
}
</script>

<script setup>
// 轻量后端地址（网页登录页与接口都在自己的服务器上）
const API_BASE = 'https://www.commonmind.wang/piano-api';
// 兼容旧版绑定页已生成的设备 ID（服务端管理员白名单按设备 ID 登记）
const STORAGE_DEVICE_ID = 'piano.deviceId.v1';
const STORAGE_DEVICE = 'piano.device.v1';
const QR_PREFIX = 'piano-login:';
// 网页端登录入口：用户在手机/电脑浏览器打开它登录并展示二维码
const LOGIN_PAGE_URL = 'www.commonmind.wang/piano-api/login';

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
    console.error('[Login] storage write failed', error && error.message ? error.message : error);
    return false;
  }
}

function randomHex(byteLen) {
  try {
    if (typeof crypto !== 'undefined' && crypto.getRandomValues) {
      const bytes = new Uint8Array(byteLen);
      crypto.getRandomValues(bytes);
      let out = '';
      for (let i = 0; i < bytes.length; i++) out += bytes[i].toString(16).padStart(2, '0');
      return out;
    }
  } catch (error) {
    // 回退到 Math.random
  }
  let out = '';
  for (let i = 0; i < byteLen; i++) out += Math.floor(Math.random() * 256).toString(16).padStart(2, '0');
  return out;
}

function cameraErrorMessage(error) {
  const name = error && error.name ? String(error.name) : '';
  if (name === 'NotAllowedError' || name === 'PermissionDeniedError' || name === 'SecurityError') {
    return '摄像头权限被拒绝，请在系统设置中允许相机权限';
  }
  if (name === 'NotFoundError' || name === 'DevicesNotFoundError') return '未找到摄像头';
  if (name === 'NotReadableError' || name === 'TrackStartError') return '摄像头被占用或打开失败';
  if (name === 'OverconstrainedError') return '当前设备不支持所需的摄像头模式';
  return error && error.message ? String(error.message) : '扫码失败，请重试';
}

export default {
  data: {
    badgeText: '未注册',
    badgeClass: 'badge',
    statusText: '设备未注册',
    descText: '',
    urlText: '',
    userLine: '',
    roleLine: '',
    deviceLine: '',
    errorText: '',
    primaryVisible: true,
    primaryText: '扫码注册并登录',
    primaryClass: 'btn btn-active',
    hintText: '确认键 / 点按扫码 · 返回键退出',
  },

  onLoad(query) {
    this._mode = 'idle'; // idle | scanning | success
    this._busy = false;
    this._lastRingAt = 0;
    this._navigated = false;
    this._autoNavTimer = null;
    this._needMine = Boolean(query && query.need === 'mine');
    // 网页端扫码登录入口（我的曲库/设置）：让已注册用户在手机或电脑浏览器登录「我的空间」
    this._webMode = Boolean(query && query.purpose === 'web');
    // 来自首页「我的曲库」：登录成功后直接用我的曲库页替换登录页，返回键回到首页
    this._fromHome = Boolean(query && query.from === 'home');
    this._device = this.loadOrCreateDevice();
    if (this._webMode) {
      this.showWebGuide('', true);
      console.log('[Login] mode web', JSON.stringify({ registered: Boolean(this._device.userCode), deviceCode: this._device.deviceCode }));
      return;
    }
    // 已登录过：从首页再点我的曲库时直接进入曲库，不再重复要求登录
    if (this._needMine && this._fromHome && this._device.userCode) {
      this._enterMineOnReady = true;
      this.setData({
        statusText: '正在进入我的曲库',
        descText: '已登录，用户 ' + this._device.userCode,
        hintText: '请稍候...',
        primaryVisible: false,
      });
      console.log('[Login] already logged in, enter mine directly', this._device.userCode);
      return;
    }
    // 我的曲库入口先展示文字 + 语音指引，不直接启动扫码
    if (this._needMine) this.showGuide('', true);
    else this.showIdle('');
    if (this._device.userCode) {
      console.log('[Login] registered', JSON.stringify({ userCode: this._device.userCode, deviceCode: this._device.deviceCode, role: this._device.role }));
    } else {
      console.log('[Login] new device', JSON.stringify({ deviceCode: this._device.deviceCode }));
    }
  },

  onReady() {
    if (this._enterMineOnReady) {
      this._enterMineOnReady = false;
      this.enterMine();
    }
  },

  onShow() {
    // 从我的曲库返回登录页时允许再次进入
    if (this._mode === 'success') this._navigated = false;
  },

  onUnload() {
    if (this._autoNavTimer) {
      clearTimeout(this._autoNavTimer);
      this._autoNavTimer = null;
    }
  },

  // 读取或生成设备凭证：deviceId + deviceToken，设备本身即用户登录凭证
  loadOrCreateDevice() {
    let deviceId = readRaw(STORAGE_DEVICE_ID);
    if (!/^dev_[0-9a-f]{16}$/.test(deviceId)) {
      deviceId = 'dev_' + randomHex(8);
      writeRaw(STORAGE_DEVICE_ID, deviceId);
    }
    let info = null;
    const raw = readRaw(STORAGE_DEVICE);
    if (raw) {
      try {
        info = JSON.parse(raw);
      } catch (error) {
        info = null;
      }
    }
    const tokenOk = info && info.deviceId === deviceId && /^dt_[0-9a-f]{16,48}$/.test(String(info.deviceToken || ''));
    if (!tokenOk) {
      // 首次使用或旧数据缺少设备凭证：生成新的设备凭证，等待首次扫码注册
      info = {
        deviceId: deviceId,
        deviceToken: 'dt_' + randomHex(16),
        deviceCode: 'D' + deviceId.slice(-6).toUpperCase(),
        userCode: '',
        role: '',
        registeredAt: 0,
        lastLoginAt: 0,
      };
      writeRaw(STORAGE_DEVICE, JSON.stringify(info));
    }
    if (!info.deviceCode) info.deviceCode = 'D' + deviceId.slice(-6).toUpperCase();
    return info;
  },

  saveDevice() {
    writeRaw(STORAGE_DEVICE, JSON.stringify(this._device));
  },

  showIdle(errorText) {
    const info = this._device || {};
    const registered = Boolean(info.userCode);
    this._mode = 'idle';
    this.setData({
      badgeText: registered ? '已注册' : '未注册',
      badgeClass: registered ? 'badge badge-on' : 'badge',
      statusText: registered ? '设备已注册' : '设备未注册',
      descText: registered
        ? '用手机打开网页登录页展示二维码，扫码即可登录网页端'
        : '用手机打开网页登录页展示二维码，首次扫码将自动注册账号并把本机设为登录凭证',
      urlText: LOGIN_PAGE_URL,
      userLine: registered ? '用户 ' + info.userCode : '',
      roleLine: registered ? '身份 ' + (info.role === 'admin' ? '管理员' : '普通用户') : '',
      deviceLine: '设备 ' + (info.deviceCode || '-'),
      errorText: errorText || '',
      primaryVisible: true,
      primaryText: registered ? '扫码登录' : '扫码注册并登录',
      primaryClass: 'btn btn-active',
      hintText: '确认键 / 点按扫码 · 返回键退出',
    });
  },

  // 我的曲库引导：先展示网址与操作说明并语音播报，按确认键后才进入扫码
  showGuide(errorText, speak) {
    const info = this._device || {};
    const registered = Boolean(info.userCode);
    this._mode = 'guide';
    this.setData({
      badgeText: registered ? '已注册' : '未注册',
      badgeClass: registered ? 'badge badge-on' : 'badge',
      statusText: '先登录网页端',
      descText: '查看和管理自己的曲目需要先登录：用手机或电脑浏览器打开下面的网址，打开网页后展示二维码，再按确认键扫码。',
      urlText: LOGIN_PAGE_URL,
      userLine: registered ? '用户 ' + info.userCode : '',
      roleLine: registered ? '身份 ' + (info.role === 'admin' ? '管理员' : '普通用户') : '',
      deviceLine: '设备 ' + (info.deviceCode || '-'),
      errorText: errorText || '',
      primaryVisible: true,
      primaryText: '开始扫码登录',
      primaryClass: 'btn btn-active',
      hintText: '确认键 / 点按 开始扫码 · 返回键退出',
    });
    if (speak) this.speakGuide();
  },

  // 网页端扫码登录引导：已注册用户想在新浏览器登录网页管理曲库时使用
  showWebGuide(errorText, speak) {
    const info = this._device || {};
    const registered = Boolean(info.userCode);
    this._mode = 'guide';
    this.setData({
      badgeText: registered ? '已注册' : '未注册',
      badgeClass: registered ? 'badge badge-on' : 'badge',
      statusText: '扫码登录网页端',
      descText: '在手机或电脑浏览器打开下面的网址，打开网页后展示二维码，再按确认键扫码；扫码成功后网页端会自动进入「我的空间」。',
      urlText: LOGIN_PAGE_URL,
      userLine: registered ? '用户 ' + info.userCode : '',
      roleLine: registered ? '身份 ' + (info.role === 'admin' ? '管理员' : '普通用户') : '',
      deviceLine: '设备 ' + (info.deviceCode || '-'),
      errorText: errorText || '',
      primaryVisible: true,
      primaryText: '开始扫码登录',
      primaryClass: 'btn btn-active',
      hintText: '确认键 / 点按 开始扫码 · 返回键退出',
    });
    if (speak) this.speakGuide('在手机或电脑浏览器打开屏幕上的网址展示二维码，按确认键开始扫码。');
  },

  // 语音提示：告诉用户需要先打开网页登录
  speakGuide(text) {
    try {
      if (typeof speechSynthesis === 'undefined' || typeof SpeechSynthesisUtterance === 'undefined') return;
      const content = text || '查看我的曲库需要扫码登录，单击确认后开始扫码。';
      const utterance = new SpeechSynthesisUtterance(content);
      utterance.voice = 'female-tianmei';
      speechSynthesis.speak(utterance, 'immediate');
      console.log('[Login] guide spoken');
    } catch (error) {
      console.warn('[Login] speak failed', error && error.message ? error.message : error);
    }
  },

  showScanning() {
    this._mode = 'scanning';
    this.setData({
      badgeText: '扫描中',
      badgeClass: 'badge',
      statusText: '正在扫描二维码',
      descText: '请将眼镜对准网页登录页上的二维码，保持稳定',
      urlText: '',
      errorText: '',
      primaryVisible: false,
      hintText: '扫描中，请稍候...',
    });
  },

  showSuccess(data) {
    const info = this._device;
    const user = data.user || {};
    info.userCode = user.userCode || info.userCode || '';
    info.role = user.role || info.role || 'user';
    info.deviceCode = data.deviceCode || info.deviceCode || '';
    info.lastLoginAt = Date.now();
    if (!info.registeredAt) info.registeredAt = Date.now();
    this._device = info;
    this.saveDevice();

    this._mode = 'success';
    this._navigated = false;
    const isRegister = data.mode === 'register';
    const isWeb = this._webMode;
    const roleText = info.role === 'admin' ? '管理员' : '普通用户';
    this.setData({
      badgeText: '已登录',
      badgeClass: 'badge badge-on',
      statusText: isRegister ? '注册并登录成功' : '登录成功',
      descText: isWeb
        ? '网页端登录成功，正在返回…'
        : (this._needMine ? '登录成功，正在进入我的曲库…' : '网页端已登录，请到「我的空间」查看'),
      urlText: '',
      userLine: '用户 ' + info.userCode,
      roleLine: '身份 ' + roleText,
      deviceLine: '设备 ' + info.deviceCode,
      errorText: '',
      primaryVisible: true,
      primaryText: isWeb ? '返回' : (this._needMine ? '进入我的曲库' : '再次扫码'),
      primaryClass: 'btn btn-active',
      hintText: isWeb
        ? '即将返回上一页，也可按确认键立即返回'
        : (this._needMine ? '即将进入我的曲库，也可按确认键立即进入' : '确认键 / 点按再次扫码 · 返回键退出'),
    });
    console.log('[Login] device saved', JSON.stringify({ userCode: info.userCode, role: info.role, webMode: isWeb }));
    // 扫码成功后自动继续：网页端登录返回上一页；我的曲库入口自动进入曲库
    if (this._autoNavTimer) clearTimeout(this._autoNavTimer);
    const self = this;
    if (isWeb) {
      this._autoNavTimer = setTimeout(function () {
        self._autoNavTimer = null;
        if (self._mode === 'success') self.leaveWebLogin();
      }, 700);
    } else if (this._needMine) {
      this._autoNavTimer = setTimeout(function () {
        self._autoNavTimer = null;
        if (self._mode === 'success') self.enterMine();
      }, 700);
    }
  },

  // 主操作：登录成功且来自我的曲库入口时进入曲库；其余情况开始扫码
  primaryAction() {
    if (this._mode === 'scanning') return;
    if (this._webMode && this._mode === 'success') {
      this.leaveWebLogin();
      return;
    }
    if (this._needMine && this._mode === 'success') {
      this.enterMine();
      return;
    }
    this.startScan();
  },

  // 网页端扫码登录成功后的返回：回到打开扫码页的那一页（我的曲库或设置）
  leaveWebLogin() {
    if (this._navigated) return;
    this._navigated = true;
    if (this._autoNavTimer) {
      clearTimeout(this._autoNavTimer);
      this._autoNavTimer = null;
    }
    wx.navigateBack({
      fail: () => {
        this._navigated = false;
        wx.redirectTo({
          url: '/pages/songs/index?tab=mine',
          fail: (err) => {
            console.error('[Login] redirect after web login failed', err && err.errMsg ? err.errMsg : err);
          },
        });
      },
    });
  },

  // 进入我的曲库：来自首页时用 redirectTo 替换登录页（返回键回首页）；从曲目页跳来时返回曲目页
  enterMine() {
    if (this._navigated) return;
    this._navigated = true;
    if (this._autoNavTimer) {
      clearTimeout(this._autoNavTimer);
      this._autoNavTimer = null;
    }
    const openMine = () => {
      wx.navigateTo({
        url: '/pages/songs/index?tab=mine',
        fail: (err) => {
          this._navigated = false;
          console.error('[Login] navigate mine failed', err && err.errMsg ? err.errMsg : err);
        },
      });
    };
    if (this._fromHome) {
      wx.redirectTo({
        url: '/pages/songs/index?tab=mine',
        fail: (err) => {
          console.error('[Login] redirect mine failed', err && err.errMsg ? err.errMsg : err);
          openMine();
        },
      });
      return;
    }
    wx.navigateBack({
      fail: () => {
        openMine();
      },
    });
  },

  onPrimaryTap() {
    this.primaryAction();
  },

  onKeyUp(event) {
    if (!event) return;
    if (event.code === 'Enter') {
      event.preventDefault();
      this.primaryAction();
    }
  },

  // Rokid Ring：点按等同确认键（只在 keyup 阶段处理，150ms 防抖）
  onRingEvent(event) {
    if (!event || event.type !== 'keyup' || event.code !== 'Tap') return;
    const now = Date.now();
    if (now - this._lastRingAt < 150) {
      event.preventDefault();
      return;
    }
    this._lastRingAt = now;
    event.preventDefault();
    this.primaryAction();
  },

  // 摄像头扫码：getUserMedia → ImageCapture 拍照（wide + 系统预览）→ BarcodeDetector 识别 → 上报登录票据与设备凭证
  async startScan() {
    if (this._busy) return;
    this._busy = true;
    this.showScanning();
    console.log('[Login] scan start');

    let stream = null;
    try {
      if (typeof navigator === 'undefined' || !navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
        throw new Error('当前环境不支持摄像头');
      }
      if (typeof ImageCapture === 'undefined') throw new Error('当前设备不支持拍照');
      if (typeof BarcodeDetector === 'undefined') throw new Error('当前设备不支持二维码识别');

      stream = await navigator.mediaDevices.getUserMedia({ video: true });
      const tracks = stream.getVideoTracks();
      if (!tracks || !tracks.length) throw new Error('未获取到摄像头');
      const videoTrack = tracks[0];
      const settings = typeof videoTrack.getSettings === 'function' ? videoTrack.getSettings() : {};
      console.log('[Login] camera ready', JSON.stringify({ width: settings.width || 0, height: settings.height || 0 }));

      const capture = new ImageCapture(videoTrack);
      let scanImage;
      try {
        scanImage = await capture.takePhoto({
          quality: 'high',
          mode: 'wide',
          enableSystemPreview: true,
        });
      } finally {
        try {
          videoTrack.stop();
        } catch (stopError) {
          // 忽略停止失败
        }
      }
      try {
        for (const track of stream.getTracks()) track.stop();
      } catch (stopAllError) {
        // 忽略停止失败
      }
      stream = null;

      let blob = scanImage;
      if (scanImage && !(typeof Blob !== 'undefined' && scanImage instanceof Blob)) {
        if (scanImage.data) blob = new Blob([scanImage.data], { type: scanImage.mimeType || 'image/jpeg' });
      }
      if (!blob) throw new Error('拍照失败，请重试');

      const detector = new BarcodeDetector({ formats: ['qr_code'] });
      const barcodes = await detector.detect(blob);
      const raw = barcodes && barcodes.length ? String(barcodes[0].rawValue || '').trim() : '';
      console.log('[Login] scan result', JSON.stringify({ count: barcodes ? barcodes.length : 0, raw: raw.slice(0, 80) }));

      if (!raw) throw new Error('未识别到二维码，请对准后重试');
      if (raw.indexOf(QR_PREFIX) !== 0) throw new Error('不是钢琴助手的登录二维码');
      const ticket = raw.slice(QR_PREFIX.length);
      if (!/^[A-Za-z0-9_-]{8,48}$/.test(ticket)) throw new Error('登录二维码内容无效');

      await this.authorize(ticket);
    } catch (error) {
      const message = cameraErrorMessage(error);
      console.error('[Login] scan failed', message);
      if (this._webMode) this.showWebGuide(message, false);
      else if (this._needMine) this.showGuide(message, false);
      else this.showIdle(message);
    } finally {
      if (stream) {
        try {
          for (const track of stream.getTracks()) track.stop();
        } catch (stopError) {
          // 忽略停止失败
        }
      }
      this._busy = false;
    }
  },

  async authorize(ticket) {
    const info = this._device;
    const response = await fetch(API_BASE + '/auth/authorize', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        ticket: ticket,
        deviceId: info.deviceId,
        deviceToken: info.deviceToken,
      }),
    });
    let data = null;
    try {
      data = await response.json();
    } catch (error) {
      data = null;
    }
    if (!response.ok || !data || !data.ok) {
      const message = data && data.message ? data.message : '登录失败（HTTP ' + response.status + '）';
      throw new Error(message);
    }
    console.log('[Login] authorized', JSON.stringify({ mode: data.mode, userCode: data.user && data.user.userCode, role: data.user && data.user.role, deviceCode: data.deviceCode }));
    this.showSuccess(data);
  },
};
</script>

<page>
  <view class="page">
    <view class="bar">
      <text class="title">扫码登录</text>
      <text class="{{badgeClass}}">{{badgeText}}</text>
    </view>

    <view class="panel">
      <text class="status">{{statusText}}</text>
      <text class="desc">{{descText}}</text>
      <text ink:if="{{urlText}}" class="url">{{urlText}}</text>
      <text ink:if="{{userLine}}" class="kv">{{userLine}}</text>
      <text ink:if="{{roleLine}}" class="kv">{{roleLine}}</text>
      <text ink:if="{{deviceLine}}" class="kv">{{deviceLine}}</text>
      <text ink:if="{{errorText}}" class="error">{{errorText}}</text>
    </view>

    <view class="actions">
      <button ink:if="{{primaryVisible}}" class="{{primaryClass}}" bindtap="onPrimaryTap">{{primaryText}}</button>
    </view>
    <text class="hint">{{hintText}}</text>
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

.badge {
  font-size: 13px;
  font-weight: 600;
  color: var(--green-60);
  border: 1px solid var(--green-40);
  border-radius: 9999px;
  padding: 2px 10px;
}

.badge-on {
  color: #000000;
  background-color: var(--green);
  border-color: var(--green);
}

.panel {
  display: flex;
  flex-direction: column;
  flex: 1;
  gap: 6px;
  padding: 12px;
  border: 2px solid var(--green-40);
  border-radius: 12px;
  background-color: #000000;
  box-sizing: border-box;
}

.status {
  font-family: monospace;
  font-size: 18px;
  font-weight: 700;
  color: var(--green);
}

.desc {
  font-size: 13px;
  font-weight: 400;
  line-height: 1.5;
  color: var(--green-60);
}

.kv {
  font-size: 15px;
  font-weight: 600;
  color: var(--green);
}

.url {
  font-family: monospace;
  font-size: 13px;
  font-weight: 700;
  color: var(--green);
  background-color: var(--green-08);
  border: 1px solid var(--green-40);
  border-radius: 8px;
  padding: 6px 8px;
}

.error {
  font-size: 13px;
  font-weight: 600;
  line-height: 1.4;
  color: var(--green);
  background-color: var(--green-08);
  border: 1px solid var(--green-40);
  border-radius: 8px;
  padding: 6px 8px;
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
  font-size: 15px;
  font-weight: 700;
  padding: 8px 28px;
}

.btn-active {
  background-color: var(--green);
  color: #000000;
}

.hint {
  font-size: 11px;
  font-weight: 400;
  color: var(--green-60);
}
</style>
