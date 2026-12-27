# AgentDeck 变更记录

> 合并了原 `CODE_REVIEW_ISSUES.md`、`NEXT_PLAN_V1_2.md` 与 `ROADMAP.md` 的核心里程碑与已完成事项，仅保留当前有效结论与技术要点。

---

## v1.3（2026-12-28）— 异构多皮肤、上滑取消 HUD、迷你悬浮窗与标点直输

### iOS 6 客户端（`ios6-app/`）
- **异构布局多皮肤系统**：新增 `ADTheme`、`ADThemeManager`、`ADThemedViews` 与 `ADThemeLayoutStyle` 四套真正异构的骨架（经典拟物 `Classic`、工业随身听 `TapeDeck`、赛博战术台 `CyberDeck`、极光光球 `AuroraOrb`），支持立即切换并持久化（兼容 `exit(0)`）。
- **按键主次层级重塑**：突出 `⌫ 退格` / `↵ 回车` 大热区，收缩 `，` / `。` / `↻` 为紧凑辅助微键，全皮肤改用纯 CoreGraphics 矢量居中绘制消除 Heiti SC 偏左下问题；点击顶部连接胶囊全皮肤均可重连。
- **上滑取消引导与动效**：新增 `ADCancelHUDView`（无交互）与 `ADPTTButton` 触控追踪（`dy >= 58pt` 进入取消、`<= 42pt` 退回），提供动态上箭头引导、圆环进度弧、越线弹性放大脉冲红环与取消确认动效，并安全清空 PC 缓冲不误报空音频错误。
- **震动与合成音效**：新增 `ADFeedbackManager`，通过 `dlsym` 调用 `AudioServicesPlaySystemSoundWithVibration` 提供精准短脉冲（含回退），启动时生成 22.05 kHz PCM WAV 提示音（逗号/句号音高区分、录音双脉冲/收尾、越线/取消提示）。
- **2 行可展开最近识别**：折叠态固定 2 行优先展示识别文本，展开态统一弹出 `0.22s` 半透明遮罩浮层（30 条可滚动、点按复制）。
- **设置页全面完善**：顶部每秒刷新的实时连接状态横幅与 `重连` 按钮、布局缩略图+色块皮肤选择器（选中态圆角裁切高亮条）、原生着色 `UISwitch`（暗屏防误触随屏幕常亮联动）、`唤起方式` 副标题、`麦克风增益`/`音频会话模式` `UIActionSheet` 描述式选择器、IPv4/端口校验与自动重连、震动/音效试听、设备标识/诊断信息一键复制与保留 `deviceId` 的恢复默认。
- **iOS 6.1.3 兼容性修复**：全皮肤统一使用 `ADGroupedRowBgView` 与 `willDisplayCell:` 透明底保护，修复非经典皮肤切回经典拟物时分组卡片背景消失与标签白底补丁；补充 `ADSettingsCell` 对称内边距与显式 `titleView` 即时标题变色。

### Windows 桌面端（`desktop-ime/`）
- **停止录音状态收敛修复**：引入 `pending_asr` + RAII `AsrPendingGuard` + `reconcile_phase()`、`50 ms` 电平通知节流合并与异常断线清理，杜绝手机点击停止后桌面端仍滞留「录音中」或悬浮窗不消失。
- **标点直输协议扩展**：`0x09 KEY_ACTION` 新增 `"comma"`（`，`）与 `"period"`（`。`），复用互斥锁、5 重前台安全守卫与 `KEYEVENTF_UNICODE` 零剪贴板直输。
- **常驻置顶迷你悬浮窗**：新增 `src/ui/mini_window.rs`（32-bit ARGB DIB + `UpdateLayeredWindow`，零重型框架、严禁抢焦点），支持胶囊（`148×34` @96DPI）与悬浮球（`44×44` @96DPI）切换、拖动吸附与位置持久化、双击显隐主窗口、右键菜单外部点击自动收起、以及悬浮球极简麦克风图标与高对比外环。
- **主窗口去噪**：精简设备状态行与最近结果行文案，完整诊断收入 Tooltip，优化电平条圆角与配色。

