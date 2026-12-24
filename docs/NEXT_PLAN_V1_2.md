# AgentDeck v1.2 交接开发计划（新窗口直接开干）

> 更新时间：2026-12-25
> 当前基线：Phase 5 与 Phase 6 已完成并真机验收通过（见下文状态快照），下一阶段直接从 Phase 7 开始。
> 目标：在**已跑通的 v1.2 桌面端 + iOS 6 真机**基础上，按优先级继续完善状态真实性、音频反馈与连接体验。

---

## 0. 当前状态快照（新窗口无需重查）

- **Git**：
  - 当前分支：`master`，无 `git remote` 配置（纯本地仓库）。
  - 最近提交：
    - `3eed696` `feat(desktop-ime): UIPI check, Unicode fallback, adaptive SmoothedVad, hot rules, overlay, and rolling log`
    - `7ee2c9b` `fix: resolve code review issues, archive legacy PoC, and align v2 protocol`
    - `6b0b92e` `chore: remove stray desktop-asr.exe~ backup and fix .gitignore`
  - 已完成归档：旧 PoC 在 `legacy/`，Agent 联动需求冻结在 `docs/FROZEN_AGENT_INTEGRATION.md`。
- **PC 桌面端（Windows）**：
  - 最新 release 已编译启动：`desktop-ime/target/release/agentdeck-ime.exe`（监听 `0.0.0.0:7801`），自动拉起 `whisper-server.exe`。
  - `desktop-ime` 保持**零新 crate 依赖**（仅 `windows` / `serde` / `serde_json` / `toml`），`cargo clippy --offline --all-targets` 零警告，`cargo test --offline` 全绿（196 单测 + 5 `inject_e2e` + 25 `protocol_e2e`）。
  - **注意**：重编 `target/release/agentdeck-ime.exe` 前须先退出运行中的 `agentdeck-ime.exe`（否则 `os error 5` 文件锁）。
- **真机环境（iPhone 4s / iOS 6.1.3 / armv7）**：
  - 地址：`root@192.168.1.101`（已在 WSL `/root/.ssh/known_hosts`，严禁关闭 `StrictHostKeyChecking`；WSL2 `Ubuntu-26.04-LTS`，`THEOS=/root/theos`，具备 `make`/`dpkg-deb`/`ssh`/`sshpass`）。
  - 冲突旧 PoC 包已卸载，`packages/` 下旧 PoC 与 debug `.deb` 已清理，仅保留当前两份 release 包。
  - 当前已安装最新 `com.he2000.agentdeck`（1.0.0）与 `com.he2000.agentdeck.tweak`（1.0.0），`SpringBoard pid=6493` 已加载全部 Hook，`OFF` 文件不存在。
  - 已完成验证：短按 Home 不回桌面（`SBUIController clickedMenuButton` 14/14 命中）、远程「退格/回车」（含退格按住连删）、屏幕大按钮可停止任意模式录音、删除副标题行、`ADNetClient` 连续失败 `maxAutoRetries = 10` 次后停止重连（`ADNetStateStopped`）。
- **本地参考源码（已 `.gitignore`）**：`.fixtures/ref-projects/` 下有 `Handy`、`CapsWriter-Offline`、`whisper-local`、`QuicMic`、`CoMic`（详见 `docs/REFERENCE_PROJECTS.md`）。

---

## 1. 明确不做 / 排除项（切勿误加）

1. **不做**：屏蔽 `Win+V` 剪贴板历史与云同步。
2. **暂不做**：更换 ASR 模型（保持现有 `whisper-server` 后端）。
3. **移除**：「回放录音」按钮（用户明确不需要）。
4. **不做**：「重发上一条」按钮（用户明确不需要）。
5. **保持冻结**：所有 DSH / Codex / Claude Code Agent 专属联动功能。
6. **硬性约束**：
   - iOS 6.1.3 / armv7 兼容（禁用 iOS 7+ API，如 `initWithSuiteName:`）。
   - 所有生成物/临时文件必须落在工作区 `d:\workspace\agent\AgentDeck` 内。

