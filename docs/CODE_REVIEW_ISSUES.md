# AgentDeck 代码审查问题清单与当前状态记录

> 记录时间：2026-12-24（基于 `master` @ `6b0b92e`）
> 当前结论：**APP 当前可用度非常低**，桌面端与 iOS 端均存在多处崩溃、数据竞争、功能失效与打包阻断缺陷，需先完成 P0/P1 修复后再做真机联调验收。
>
> 自动化基线：`cargo clippy --offline --all-targets` 零警告；`cargo test --offline` 137 单测 + 11 集成测试通过（2 个 live 模型测试 ignored）；`go vet` / `go test` 通过。
>
> **修复状态（2026-12-24）**：v1 代码项已按本清单实施。桌面端 `cargo test --offline`
> 与严格 clippy 通过；iOS App/Tweak 已用 WSL + Theos 6.1 SDK 完成 Debug/Release
> 编译与打包，`scripts/verify-step1.sh` 全部静态门槛通过。`[x]` 表示代码修复完成且
> 本机可行验证通过，**不表示真机运行验收通过**：AudioQueue、麦克风、真实剪贴板格式、
> SpringBoard 按键、断网/音频中断仍需按 `MANUAL-TEST.md` 在真实桌面和手机上确认。
> 遗留 PoC 已移到 `legacy/` 并停止维护，不再修复其自身缺陷。

---

## 一、专项根因：历史记录 `ListView`（`MON_HISTORY`）主体不绘制

关联提交：`56e9be2`（遗留未修，`MOD_LIST` 同样受影响）

- [x] **Z 序反转**：`desktop-ime/src/ui/main_window.rs:753-802` 先创建 `TABS`，后创建 `MON_HISTORY`/`MOD_LIST`（同为 `ui.hwnd` 兄弟窗口），Win32 默认新子窗口在底层，导致 `TABS` 压在 `MON_HISTORY` 上方。
- [x] **缺裁剪样式**：主窗口 `create()`（`main_window.rs:176-184`）缺 `WS_CLIPCHILDREN`，`create_child()`（`main_window.rs:724-738`）缺 `WS_CLIPSIBLINGS`；`WM_ERASEBKGND` 无差别擦背景，`comctl32 v6` 的 `SysTabControl32` 覆盖了 `MON_HISTORY`。
- [x] **绘制时序放大症状**：`size_history_columns()`（`main_window.rs:537-540`）调用同步 `UpdateWindow(list)` 先画完，随后排队的 `TABS` `WM_PAINT` 直接将其盖住。
- [x] **漏初始化类**：`init_common_controls()`（`main_window.rs:124-132`）漏了 `ICC_TAB_CLASSES`。

修复方向：主窗口加 `WS_CLIPCHILDREN`、子控件加 `WS_CLIPSIBLINGS`、`build_controls()` 末尾把 `TABS` 置 `HWND_BOTTOM`、补 `ICC_TAB_CLASSES`、移除 `UpdateWindow(list)`。

---

## 二、v1 正式代码 & 活跃脚本问题清单

### Critical（阻断构建 / 崩溃 / 内存破坏 / 误卸包）

