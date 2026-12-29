# AgentDeck 变更记录

> 合并了原 `CODE_REVIEW_ISSUES.md`、`NEXT_PLAN_V1_2.md` 与 `ROADMAP.md` 的核心里程碑与已完成事项，仅保留当前有效结论与技术要点。

---

## v1.4.1（2026-12-29）— 新增 iOS 15+ 现代客户端（`ios-modern/`）与单句 `inject: false` 草稿模式

### Windows 桌面端（`desktop-ime/`）
- **单句注入覆盖（`AUDIO_START.inject` / `audio_start.inject`）**：新增可选字段 `inject: Option<bool>`（默认 `None`，100% 向后兼容）；显式传入 `false` 时，该句正常执行 VAD、ASR、术语修正与历史记录并回传 `RESULT`（`injected: false`），跳过本次 PC 自动上屏且不改变全局 `auto_inject` 开关。
- **验证**：`cargo clippy --offline --all-targets -- -D warnings` 零警告；`cargo test --offline -- --test-threads=1` 全绿（`232` lib + `7` `gateway_e2e` + `5` `inject_e2e` + `31` `protocol_e2e`，另 2 个交互剪贴板测试 ignored）。

### iOS 15+ 现代客户端（`ios-modern/`，真机已验收）
- **纯原生零依赖架构**：Swift 5.9 + SwiftUI + UIKit 桥接 + `AVAudioEngine` + `URLSessionWebSocketTask` + `Vision` + `PhotosUI` + `Speech`，最低支持 iOS 15.0，通过 `XcodeGen`（`project.yml`）在 GitHub Actions `macos-latest` 动态生成工程并产出无签名 `.ipa`（无受限 Entitlements，支持 TrollStore 直接安装）。
- **Kumone 视觉系统与性能收敛**：移植强调红 `#EC4949`、自适应浅/深色多层环境渐变与录音底部呼吸红光、4 档玻璃材质（Swift 6.2+ / iOS 26 自动升级 `.glassEffect`，iOS 15–18 回退原生 `Material` + 细描边）；真毛玻璃严格收敛为顶层 4 处，内层小按键/符号格/短语卡全部改为零模糊 `adKeySurface` / `adChipSurface`；拆出独立 `AudioMeterStore` 隔离 25–30 Hz 声波/遥测刷新；常驻 `ZStack` 保留三个面板的 `UIScrollView` 实例与滚动位置。
- **双模语音识别与二合一悬浮胶囊**：支持 `PC 本地 ASR` 与 `iOS SFSpeechRecognizer`（离线优先、不支持自动回退在线、iOS 16+ 自动标点、可扩展开发术语词表）一键切换；支持「识别结果先入输入框（草稿审改）」与「极速直发」双模式；底部仿 `PlayerBar` 悬浮胶囊采用 `UITextView` 光标感知多行输入（修复高度测量死循环），空且未聚焦态合并宽大按住说话热区并配备独立键盘按钮；录音浮动卡改用 `.overlay`（零布局跳变）+ `.global` 坐标系手势（`28pt` 死区、`1.2×` 主轴锁、`-95pt` 上滑取消与 `-65pt` 滞回、`+80pt` 右滑锁定）；统一非线性 RMS 映射驱动 `28` 柱动态声波。
- **操控板、扩展工具与调试台**：
  - 可拖拽毛玻璃药丸标签栏切换 **编辑台**（3×2 标点/方向连发、退格、渐变红回车、高频符号横向货架、拍照/相册、离线 Vision OCR、发剪贴板、撤销）、**符号板**（智能递增序号 `1.→2.→3.` 含一键 `↺ 重置` 按钮与原生 `.contextMenu`、成对括号/引号可选自动居中、中文标点、编程符号）与 **短语板**（快捷键横向货架 + 自定义 2 列网格）。
  - 可调节震动系统 `ADHapticManager`（`轻柔 / 清脆 / 标准 / 强劲` 4 档风格 + `20%–100%` 强度滑块 + 点击试震）。
  - 注册 `agentdeck-ios://` URL Scheme（`send-clipboard` / `ocr` / `record` / `text`）。
  - 内置开发者调试模式：500 条日志控制台、9 项手动协议探针（含 `inject: false` 与 iOS 语音测试）、实时遥测条、崩溃日志落盘。
  - 灵动岛风格高对比度悬浮 Toast，精简 PC 冗长诊断文案（完整原始诊断保留于历史与日志）。
- **云端 CI 自动递增版本号与协作规范**：
  - 升级 `.github/workflows/ios-modern-ipa.yml`：自动从 `project.yml`（基准 `1.4.0`）提取 `MAJOR.MINOR`，生成 `MARKETING_VERSION=${MAJOR}.${MINOR}.${GITHUB_RUN_NUMBER}` 与 `CURRENT_PROJECT_VERSION=${GITHUB_RUN_NUMBER}`，校验 `.app/Info.plist` 并输出 `AgentDeckModern-v${MARKETING_VERSION}-unsigned.ipa`；「设置 → 关于」与 `hello.client_version` 动态读取 Bundle 版本。
  - 新增 `AGENTS.md` 固化版本自动递增、iOS 15 兼容与目录整洁规范；全面同步更新 `README.md`、`ios-modern/README.md`、`docs/DESKTOP_CLIENT_OVERVIEW.md` 与 `docs/CHANGELOG.md`。