---

## 2. Phase 5 — 修复真机阻断 Bug（已完成并真机验证）

> **真机关键实锤**：iOS 6.1.3 上 `-[SpringBoard quitTopApplication:]` 的签名是 `v12@0:4^{__GSEvent=}8`（`GSEventRef`，不可向其发送 ObjC 消息），且短按 Home 实际走的是 **`-[SBUIController clickedMenuButton]`**（`c8@0:4`）。已在 `ios6-tweak/Tweak.xm` 中 Hook 两者并保留 `0.75s` 单次抑制窗口，真机日志 `SBUIController clickedMenuButton suppressed once` 连续 14/14 命中。App 侧同步补上 `applicationState == UIApplicationStateActive` 守卫与 `UIApplicationDidEnterBackgroundNotification` 自动停录。

### 原现象（用户真机实测）
> 打开 APP 设置「短按 Home 键开关」之后，短按 Home 键直接回到桌面，同时显示「录音中」但实际无法录音和识别。

### 已确认根因（`ios6-tweak/Tweak.xm:276-343`）
1. `ADMenuUp` 在调用 `origMenuUp` 前置位了 `gSuppressQuitOnce = YES; gSuppressQuitUntil = now + 0.35;`，但**在 `origMenuUp` 返回后立刻把 `gSuppressQuitOnce`、`gSuppressQuitUntil`、`gDownInOurApp` 全部清零**。
2. iOS 6 SpringBoard 对单击 Home 键常在双击多任务等待定时器里**异步**调用 `quitTopApplication:`，因此退出根本没有被拦住，直接回到桌面。
3. 同时 `ADMenuUp` 依然发出了 `notify_post(AD_NOTIFY_TOGGLE_FLIP)`，导致退到后台的 App 切入「录音中」假状态，无法正常录音/识别。

### 修改方案
1. **`ios6-tweak/Tweak.xm`**：
   - `ADMenuUp` 中**不要**清零尚未消费的 `gSuppressQuitOnce` / `gSuppressQuitUntil`；保留到超时窗口（建议 `0.45–0.55 s`，覆盖 iOS 6 双击判定窗）或下一次 `ADMenuDown` 时清理。
   - `ADQuitTopApplication` 取消对 `gDownInOurApp` 的依赖，改为严格校验：
     - `gSuppressQuitOnce && now <= gSuppressQuitUntil`
     - `!ADKilled() && ADTweakEnabled() && ADTriggerMode() == 1 && gPressMode == 1`
     - **校验 `application` 参数确为 `com.he2000.agentdeck`**（读取 `displayIdentifier` / `bundleIdentifier`），确保绝不会误吞其他 App 的退出。
   - 确保 `toggle.flip` 只在 App 确在前台时触发（或先打标记 / 延迟至确认未被系统退出；也可同时在 App 侧兜底）。
2. **`ios6-app/src/ADRootViewController.m`**：
   - `handleToggleFlip` / `startRecordingFrom:` 在 `[UIApplication sharedApplication].applicationState != UIApplicationStateActive` 时直接拒绝进入录音态并记录日志，杜绝后台假「录音中」。
   - 若从设置页切换模式后 `ADSettings` 发出 `settings.changed`，确保 Tweak 侧正确刷新缓存并复位旧手势状态。
3. **验证要点（真机必测）**：
   - 短按 Home 开关：开始录音 → 再短按停止并发送，**不回桌面**。
   - 双击 Home：正常进入多任务栏。
   - 电源键：正常锁屏/亮屏。
   - 长按模式：按住说话、松手发送、不弹 Siri。
   - 设置页切模式后立刻短按 Home：行为与所选模式一致。
   - 右上角「退出」按钮仍可随时离开 App；`/var/mobile/agentdeck_tweak.off` 紧急开关仍生效。

---

## 3. Phase 6 — 远程「退格」「回车」按钮（已完成并真机验证）