- [x] **C1 共享 `TcpStream` 无写锁 + 并发注入竞态**：`desktop-ime/src/net.rs:254-312`、`desktop-ime/src/pipeline.rs:106-113` —— `PONG`/`HELLO_ACK` 与 `agentdeck-asr` 线程的 `RESULT` 并发 `write_all` 会交错帧字节；并发录音会同时跑多个 `inject::deliver` 互踩剪贴板。
- [x] **C2 `AUDIO_PCM` 缓冲无上限（OOM / DoS）**：`desktop-ime/src/net.rs:277-281` —— 异常/恶意连接可持续追加导致内存耗尽（release `panic = "abort"`）。
- [x] **C3 `MicCapture` 栈上 `WAVEHDR` 传入 `waveInPrepareHeader` 后被 move**：`desktop-ime/src/win/mic.rs:84-103` —— 违反 Win32 固定地址要求（悬垂指针 / UB）。
- [x] **C4 `MicCapture` 工作线程 detach 导致 UAF 与数据竞争**：`desktop-ime/src/win/mic.rs:148-251` —— `end()` 仅 `sleep(40ms)`、`Drop` 直接 unprepare/释放。
- [x] **C5 `deb_pack.sh` 单引号语法错误 + ESC 控制字节**：`ios6-app/scripts/deb_pack.sh:24-53`、`ios6-tweak/scripts/deb_pack.sh:24-53` —— 注释 `device's` 提前闭合单引号，`bash -n` 直接报错，第 33–34 行含 `0x1b` 字节，`make package` 阻断。
- [x] **C6 `ADRecorder` 异步传递裸 `AudioQueueBufferRef`（UAF）**：`ios6-app/src/ADRecorder.m:27-36,140-186` —— 快速停→启录音时旧回调通过 `_recording` 检查，访问已释放 buffer 并入队新队列。
- [x] **C7 `ADNetClient` 缺失 `SIGPIPE` 抑制**：`ios6-app/src/ADNetClient.m:164-266`（及 `main.m`）—— PC 重启/断连时写入触发 `SIGPIPE` 直接杀掉 App。
- [x] **C8 `ADNetClient.reconnectNow` 跨线程直接 `close(_sock)` / 清空 `_rx`**：`ios6-app/src/ADNetClient.m:108-120,319-353` —— fd 复用竞态 + `replaceBytesInRange:` 抛 `NSRangeException` 崩溃。
- [x] **C9 `ADTrace` 栈缓冲区溢出**：`ios6-app/src/ADRootViewController.m:27-35` —— `vsnprintf` 返回值未钳位，日志 >510 B 时越界写 `'\n'`。
- [x] **C10 `deploy-step1.sh` 误卸载活跃 v1 Tweak**：`scripts/deploy-step1.sh:27` —— `dpkg -r com.he2000.agentdeck.tweak` 会把当前 v1 Tweak 删掉。

### High（严重功能缺陷 / 安全红线 / 竞态 / UI 冻结）

#### `desktop-ime` 核心与构建
- [x] 重复 `device_id` 重连未踢旧连接，旧连接断开误删新槽：`desktop-ime/src/net.rs:214-322`、`state.rs:189-212`。
- [x] 同 IP 匿名/v1 客户端 ID 碰撞（`anon_id(ip, 0)`）：`desktop-ime/src/net.rs:190-227`。
- [x] 监听 `0.0.0.0` 无连接数/并发 ASR 线程上限：`desktop-ime/src/net.rs:150-312`。
- [x] `EngineManager::start()` TOCTOU 竞态（可能双起孤儿 `whisper-server` 占双倍显存）：`desktop-ime/src/engine.rs:170-234`。
- [x] `correct.rs` 大写规则恒不匹配 + Unicode 长度变化退化/切片 panic：`desktop-ime/src/correct.rs:67-132`。
- [x] `build.rs` 未剥离 Windows `\\?\` 前缀，`rc.exe` 可能嵌入 manifest 失败且仅发 warning：`desktop-ime/build.rs:34-41`。

#### `desktop-ime` Win32 与 UI
- [x] `WM_DESTROY` 释放 `Ui` 后未清 `GWLP_USERDATA` 和 `state.hwnd`（UAF）：`desktop-ime/src/ui/main_window.rs:384-392`。
- [x] 历史 `ListView` 主体不绘制（见第一节）。
- [x] `MicCapture` 清零 `dwFlags = 0` 抹掉 `WHDR_PREPARED`：`desktop-ime/src/win/mic.rs:120,193`。
- [x] `play_pcm()` 用了 `CALLBACK_NULL` 而非 `CALLBACK_EVENT`，每次完整超时卡顿：`desktop-ime/src/win/mic.rs:274-314`。
- [x] `inject::deliver_with()` 破坏 `NonText` 剪贴板，漏检 `CF_HDROP`/`CF_DIB`/`CF_DIBV5`，打开失败误覆写并谎报已还原：`desktop-ime/src/win/inject.rs:248-259,424-452`。
- [x] `write_text()` 错误路径泄漏 `GlobalAlloc`（`HGLOBAL`）：`desktop-ime/src/win/inject.rs:293-309`。
- [x] 鼠标滑过托盘图标即弹出主窗口抢焦点：`desktop-ime/src/ui/main_window.rs:285-292`。
- [x] UI 线程同步阻塞（每 700ms `nvidia-smi`、`import_model`、`export_samples`、`engine::stop`、`lan_address`）：`desktop-ime/src/ui/main_window.rs:976,986,1154,1267,1393,1572`。
- [x] `wndproc` 未拦截跨 `extern "system"` panic（debug 下 UB）：`desktop-ime/src/ui/main_window.rs:204-396`。

#### iOS 6 v1 App & Tweak
- [x] `Tweak.xm` 的 `gSuppressQuitOnce` 置位时机错误、永不自动清理、`ADQuitTopApplication` 未查 `ADKilled()`：`ios6-tweak/Tweak.xm:188-245`。
- [x] `Tweak.xm`「仅触屏」模式仍拦截 Siri/VoiceControl，`killed` 后仍读 plist 并无条件发通知：`ios6-tweak/Tweak.xm:167-263`。
- [x] `ADLoadPrefs()` 丢弃 `deviceId`，每次重连随机重生成并误发 `settings.changed`：`ios6-app/src/ADSettings.m:46-72`、`ADNetClient.m:297-307`。
- [x] `_closeSocket` 不清 `_tx`，重连后 `HELLO` 排在旧音频后；录音中断线重连发无头 PCM：`ios6-app/src/ADNetClient.m:241-248,421-424`。
- [x] `host`/`port`/`deviceName` 非原子跨线程读写 & `start` 并发双线程竞态：`ios6-app/src/ADNetClient.h:26-28`、`ADNetClient.m:84-95`。
- [x] `agentdeck://` 调试深链（`rec`/`nohaptic`/`mode*`/`capture`）在正式包无鉴权暴露：`ios6-app/src/ADAppDelegate.m:45-89`。
- [x] 缺少音频中断/路由变化处理，且录满 60s 自动停止时不发 `AUDIO_STOP`：`ios6-app/src/ADRecorder.m:67-173`、`ADRootViewController.m:599-609`。