### 文档与打包
- 新增 `docs/DESKTOP_CLIENT_OVERVIEW.md` 及真机实拍拼图 `docs/images/latest-heterogeneous-and-desktop.png`、`docs/images/settings-upgraded.png`。
- Windows 打包生成 `dist/AgentDeck/AgentDeck.exe` 与 `dist/AgentDeck-Setup.exe`；`cargo clippy --offline --all-targets -- -D warnings` 零警告，`cargo test --offline` 全绿（`213` lib + `5` `inject_e2e` + `31` `protocol_e2e`）。

---

## v1.2（2026-12-25）— 双后端 ASR、真机阻断修复与安装器

- **iOS 6 短按 Home 修复**：真机确认 iOS 6.1.3 短按 Home 实际走 `-[SBUIController clickedMenuButton]` 且 `quitTopApplication:` 参数为 `GSEventRef`；`ios6-tweak/Tweak.xm` 增加 `0.75s` 抑制窗口并统一前台校验，App 侧补齐活跃态守卫与退后台自动停录。
- **远程按键与重连上限**：新增 `0x09 KEY_ACTION`（`backspace`/`enter`，退格支持按住连删）；移除「回放录音」；`ADNetClient` 默认连续失败 `10` 次后休眠（`ADNetStateStopped`），并支持仅在 `HELLO_ACK` 后进入已连接态、单句状态机、RTT 测速、LAN UDP 自动发现、`0..+15 dB` 增益与 RMS 电平/削波红闪、Watchdog、暗屏遮罩与 Wi-Fi 可达性感知。
- **Windows 桌面打磨与双后端**：专属多分辨率 `app.ico`、紧凑可折叠历史主窗口、独立安装器 `scripts/package-windows.ps1`；新增可选 `llama-server`（Qwen3-ASR GGUF + 自动配对 `mmproj*.gguf`）后端并保留 `whisper-server` 默认后端。

---

## v1.1（2026-12-25）— 安全守卫、自适应 VAD 与后处理

- **上屏安全与排障**：UIPI 提权窗口跳过、`KEYEVENTF_UNICODE` 零剪贴板回退、单实例二次启动唤起主窗口、`last.wav` 留档与 `1 MiB` 滚动日志。
- **音频与中文体验**：`AdaptiveEnergyVad` + `SmoothedVad`（`prefill=450ms / onset=60ms / hangover=450ms`）、`rules.txt` 热加载黑名单规则、`pinyin.txt` 模糊近音修正、短句去尾标点与应用级输出策略表。
- **穿透式悬浮状态条**：新增 `src/ui/overlay.rs`（启用迷你窗时默认自动抑制避免重叠）。

---

## v1.0（2026-12-24）— 全面代码审查修复与协议对齐

- 修复并归档旧 VoiceMic PoC 至 `legacy/`，发布正式 `desktop-ime`、`ios6-app`、`ios6-tweak` 与 `proto/voice-device-v2.md`。
- **桌面端关键修复**：TCP 写锁与单一 writer 队列、PCM `60 s / 16 MiB` 上限、连接归属校验与并发限流、`EngineManager::start` 去竞态、`MicCapture` 固定地址 `WAVEHDR` 与事件驱动播放、`inject.rs` 全格式剪贴板保护与 `HGLOBAL` 零泄漏、Win32 `ListView` Z 序与 `WS_CLIPCHILDREN`/`WS_CLIPSIBLINGS`、托盘菜单与异步后台探测、Unicode 大小写修正安全与原子 TOML 配置。
- **iOS 6 关键修复**：`deb_pack.sh` 引号修复、`AudioQueue` 回调安全与 60s `AUDIO_STOP`、`SIGPIPE` 抑制与线程安全 `reconnectNow`、`deviceId` 持久化、`Tweak.xm` `killed`/锁屏/通话兜底与仅触屏放行、正式包关闭调试深链、部署脚本防误删活跃 Tweak 与主机密钥校验。
- **验证基准**：`scripts/verify-step1.sh` 静态门槛与自动化测试全通过。
