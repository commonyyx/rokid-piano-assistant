# 钢琴助手

帮助用户在 Rokid AI 眼镜上练习钢琴：选曲 → 瀑布流音符轨道展示简化乐谱 → 麦克风听音识别让谱面进度跟随实际弹奏推进。

## 当前阶段（2026-12-31）

- `pages/home/index`：首页（默认入口）。全屏循环视频背景（内嵌音轨）+ 居中悬浮菜单卡片（320px，`.card-ring` 外圈细描边 + 内层半透明黑底 `rgba(2,9,4,0.82)` 亮描边 + 胶囊 `hint`）。`<video id="homeDemo" src="/assets/home-demo.mp4" autoplay loop muted="{{videoMuted}}" object-fit="fill" binderror="onVideoError">`：源视频 384×282、12.5fps、9.6 秒 / 16 拍无缝循环、H.264 Constrained Baseline、无 B 帧，生成阶段已高斯虚化 + 压暗，并内嵌 9.6 秒 AAC 单声道音频（约 133KB，总包约 200KB），播放时拉伸到 480×352。`videoMuted` 由设置 `piano.bgm.v1` 控制（`onShow` 同步）；`onHide`/`onShow` 通过 `wx.createVideoContext('homeDemo')` 暂停/恢复播放（能力缺失时跳过）。菜单 3 项：推荐曲目 / 我的曲库 / 设置。选择「我的曲库」先读本地 `piano.device.v1`：已有 `userCode` 直接进 `/pages/songs/index?tab=mine`，未登录才进登录引导页。
- `pages/songs/index`：曲目列表页（`tab=recommend|mine`），窄卡片列表 + 末尾「搜索曲目」入口（我的曲库为空时不显示搜索入口）；我的曲库列表**始终**保留「扫码登录网页端」项（空库也显示，`action='web-login'` → `/pages/login/index?purpose=web&from=songs`）。推荐 = 内置 4 首 + 在线已发布曲目（先展示本地目录缓存 `piano.catalog.v1`，再 `fetchCatalog()` + `fetchPlayCounts()` 同步，失败保留缓存并显示状态行）；我的曲库 = 登录后拉取设备名下上传曲目（待审核/已发布/未通过，未发布不可练习）+ 本地自定义；在线曲目首次选中才 `fetchSongDetail()` 拉完整曲谱写入 `piano.songCache.v3`（LRU 30 首）；卡片顶部 `statusText` 显示同步/加载/失败提示。推荐页 tag 显示难度标签。
- `pages/search/index`：搜索页。长按说话（`Enter`/`GlobalHook` 按住 ≥350ms 进入 `hold`）或语音/触控唤醒 `onVoiceWakeup` 开始 `SpeechRecognition`，`interimResults=true` 实时显示文字；最终结果本地过滤 + 并发 `GET /catalog/search` 合并在线结果；首行固定「语音搜索/再说一次」；在线结果首次确认时按需拉取完整曲谱。AIUI 没有全局长按对话开关；眼镜系统自带长按唤起乐奇助手属于系统能力。
- `pages/settings/index`：5 项：背景音乐开关（`piano.bgm.v1`）、音符下落速度（`piano.noteSpeed.v1`，循环切换 自适应/慢/标准/快，默认自适应）、弹奏校准、扫码登录网页端（`purpose=web&from=settings`）、关于。
- `pages/practice/index`：练习主页（瀑布流音符块 + 模拟琴键 + 严格顺序跟随 + 对错反馈）。参数 `songId`、`mode=practice|challenge`。**进入后默认停止（待开始），必须在本页重新按确认键/点按「开始挑战/开始练习」才启动**：`onKeyDown` 记录本页真实按下的 Enter，`onKeyUp` 忽略无本页 keydown 且处于入口保护期（`_inputGuardUntil` 600ms/onShow 300ms）的泄漏 Enter 抬起，防止从模式弹窗/校准页返回时自动开始；戒指 Tap 同样受入口保护。练习无倒计时；挑战有按曲目节拍的倒计时与节拍器；挑战待机有「开始挑战 / 弹奏校准」。挑战待机/请求权限/倒计时阶段给第一个音对应琴键加呼吸提醒特效（白键压黑呼吸+亮框+音名，黑键点亮呼吸+亮框，顶部倒三角，8fps 低频重绘琴键画布 `_hintTimer`，进入 listening/finished/隐藏/卸载即停止）。性能参数：`HOP_MS=40`、`FRAME_MS=40`（25fps），`createLayout` 预计算每个音符几何/高度/圆角避免逐帧分配，统计日志 3 秒一条、音高日志 1.5 秒一条。
- `pages/calibrate/index`：慢速 9 音音阶校准（设置页与挑战页进入），结果写 `piano.calibration.v1`。
- `pages/login/index`：扫码登录页。设备凭证存 `piano.deviceId.v1` + `piano.device.v1`（`deviceId/deviceToken/userCode/role/deviceCode`）。`?need=mine&from=home` 先显示引导态（文字 + 屏显 `www.commonmind.wang/piano-api/login` + 语音「查看我的曲库需要扫码登录，单击确认后开始扫码。」），按确认键/点按才开摄像头；扫码成功约 700ms 自动进我的曲库（失败留引导态并显示错误）。`?purpose=web` 为网页端扫码登录模式（`showWebGuide`，成功后自动返回上一页）。已登录且 `need=mine&from=home` 时直接进曲库。登录态时长：眼镜端设备凭证无过期时间，长期有效（清除应用数据/卸载或服务端删用户才失效）；网页端 Cookie `piano_session` 30 天；二维码票据 10 分钟。
- `data/note-speed.js`：音符下落速度设置。键 `piano.noteSpeed.v1`，模式 `auto|slow|standard|fast`（默认 `auto`：自适应）；手动固定 `slow=10 / standard=15 / fast=24 px/拍`；自适应取较短时值 20 分位，按 `beatPx = clamp(ceil((minHeight+gap)/shortDur), 15, 36)` 计算（`minHeight = max(4, 音符宽×0.5)`），练习页布局同时保证每个音符实际高度 `>= 其宽度一半`。相关文件：`data/note-speed.js`、`pages/settings/index.ink`、`pages/practice/index.ink`（`createLayout(song, speedMode)` 存 `layout.beatPx/visibleAheadBeats`，onShow 检测设置变化重建布局；待弹音符用 `rgba(64,255,94,0.35)` 填充+`0.85` 描边，当前音 `0.85` 填充，消耗中 `0.55`）。
- 推荐排序：调用次数为**服务端全局统计**（所有用户总和）——练习页 `onLoad` 调 `reportSongPlay(id)` POST `/piano-api/plays`；服务端累加到 `data/library.json` 的 `plays`（`library.recordPlay`，内置 4 首与已存在曲目均可计数，同设备/IP 1.5 秒防抖；删自传曲目清理次数）。`difficultyInfo()` 按 BPM、音符密度、音域跨度、时长估算 1–5 级（入门/简单/中等/较难/挑战）；`decorateAndSort(items, playCounts)` 用 `score = ln(2+全局次数)*2.2 + featured*1.2 + (5-difficulty)*0.3` 排序。在线摘要保留 `totalBeats/timeSignature/range` 供未缓存曲目估算难度。
- 工具：`../tools/convert-midi.mjs`（MIDI → 曲谱模块离线转换）、`../tools/poc-offline.mjs`（离线听力 POC），位于仓库根目录 `tools/`，**不进 `.aix` 包**。