#### 活跃脚本
- [x] `send-wav.ps1` `HELLO` 帧长按 UTF-16 字符数而非 UTF-8 字节数计算：`scripts/send-wav.ps1:98`。
- [x] `deploy-hot.sh` 的 `scp` 缺 `-O` 且 SSH 参数缺 legacy `KexAlgorithms`：`scripts/deploy-hot.sh:23-27`。
- [x] `deploy-step1.sh` 未建 `.evidence/step1` 目录即重定向：`scripts/deploy-step1.sh:23-78`。

### Medium（主要边界缺陷 / 协议偏差 / 体验）

- [x] **音频预处理**：`pad_frames` 立体声漏乘声道数；整段含静音求 RMS 且 `voice_frames` 计入中间静音；`wav_info` 缺 `audio_format == 1` 与 `size >= 16` 校验（`desktop-ime/src/audio.rs`）。
- [x] **引擎与配置**：`kill_strays_on_port` 子串匹配端口易误伤；`stop()` 持锁阻塞；`Config` 的 `NaN` 穿透 `clamp` 且保存非原子；`autostart_engine` 忽略 `cfg.asr.model`（`engine.rs`、`config.rs`、`main.rs`）。
- [x] **网络与协议**：`lan_candidates()` 溢出重试后仍遍历 + 对齐 UB + `ipv4_of` 缺长度校验；首帧 3s / 空闲 120s 超时可被慢速逐字节绕过；`AudioServer::stop()` 未 join；多处 `voice-device-v2` 细节偏差（升级 `HELLO` 重置录音态、空 `STOP` 误计次、空文本缺 `err`、`HELLO` 帧未限 4 KiB）；`Store::time_label()` 显示 UTC。
- [x] **Win32 注入与 UI**：`read_text()` 未按 `GlobalSize` 限长；`press_chord()` 部分失败会卡死 Ctrl/Shift；前台窗口 3 次采样 TOCTOU 且漏过自有 `#32770` 弹窗；`restore()` 未检剪贴板序列号；**托盘「自动上屏」关闭时被置灰 `MF_GRAYED` 无法点开**（`tray.rs:58`）；`insert_row()` 漏 `LVIF_PARAM`；预设下拉重复追加且 `PAR_PRESET` 未滤 `CBN_SELCHANGE`；`WM_DPICHANGED` 忽略建议矩形、`layout_params` 在 144 DPI 下可能重叠；`WM_NOTIFY` 未检 `idFrom` 且未同步 `MON_TEXT`；`play_pcm()` 除零 panic / `WAVERR_STILLPLAYING`。
- [x] **iOS 6 v1**：`ADRecorder` 失败分支泄漏 `AudioQueueRef`、`ADInputCallback` 缺 `@autoreleasepool`；`onPlay:` 未切换/激活 `AVAudioSession`；设置页「重新连接」在地址未变时无效；`ADNetClient` 未处理 `EINTR` / 服务端 `PING` / 迟到 `RESULT` 且 `EAGAIN`/`POLLHUP` 伪刷新 `lastRx`；正式包启动 2s 自动截图且日志无轮转；`Tweak.xm` 缺锁屏/来电兜底；`handlePTTStop` 丢弃模式切换后的 `ptt.stop`。
- [x] **脚本**：硬编码 `alpine` 与禁用 SSH 主机校验；`deploy-hot.sh` 用 `open` 而非 `uiopen` 且缓存目录大小写不一致；`verify-step1.sh` 的 `trap` `$WORK` 未加引号且规则漂移；`send-wav.ps1` 缺帧长上限/类型过滤/`finally` 关闭；`verify-inject.ps1` 写 `%TEMP%`、参数未引号、Win11 Notepad 控件查找失败。