> 已完成 `0x09 KEY_ACTION` 协议与桌面端注入（含安全守卫与 `protocol_e2e`）、移除「回放录音」与设置页「保留最近一条录音」行、新增「⌫ 退格」（支持按住连删）/「↵ 回车」/「重连」操作栏、支持屏幕大按钮停止任意模式录音并移除按钮副标题行，以及 `ADNetClient` 默认 10 次失败后暂停自动重连（`ADNetStateStopped`）。

### 3.1 协议扩展（向后兼容）
- 在 `proto/voice-device-v2.md`、`desktop-ime/src/protocol.rs` 新增控制帧：
  - `0x09` `KEY_ACTION`（设备 → PC），JSON payload：`{"key":"backspace"}` 或 `{"key":"enter"}`（可预留可选 `repeat` 整数，默认 1，上限如 10）。
  - 兼容老服务端：依据 v2 §1 规则，未知帧类型会被旧服务端安全忽略。
- 在 `desktop-ime/src/net.rs`：
  - 处理 `FRAME_KEY_ACTION`（限制 payload 大小、检查非空、解析失败忽略不破连）。
  - 调用 `desktop-ime/src/win/inject.rs` 新增 `send_key_action(key)`：复用现有**前台窗口采样 + 自身窗口/壳窗口/全屏/UIPI 管理员窗口安全守卫**，通过 `press_sequence` 注入 `VK_BACK (0x08)` / `VK_RETURN (0x0D)`。
  - 可选：写一条日志并更新 `state.last_inject`。
  - 补 `protocol_e2e.rs` 用例（非法 payload 不破连、合法帧正常处理）。

### 3.2 iOS 6 App 改动
- **`ios6-app/src/ADNetClient.h/.m`**：新增 `- (void)sendKeyAction:(NSString *)key;`（仅在 `_connected && _handshaked` 时入队发送 `0x09`）。
- **`ios6-app/src/ADRootViewController.m`**：
  - 移除「回放录音」按钮及关联 `onPlay:` / `AVAudioPlayer` 状态（也可简化 `ADKeyKeepLastRecording` 逻辑以进一步降低 iPhone 4s 内存占用）。
  - 在操作栏放置 **「退格」** 和 **「回车」** 两个易点大按钮：
    - 点击触发轻微触感/提示音反馈，发送 `backspace` / `enter`；
    - 未握手连接时置灰或提示「未连接 PC」；
    - *可选加分*：「退格」按钮支持按住连删（例如按下 0.4s 后每 0.12s 触发一次，松手即停）。

---

## 4. Phase 7 — 状态真实性、反馈与 far-field 音频（参考 `CoMic` / `QuicMic`）

1. **修正假“已连接”与假“等待识别”**：
   - `ios6-app/src/ADNetClient.m:809`：TCP `connect()` 成功后仍属于 `ADNetStateConnecting`，**收到 `HELLO_ACK` 后**才回调 `ADNetStateConnected`。
   - `ios6-app/src/ADRootViewController.m:645,721,841,844`：引入清晰单句状态机（`idle / recording / localOnly / sending / waitingResult / resultOK / resultFailed / interrupted`）；离线录音明确提示“离线未发送”，收到 `RESULT` 或断连丢帧立刻退出“等待识别”。
   - `ADNetClient._disconnectWorker`（`L723`）：若 `_audioOpen || _awaitingResults > 0`，通知 UI 本句中断。
2. **补全听觉/触觉反馈**：
   - 用 iOS 6 原生 `AudioServicesPlaySystemSound` + `kSystemSoundID_Vibrate` 区分：开始(`1113`)、结束(`1114`)、失败（短促提示/震动）、按键轻反馈。
3. **软件增益 + RMS 电平 + 削波红闪 1.0s**：
   - 参考 `.fixtures/ref-projects/QuicMic/web/worklet.js` & `app.js` 和 `CoMic/android/.../Streamer.kt`：
   - 在 `ADRecorder.m:_drainPending` 引入浮点增益（例如 `+0 / +3 / +6 / +9 / +12 / +15 dB` 预设）+ 软限幅防爆音 + 削波检测（UI 电平条变红保持 `1.0s`）。
   - 电平表改用 **RMS** 替代单纯峰值，远场小声更跟手。
   - 可将缓冲从 `3×3200B`（100ms）调整为 `4~5×1600B`（50ms）降低延迟。