后端（`piano-server/`，部署 `https://www.commonmind.wang/piano-api`，systemd `piano-api.service` 127.0.0.1:3100，Nginx 反代）：`server.js`（账号/曲库/调用次数接口与网页）、`midi.js`（SMF 解析）、`library.js`（`data/library.json` + `data/songs/<id>.json`，状态 pending/published/rejected + featured）。公开接口 `GET /catalog`、`GET /catalog/search?q=`、`GET /songs/:id`（仅已发布）、`GET/POST /plays`；我的曲库 `GET/POST /my/songs`、`DELETE /my/songs/:id`（同时支持眼镜设备请求头与网页端会话 Cookie，网页 postJson 带 `credentials: 'same-origin'`）；管理员 `GET /admin/songs`、`POST /admin/songs/:id/review`（approve/reject/feature/unfeature）；网页 `/piano-api/login`、`/piano-api/space` 支持扫码登录、上传 MIDI（≤350KB）、管理我的曲目与审核面板。服务器 Node：`/usr/local/lighthouse/softwares/nodejs/node-v22.12.0-linux-x64/bin/node`（不在默认 PATH），部署通过 SSH 管理。

## 眼镜端交互规范（硬性）

- 所有可操作项都必须是「焦点列表」里的一项，禁止底部游离按钮。`onKeyDown` 处理 `ArrowUp/ArrowDown`（移动焦点）与 `Enter`（确认）并 `preventDefault()`；`onKeyUp` 对同批按键再拦截一次。戒指 `Swipe` 左右移动、`Tap` 确认，仅 `keyup` 处理一次 + 150ms 防抖。主路径为「镜腿滑动 + 轻拍」。
- 页面布局：300–320px 居中窄卡片，一屏 3–5 行，其余滑动/翻动，底部只放一行提示小字。
- 显示：单绿色 480×352、`#40ff5e`、黑底、无第二色相；文字 ≥11px；不依赖模糊阴影；错误态也用绿色表达。
- `.ink` 内不要写包含引号字符的正则字符类（会破坏块扫描报 `AIX015`）；用 `export default` 注册，禁止 `Page()/App()/Widget()`。
- 工具链绕行：眼镜 adb 的 `push/pull/logcat/screencap` 常返回 `error: closed`，`aix install` 可能失败；改用 `aix pack` + `adb shell -T "base64 -d > ..."` 上传 `package.aix`/`agent.json` 到 `/sdcard/aiui/package/.staging/adb/`，再 `content call --uri content://com.rokid.aiui.develop --method prepare|apply`。`aix launch-page` 后需用户从主页面手动打开应用。