### Low（摘要）

- `asr.rs` 固定 boundary、8 MiB 截断误导报错；`import_model` 非原子拷贝与路径未 canonicalize；`run_wav_file` 无大小上限；`build.rs` 选中最旧 SDK；`EngineState::log_tail` 死代码；`main.rs` 单实例句柄未关闭；单测在 `%TEMP%` 使用固定文件名；`config.rs` 硬编码 `E:\LlamaModels`。
- `WM_DESTROY` 未 `DeleteObject(ui.font)`；`Tray::popup_menu` 缺 `WM_NULL`；`dialog.rs` 仅 1024 UTF-16；`apply_params()` 无法清空规则；`refresh_history()` 缺 `WM_SETREDRAW`。
- iOS：`ADTrace` 误用 `%@`；`ADSanitizeDeviceName` 按 UTF-16 而非 UTF-8 128 B 截断；`ADSettingsViewController` 退出覆盖外部修改及字符串 `==`；`ADKeyKeepLastRecording` 未接逻辑；`prerm` 未区分升级/卸载；`Info.plist` 漏小图标。

---

## 三、遗留 PoC 共存冲突与主要缺陷

| 冲突项 | 说明 |
| --- | --- |
| OFF 开关文件 | PoC 与 v1 共用 `/var/mobile/agentdeck_tweak.off` |
| SpringBoard Hook | 无 `Conflicts:` 声明，可同时安装并叠加双层 `MSHookMessageEx` |
| 端口 | `desktop-asr` 与 `desktop-ime` 均默认监听 `7801` |
| 脚本 | `scripts/deploy-step1.sh:27` 直接 `dpkg -r` v1 Tweak |

PoC 自身重点缺陷：`ios6-poc-app/src/ADRootViewController.m:27` 栈缓冲溢出；`ios6-poc-tweak/probe/Probe.m:81-90` `objc_getClassList` 堆越界读；`desktop-asr/tcp.go` 无写锁并发写 & 无上限 PCM；`desktop-asr/manager.go:208` 硬编码 `"auto"` 忽略语言选择 + `Wait()` 竞态；`desktop-asr/web.go:157-177` start/stop/restart 未限 `POST` 且无 CSRF 校验。

---

## 四、建议修复顺序

1. **P0（先让两端能安全构建、不崩、不误删）**：`deb_pack.sh` 引号、`deploy-step1.sh` 隔离/删除、`ListView` Z 序与裁剪、托盘 `MF_GRAYED` 与滑过弹窗、`MicCapture`（C3/C4/H3/H4）、`net.rs` 写锁与 PCM 上限、`ADNetClient`（`SIGPIPE`/`reconnectNow`/`_tx` 清空/`deviceId`）、`ADRecorder` UAF 与 60s `AUDIO_STOP`、`ADTrace` 钳位。
2. **P1（稳定性与体验）**：`inject.rs` `NonText`/泄漏/TOCTOU、`EngineManager::start()` 竞态、UI 线程阻塞、`correct.rs` 大写规则、`Tweak.xm` `gSuppressQuitOnce`/仅触屏/锁屏兜底、`send-wav.ps1` 与 `deploy-hot.sh`。
3. **P2（治理与文档）**：隔离/归档遗留 PoC、补齐 `protocol_e2e` 边界测试、更新根 `README.md` 与 `MANUAL-TEST.md`。
