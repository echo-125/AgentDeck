# AGENTS.md — AgentDeck 协作规范

本文档定义面向所有人类开发者与 AI Agent 的仓库级硬性协作约定。

## 1. `ios-modern/` 版本号自动递增规范（硬性）

- **基准版本**：`ios-modern/project.yml` 维护 `MARKETING_VERSION`（当前主线 `1.4.0`）。当发生里程碑或较大功能变更时，手动推进 `MAJOR.MINOR`（例如 `1.4.0` → `1.5.0`）。
- **云构建自动递增**：[`.github/workflows/ios-modern-ipa.yml`](.github/workflows/ios-modern-ipa.yml) 每次运行时自动读取 `project.yml` 的 `MAJOR.MINOR`，并生成严格递增的版本号：
  - `MARKETING_VERSION = "${BASE_MAJOR_MINOR}.${GITHUB_RUN_NUMBER}"`（写入 `CFBundleShortVersionString`）
  - `CURRENT_PROJECT_VERSION = "${GITHUB_RUN_NUMBER}"`（写入 `CFBundleVersion`）
  - 在 `xcodebuild` 参数中显式注入并用 `PlistBuddy` 复核最终 `.app/Info.plist`；
  - 产物命名与 Artifact 名同步带上版本号：`AgentDeckModern-v${MARKETING_VERSION}-unsigned.ipa` / `AgentDeckModern-v${MARKETING_VERSION}-unsigned-ipa`。
- **禁止硬编码版本号**：App 界面（「设置 → 关于」）与 `hello.client_version` 一律从 `Bundle.main.infoDictionary` 动态读取 `CFBundleShortVersionString` 与 `CFBundleVersion`（展示格式 `v1.4.xx (build xx)`）。
- **每次修改 `ios-modern/` 并推送触发云构建时**，必须确认该自动递增机制未被破坏，并在交付汇报中附上实际版本号与 `.ipa` SHA256。

## 2. `ios-modern/` iOS 15.0 编译与性能红线

- 纯原生 Swift 5.9 + SwiftUI + UIKit 桥接，**零 CocoaPods / 零外部 SPM 依赖**；不要手写或提交 `.xcodeproj/project.pbxproj`，统一由 XcodeGen (`ios-modern/project.yml`) 生成。
- 严格守卫 iOS 16+ / iOS 26+ API（例如 `addsPunctuation` 需 `if #available(iOS 16.0, *)`，`.glassEffect` 与 `.allowBluetoothHFP` 需 `#if compiler(>=6.2)` + `if #available(iOS 26.0, *)`）。
- 全屏实时毛玻璃（`Material` / `.glassEffect`）严格控制在顶层大容器（≤ 4 处），内层小按键/符号格/短语卡统一使用轻量 `adKeySurface` / `adChipSurface`。
- 禁止在 `ScrollView` 内按钮上叠加阻塞纵向拖拽的 `DragGesture(minimumDistance: 0)` 或裸 `LongPressGesture`；需要长按菜单统一使用系统原生 `.contextMenu`。
- 禁止启用任何受限 Entitlements（iCloud / App Groups / Push），确保无签名 `.ipa` 可被 TrollStore 等工具直接安装。

## 3. 跨端协议与安全边界

- 修改 `desktop-ime/` 的线协议、端口、REST 或 WS 字段时，必须保持对 `v1` / `v2` 旧客户端（含 iPhone 4s / iOS 6）的 100% 向后兼容，并同步更新 `docs/PROTOCOL.md` 与 `docs/AGENT_CLIENT_INTEGRATION.md`。
- `desktop-ime/` 提交前应通过 `cargo clippy --offline --all-targets -- -D warnings` 与 `cargo test --offline`。

## 4. 产物落位与目录整洁

- 所有临时文件、构建输出、下载缓存一律写在仓库根内的已忽略目录（如 `tmp/`、`dist/`），并在用完后清理。
- **严禁删除** `.fixtures/device.local.env` 或将其提交到 Git；**严禁删除** 文档引用的正式截图、`packages/*.deb` 或 `.evidence/` 历史证据。
