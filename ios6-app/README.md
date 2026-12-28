# AgentDeck v1 — iOS 6 移动端

iPhone 4s / iOS 6.1.3 / armv7 的原生语音采集端，配合同仓库的 `desktop-ime` 使用。
录音走局域网 TCP 送到 PC，PC 识别后直接打进当前光标位置。

- `ios6-app/` — 正式 App（`com.he2000.agentdeck`），支持 5 套异构布局皮肤（经典拟物 / 经典增强 / 工业随身听 / 赛博战术台 / 极光光球；其中「经典增强」含 3×2 方向/功能键、撤销与拍照/选图传电脑）、CoreGraphics 矢量居中微键（`⌫` / `↵` / `，` / `。` / `↻`）、2 行可展开最近识别浮层（30 条，点按复制）、跟手上滑取消动效 HUD、精准短脉冲震动与合成 PCM 音效，以及含实时连接横幅与诊断工具的 6 分组设置页。
- `ios6-tweak/` — SpringBoard Home 键桥接（`com.he2000.agentdeck.tweak`）
- `ios6-tweak/cli/` — `ad_notify`，真机自检用的 Darwin 通知工具（测试工具，不随包发布）

## 构建

```bash
cd ios6-app && make package FINALPACKAGE=1      # → packages/com.he2000.agentdeck_1.0.0_iphoneos-arm.deb
cd ../ios6-tweak && make package FINALPACKAGE=1 # → packages/com.he2000.agentdeck.tweak_1.0.0_iphoneos-arm.deb
```

热替换（不打包，只覆盖二进制）：

```bash
bash scripts/deploy-hot.sh all     # app + tweak + respring
bash scripts/deploy-hot.sh app     # 只更新 App
bash scripts/deploy-hot.sh tweak   # 只更新 Tweak
```

## 安装

```bash
scp packages/com.he2000.agentdeck*.deb root@192.168.1.101:/var/mobile/
ssh root@192.168.1.101
dpkg -i /var/mobile/com.he2000.agentdeck_1.0.0_iphoneos-arm.deb
dpkg -i /var/mobile/com.he2000.agentdeck.tweak_1.0.0_iphoneos-arm.deb
su mobile -c /usr/bin/uicache      # 必须用 mobile 身份，root 会报 "incorrect user"
```

安装后 App 在 `/var/mobile/LegacyApps/AgentDeck.app`，`/Applications/AgentDeck.app` 是指向它的软链。

## 三种唤起方式

在 App 的「设置 → 唤起方式」里切换，立即生效（App 与 Tweak 共享 `/var/mobile/Library/Preferences/com.he2000.agentdeck.plist`）。

| 模式 | 行为 | Home 键 |
| --- | --- | --- |
| 长按 Home 键 | 按住说话，松手停止并发送。用 SpringBoard 自己的 `_menuButtonWasHeld` 计时，不自建定时器 | 只在 App 前台时接管 |
| 短按 Home 键开关 | 短按开始，再短按停止。只在本 App 前台且 Tweak 开启时拦截 `quitTopApplication:` | 同上，且只吞掉那一次退出 |
| 仅触屏 | 完全不劫持 Home 键，只用屏幕按钮 | 不接管 |

## 安全红线（代码里都落实了，改代码前先读）

1. **`menuButtonDown:` / `menuButtonUp:` 无条件先调原函数。** 任何路径都不吞 down/up，这是电源键正常和避免 WDT Panic 的前提。
2. **前台判定只用进程内接口**：`-[SpringBoard _accessibilityFrontMostApplication]` → `displayIdentifier` / `bundleIdentifier`，并用 `isSuspended == NO` 过滤。**禁止** `SBSCopyFrontmostApplicationDisplayIdentifier` 等任何 XPC/Mach 调用——会死锁 SpringBoard。
3. **`quitTopApplication:` 只在一次已处理的按键里抑制一次**，其余（双击多任务、在别的 App 里按）全部放行。
4. **顶栏右上角「退出」常驻**，即使 Tweak 出问题也能离开 App。
5. **`/var/mobile/agentdeck_tweak.off` 存在时 Tweak 完全不介入**，所有 hook 直接走原函数。