## 练习 / 挑战 / 校准要点

- 练习：确认键开始后立即听音，状态「练习中」；严格顺序跟随，弹对才推进，错音只计数不跳格；`↓` 跳过当前音；不做最短时值锁定，弹对后按 `durBeats × (60000/bpm) × 0.85` 播消耗动画，可快可慢。同音快速连弹按能量突增（`rms > prevRms×1.55` 且 `> 上次起音能量×0.35`、间隔 ≥90ms）判定重新起音。相邻音补救 `lookahead=1`（最多向前补 1 格，漏弹记跳过）；随机错音不推进。
- 挑战：待机页 `↑↓` 在「开始挑战 / 弹奏校准」间切换；倒计时 3 拍同时预滚动（`scrollBeat` -3→0），GO 即第一拍、第一音压线（`CHALLENGE_LEAD_BEATS=0`）；节拍器与判定共用 `_startedAt`，音效 880Hz 提示音 + 2500/3000Hz 节拍器（音频时钟排程）；判定 `adjusted = onsetTime - calibration.latencyMs`，阈值 `nice 80ms / good 160ms / delay 300ms`，超时 `flushChallengeMisses` 记 miss；可向后找 2 个音；关闭琴键反馈，只保留 Canvas 评价动效与结算面板（`RESULT_ANIM_MS=1300`，评级 S/A/B/C/D 按 nice 1 / good 0.7 / delay 0.35 加权）。
- 校准：3-2-1 倒计时 → 60 BPM 2 拍引入 → 慢弹 `C4 D4 E4 F4 G4 F4 E4 D4 C4`；至少 4 个有效音、过滤 >200ms 离群后至少 3 个；中位数写入 `piano.calibration.v1`（±500ms 截断），挑战 `onLoad/onShow/startCapture` 读取生效。校准旧版本值不准确，需重新校准。
- 识别失败/权限被拒/设备不支持要如实显示状态，不要假设正在采集；只承诺单音旋律，不声称和弦/多声部。
- 权限：`RECORD_AUDIO`、`CAMERA`、`INTERNET`；麦克风固定 `omnidirectional`；采集必须由用户按键/点按启动；hide/unload 停止定时器、麦克风与 AudioContext。

## 性能与体积约束（Glasses 1）

- 包体目标 < 250KB 压缩；当前约 190–200KB（视频约 133KB 占大头）。不打包 `tools/`、调试页 POC（已移除）与大图片/字体。
- 运行时原则：首页不跑 Canvas/WebAudio 排程；练习页 25fps + 预计算几何 + 日志节流；音频与画面优先交给视频文件内嵌音轨保证同步。
- 若真机仍卡：视频降到 10fps 或 360×264（或改静态虚化图 + 轻量动效）；练习页可再降帧率至 20fps 或降低音高检测频率需复测识别准确率。

## 已知未验证 / 待办

- 真机回归：首页内嵌音频进页是否立即有声且不卡、首页卡片虚化/悬浮观感与 `onHide` 暂停是否生效、`↑↓` 是否被宿主默认滚动抢占、搜索页长按说话实时文字与触控唤醒、我的曲库扫码自动进入与保持登录、我的曲库/设置「扫码登录网页端」→ 扫码后网页端进入我的空间并自动返回、推荐列表全局次数排序与难度标签、挑战/校准手感与日志。
- 待实现：练习模式分段循环/重来；演奏历史与成绩 `piano.history.v1`；服务端 `/piano-api/debug` 旧路由与 `debug-events.jsonl` 待清理；内置曲库扩充（伦敦桥、划船歌、摇篮曲、铃儿响叮当、平安夜、送别等）。