---

## 5. Phase 8 — 连接便利性、稳定性与省电（P1 / P2）

1. **RTT 测速展示**（`ADNetClient.m:627,835`）：`PING` payload 携带单调时间戳，`PONG` 计算 EMA 平滑 RTT，状态行显示 `PC 已连接 · 12ms`。
2. **LAN UDP 自动发现**（参考 `CoMic/.../DiscoveryClient.kt`）：用 iOS 6 `getifaddrs()` 枚举 IPv4 广播地址发 UDP 探测（加 `255.255.255.255` 兜底），PC 端可选响应，设置页新增「扫描局域网 PC」按钮（失败静默降级手动填 IP）。
3. **采集卡死 Watchdog + 可选 `AVAudioSessionMode`**：记录 `lastBufferAt`，录音态 >2.5–3s 无回调自动停录并提示；设置页提供 `Default` / `Measurement` / `VoiceChat` 对比开关。
4. **识别结果可滚动展开/复制 + 触屏上滑取消**：结果区支持查看完整文本并复制；触屏 PTT 滑出按钮松手取消不发送。
5. **省电与网络感知**：待命无变化时停止 10 Hz 全量刷 UI；常亮模式可选暗屏防误触遮罩（`UIScreen.mainScreen.brightness`）；引入 `SystemConfiguration`（`SCNetworkReachability`）在断 Wi-Fi 时暂停重连循环；来电中断结束改为仅提示不自动开麦。

---

## 6. 常用构建、测试与部署命令速查

### Desktop (`desktop-ime/`)
```powershell
cd d:\workspace\agent\AgentDeck\desktop-ime
cargo clippy --offline --all-targets
cargo test --offline
# 重编 release 前需先停旧进程：
Stop-Process -Name agentdeck-ime -Force -ErrorAction SilentlyContinue
cargo build --release --offline
```

### iOS 6（WSL2 `Ubuntu-26.04-LTS`）
```bash
export THEOS=/root/theos
cd /mnt/d/workspace/agent/AgentDeck
make -C ios6-app package FINALPACKAGE=1
make -C ios6-tweak package FINALPACKAGE=1
```

### 真机部署（`root@192.168.1.101`，严格保留主机密钥校验）
- SSH 需加 legacy 算法：`KexAlgorithms=+diffie-hellman-group1-sha1,diffie-hellman-group14-sha1`、`HostKeyAlgorithms=+ssh-rsa`、`PubkeyAcceptedAlgorithms=+ssh-rsa`；`scp` 需加 `-O`。
- 使用 `SSHPASS` + `sshpass -e`（不要把密码写进命令行或代码）。
- 安装顺序：`killall -9 AgentDeck` → `dpkg -i` 两个 `.deb` → `rm` 临时 `.deb` → 清 `com.apple.springboard/*.csstore` → `su mobile -c /usr/bin/uicache` → `/usr/bin/sbreload` → `killall -0 SpringBoard` 验证存活并检查 `/var/mobile/agentdeck_tweak.log`。
- **注意**：`ssh` 调用加 `-n` 防止吃掉 `wsl bash -s` 的 stdin；`uiopen agentdeck://` 在锁屏时可能挂起，手动解锁点图标验证即可。

### 推荐执行顺序
1. ~~**先做 Phase 5 + Phase 6**~~（已完成并真机验收通过）。
2. 下一步推进 **Phase 7**（状态真实性、听觉/触觉反馈、软件增益与 RMS 电平）。
3. 再推进 **Phase 8**（RTT 测速、LAN UDP 发现、Watchdog、`SCNetworkReachability` 与省电）。
   - *注*：若后续不再需要排查 SpringBoard selector，可顺手移除 `ios6-tweak/Tweak.xm` 中的启动诊断函数 `ADLogMatchingSelectors`。