- **代码体检加固**：改用 `.ephemeral` 无缓存 `URLSessionConfiguration`、补齐 `AVAudioEngine.reset()` 与回调 `autoreleasepool`、锁保护 `AppleSpeechEngine` 音频线程请求读取、断线自动复位 `.processing`、发送前 `8 KiB` 长度保护、清除全部 `ScrollView` 内竞争性 `LongPressGesture`。

---

## v1.4.0（2026-12-29）— 多设备 HTTP/WS 网关、系统设置与开机自启、智能传图与 iOS 6 经典增强

### Windows 桌面端（`desktop-ime/`）与安装器
- **多设备通用接入底座（`voice-device-v2.1`）**：
  - `HELLO` / `HELLO_ACK` 增加 `device_type`、`client_version`、`capabilities`、`token`、`proto_minor: 1`、`ws_port`、`auth_required` 与初始状态摘要；`DeviceSession` 记录 `device_type` / `capabilities` / `transport`。
  - 新增 4 类协议帧：`0x0A AUDIO_CANCEL`（≤ `256 B`，复位缓冲不误报 `RESULT`）、`0x0B TEXT_ACTION`（≤ `8 KiB`，绕过 ASR 安全直输）、`0x0C SERVER_STATE`（仅推给声明 `"state_sync"` 的客户端）、`0x0D CONTROL`（≤ `512 B`，远程切换 `auto_inject` / `auto_enter` 或 `get_state` 并持久化）。
  - `0x09 KEY_ACTION` 白名单新增 `undo`（`Ctrl+Z`）、`space`、`tab`、`esc`、`delete`、`up`、`down`、`left`、`right`（维持 `repeat` `1..=10` 与失败逆序释放修饰键）。
- **异构硬件音频适配（`audio.rs`）**：补全 `8000..=48000 Hz` / `1..=2 ch` 到 `16 kHz / 16-bit / mono` 的下混与抗混叠重采样（`to_mono_16k`）；零依赖纯 Rust 实现 4-bit `IMA-ADPCM` 编解码（支持连续流与 4B 分帧头模式）。
- **零依赖 HTTP/1.1 + WebSocket 通用接入网关（新增 `src/gateway.rs`）**：纯 `std::net` + 内置 SHA-1/Base64，默认监听 `7802`（`gateway_enabled` / `gateway_port`）并支持可选 `auth_token` 与局域网 CORS；提供 `GET /api/v1/health`、`GET /api/v1/status`、`POST /api/v1/text`、`POST /api/v1/key`、`POST /api/v1/control`、`POST /api/v1/audio`、`POST /api/v1/image` 及 `GET /ws`。UDP 发现同步返回 `gateway_port`、`auth_required` 与 `capabilities`。
- **新增第 4 个 Tab「系统设置」与按用户开机自启（新增 `src/win/autostart.rs`）**：通过 `advapi32.dll` 读写 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\AgentDeckIME`（`"<exe>" --minimized`，默认关闭，无需管理员权限），支持 `--minimized` 静默到托盘启动；安装器 `scripts/installer/AgentDeckSetup.cs` 在 `--uninstall` 时自动清理残留注册表项。
- **智能图片接收与光标粘贴（新增 `src/win/image.rs`）**：新增 TCP `0x0E IMAGE_ACTION`（专属上限 `12 MiB`）与 HTTP `POST /api/v1/image`，动态加载 `gdiplus.dll` 解码 JPEG/PNG/BMP 为 24-bit BGR bottom-up `CF_DIB` 写入剪贴板（不还原旧剪贴板）；结合 5 重安全守卫与 `GetGUIThreadInfo` + COM `IUIAutomation` 智能检测输入区自动 `Ctrl+V`，无光标时保留剪贴板并在迷你窗提示 `3.5s`（隐藏时改用托盘 `NIF_INFO` 气泡）。
- **主窗口 UI 修复**：采样 `uxtheme.dll` `TABP_BODY` 底色消除纯白矩形底块；修正两处 `ListView` 多余横向滚动条；完善「模型管理」4 行状态摘要与「参数微调」单行复选框/标签/底部留白；修复 Tab 4 `BS_GROUPBOX` 切换残影（`groupbox_wndproc` + `RedrawWindow`）并将 `BASE_H_TAB` 微调为 `554` 保证底部按钮留白。
- **验证与打包**：零新增 Cargo 依赖，`cargo clippy --offline --all-targets -- -D warnings` 零警告；`gateway_e2e`（7/7）、`inject_e2e`（5/5）、`protocol_e2e`（31/31）、库单元测试（230/230，另 2 个交互剪贴板测试 ignored）验证通过；产出 `AgentDeck.exe`（`1,170,944 B`）与 `AgentDeck-Setup.exe`（`1,214,976 B`）。

### iOS 6 客户端（`ios6-app/`）
- 在原有四套异构皮肤（经典拟物 / 工业随身听 / 赛博战术台 / 极光光球）、上滑取消 HUD 与震动/合成音效基础上，新增第 5 套皮肤 **「经典增强」（`classic_plus`）**，提供 3×2 方向/功能键、`undo` 撤销键、拍照/选图传电脑（`0x0E IMAGE_ACTION`）与紧凑 PTT 按钮。

### 文档
- 更新 `docs/PROTOCOL.md`、`docs/DESKTOP_CLIENT_OVERVIEW.md`、`README.md` 与 `docs/CHANGELOG.md`；新增面向外部 AI Agent 的自包含接入指南 `docs/AGENT_CLIENT_INTEGRATION.md`。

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