## 本轮修掉的坑

| 现象 | 原因 | 修法 |
| --- | --- | --- |
| Tweak 装了但完全不加载，日志里连 `loaded` 都没有 | `Makefile` 缺 `CoreFoundation`，dylib 有未解析符号，MobileSubstrate 静默跳过 | 加 `CoreFoundation` 到 `_FRAMEWORKS` |
| `dpkg -i` 报 `exit: 0: numeric argument required` | DEBIAN 脚本是 CRLF 行尾，设备 `/bin/sh` 把 `\r` 当成 `exit 0` 的参数 | `deb_pack.sh` 里 `sed -i 's/\r$//'` 强制 LF |
| 安装后 `uiopen agentdeck://` 静默失败 | `Info.plist` 没有 `CFBundleURLTypes`，LaunchServices 找不到 scheme | 补 URL scheme |
| `uicache` 报 `cannot open cache file. incorrect user?` | 以 root 运行 | 用 `su mobile -c /usr/bin/uicache` |
| 按住说话按钮被裁到屏幕外 | 用了 `bounds.size.height`（460），但导航栏占 44pt | 改用 `contentTop` + `contentHeight`，在 `viewWillAppear` 布局 |
| 快速停启录音崩溃 / 旧音频串入新录音 | 回调把 `AudioQueueBufferRef` 异步交给主线程，队列销毁后仍被访问 | 回调内复制 PCM 并标记代数，主线程只消费副本；队列的停用与销毁在锁外串行执行 |
| PC 断连时 App 被系统杀掉 | 向已关闭 socket 写会触发 `SIGPIPE` | 进程忽略 `SIGPIPE`，socket 同时设置无 SIGPIPE 写；单工作线程持有 fd 并处理部分写/EINTR |

## 自检

设备上没有 `ps` / `head` / `tail` / `sqlite3`，用 `killall -0 <名字>` 判断进程存活。完整链路自检：

```bash
# 1. 启动
su mobile -c "/usr/bin/uiopen agentdeck://"
# 2. 切到长按模式（仅 Debug 构建提供调试深链）
su mobile -c "/usr/bin/uiopen agentdeck://mode0"
# 3. 模拟一次 3 秒长按（ad_notify 需先装到 /usr/bin）
ad_notify hold 3
# 4. 看日志
cat /var/mobile/agentdeck_app.log
cat /var/mobile/agentdeck_tweak.log
```

App 日志应依次出现 `recorderDidStart` → `pcm chunk #N` → `recorderDidStop bytes=... peak=...`。

Debug 构建的深链：`agentdeck://`（主界面）、`settings`、`capture`（截图到
`/var/mobile/agentdeck_screenshot.png`）、`rec`（直接开始录音）、`mode0|1|2`、
`nohaptic`、`cancelhud`、`theme_<id>`、`settings_mid`、`settings_bot`。Release 包只保留普通打开与 `settings`，不会自动截图。

## 已知限制

- **麦克风灵敏度**：iPhone 4s 内置麦在安静房间里峰值只有 0.15 左右，whisper 会判成“静音或过短”。正常说话（靠近手机）没问题；环境太静时属预期行为。可在设置页调整软件增益（`0..+15 dB`）或切换 `AVAudioSession` 模式。
- **PC 重启后重连**：Tweak 侧无状态；App 侧靠 8 秒 PING + 22 秒无数据判定断链（握手超时 5 秒），按 1s/3s 退避自动重连；默认连续失败 10 次后进入 `ADNetStateStopped` 休眠，点击连接状态胶囊或设置页「重连」恢复（`maxAutoRetries = 0` 时为无限重试）。重连先发 HELLO，旧连接上未发送的 PCM 不会带入新会话。
- **录音收尾**：手动松开、录满 60 秒、音频中断和路由丢失都走同一个收尾入口，每次已发送的 `AUDIO_START` 只对应一次 `AUDIO_STOP`。
- **iOS 6 的 `NSUserDefaults` 没有 `initWithSuiteName:`**（那是 iOS 7 的 API）。App 和 Tweak 直接读写同一个 plist 文件。
