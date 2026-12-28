# AgentDeck 语音识别模型推荐与下载指南

> 更新时间：2026-12-25  
> 当前本机硬件：**NVIDIA GeForce RTX 3070 Laptop GPU（8 GB 显存）**  
> 当前已安装 ASR 模型：`E:\LlamaModels\models\ggml-large-v3-turbo-q5_0.bin`（约 547 MB）

---

## 1. 默认后端可用模型（`whisper.cpp` GGML）

`AgentDeck` 默认后端使用 `whisper-server.exe`（支持 `ggml-*.bin`），同时已支持可选 `llama-server.exe` 后端（支持 `Qwen3-ASR` `.gguf` + 自动配对 `mmproj*.gguf`，详见第 3 节）。

| 优先级 / 场景 | 模型文件名 | 约大小 | 特点与建议 |
| :--- | :--- | :---: | :--- |
| **综合最推荐（升级首选）** | `ggml-large-v3-turbo-q8_0.bin` | ~874 MB | 比 `q5_0` 精度更高、中文与专有名词更稳，速度几乎不慢，8 GB 显存轻松常驻 |
| **极致速度 + 满血 Turbo** | `ggml-large-v3-turbo.bin` | ~1.62 GB | F16 未量化版 Turbo，速度极快，适合显存宽裕时追求最佳实时体验 |
| **准确率优先（长难句/口音）** | `ggml-large-v3-q5_0.bin` | ~1.08 GB | 完整 32 层解码器（Turbo 仅 4 层），复杂中英混说与专业术语抗幻觉更强，推理慢约 2–3 倍 |
| **轻量低显存备用** | `ggml-medium-q5_0.bin` | ~539 MB | 仅在显存非常紧张（如同时跑游戏/其他大模型）时备选，日常一般不如 `large-v3-turbo-q5_0` |

> **选型建议**：当前使用的 `ggml-large-v3-turbo-q5_0.bin` 已经是性价比甜点档；想进一步提升中文与中英混说准度，优先下载 **`ggml-large-v3-turbo-q8_0.bin`**，或 **`ggml-large-v3-q5_0.bin`** 对比实测。

---

## 2. 下载方法

官方模型仓库：
- Hugging Face：<https://huggingface.co/ggerganov/whisper.cpp/tree/main>
- 国内加速镜像：<https://hf-mirror.com/ggerganov/whisper.cpp/tree/main>

### 方式一：PowerShell 直接下载到模型目录（推荐）

下载完成后会自动出现在 AgentDeck 的 **「模型管理」** 列表中（支持 `-C -` 断点续传）：

```powershell
# 示例 1：下载 large-v3-turbo-q8_0（如需国内镜像，将 huggingface.co 替换为 hf-mirror.com）
curl.exe -L -C - -o "E:\LlamaModels\models\ggml-large-v3-turbo-q8_0.bin" `
  "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin"

# 示例 2：下载完整版 large-v3-q5_0
curl.exe -L -C - -o "E:\LlamaModels\models\ggml-large-v3-q5_0.bin" `
  "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin"
```

### 方式二：浏览器下载后导入

1. 在上方仓库页面下载目标 `.bin` 文件；
2. 打开桌面端 **AgentDeck** → **「模型管理」** → **「导入模型…」** 选择文件（或直接放入 `E:\LlamaModels\models\`）；
3. 选中新模型后点击 **「重启服务」** 即可切换；可在 `config.toml` 的 `asr.model` 字段中固定默认模型。

---

## 3. 新一代候选：Qwen3-ASR 怎么样？（已接入 `llama-server` 双后端）

**一句话结论**：**中文与方言识别能力明显领先 Whisper，现已通过 `llama-server` 双后端接入 AgentDeck，可随时在「模型管理」里与 `whisper-server` 自由切换。**

### 本机实测对比（RTX 3070 Laptop 8 GB，`last.wav` ≈ 1.96 秒中文音频）

| 后端 & 模型 | 首次（冷） | 连续（热） | 磁盘/模型大小 | 实测输出 |
| :--- | :---: | :---: | :---: | :--- |
| **`whisper-server` + `ggml-large-v3-turbo-q5_0.bin`** | 689 ms | **234 ms** | ~547 MB | `我重启并切换` |
| **`llama-server` + `Qwen3-ASR-0.6B-Q8_0.gguf`** | 672 ms | **363 ms**（带长 prompt **394 ms**） | ~972 MB（含 `mmproj`） | `我重启并切换。` |

> **实测结论**：`whisper-large-v3-turbo` 只有 4 层解码器，日常短句更跟手（快 ~130–160 ms）；`Qwen3-ASR-0.6B` 为完整 Qwen3 LLM 解码器 + `mmproj` 音频投影，标点、抗幻觉、方言与复杂长句更强。日常可按场景在「模型管理」内一键切换。

### 下载地址（官方 `ggml-org` 量化）
- `Qwen3-ASR-0.6B-Q8_0.gguf`（~767.5 MB）：`https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF/resolve/main/Qwen3-ASR-0.6B-Q8_0.gguf`
- `mmproj-Qwen3-ASR-0.6B-Q8_0.gguf`（~204.5 MB）：`https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF/resolve/main/mmproj-Qwen3-ASR-0.6B-Q8_0.gguf`

*(两个文件放进同一个模型目录即可，AgentDeck 会自动隐藏 `mmproj*.gguf` 并在启动 `.gguf` 模型时自动配对。)*

### 核心规格（2026-01 开源，Apache 2.0）
- **模型规模**：
  - **`Qwen3-ASR-0.6B`**：极速轻量版，BF16 推理显存约 **2–4 GB**（量化后更小）。
  - **`Qwen3-ASR-1.7B`**：旗舰开源版，BF16 推理显存约 **6–10 GB**；在 RTX 3070 Laptop（8 GB）上推荐用 **量化 GGUF（如 `Q4_K_M` / `Q8_0`）+ `mmproj`**。
  - 另配有非自回归对齐模型 **`Qwen3-ForcedAligner-0.6B`**（用于词级时间戳）。
- **架构**：Conformer 音频编码器 + Qwen3 LLM 解码器（基于 Qwen3-Omni 音频理解能力演化）。
- **语言与方言**：支持 **52 种语言/口音**，覆盖**普通话、粤语及 22 种中文方言**（川渝、闽南、吴语等），同时对中英混说、背景噪声、重叠语音鲁棒性极强。

### 对比 `whisper-large-v3-turbo`

| 维度 | `whisper-large-v3-turbo` | `Qwen3-ASR-0.6B` | `Qwen3-ASR-1.7B` |
| :--- | :---: | :---: | :---: |
| 中文普通话 / 中英混说 | 很强 | 强 | **明显更强（开源 SOTA 档）** |
| 中文方言 / 口音 | 一般 | 较强 | **非常强（22 种方言）** |
| 抗幻觉 / 噪声鲁棒性 | 中等（偶发重复/空静音幻觉） | 较强 | **很强** |
| 8 GB 显存友好度 | **极佳（~0.6–1.6 GB）** | **极佳（~1–3 GB）** | 量化版舒适，BF16 偏紧 |
| 现成 `AgentDeck` 兼容性 | **开箱即用（`whisper-server`）** | **已接入（`llama-server`，0.6B-Q8_0 已实测）** | **已接入（`llama-server`，需量化 + `mmproj`）** |

### 本地 Windows CUDA 运行方式（后端路线说明）
- **路线 A（已采用）：`llama.cpp`（`llama-server` CUDA）**
  - 使用 `qwen3-asr-*.gguf` + 对应 `mmproj-qwen3-asr.gguf`，参数 `-ngl 99` 全卸载到 GPU。
  - 提供 OpenAI 兼容接口 `POST /v1/audio/transcriptions`，已接入 `asr.rs` / `engine.rs` 并与 `whisper-server` 共存，可在「模型管理」随时切换（零新增 Rust 依赖）。
- **路线 B：`sherpa-onnx`（ONNX Runtime CUDA）**
  - 支持 INT8/FP32 ONNX 图，适合嵌入式/独立库集成。
- **路线 C：`qwen3-asr-rs`（Rust + Candle CUDA）**
  - 纯 Rust 调用，但会显著增大二进制体积并引入较多编译依赖，不如外部进程 `llama-server` 符合 AgentDeck 极简低内存定位。

### 建议策略
1. **日常极速短句**：默认使用 `whisper-server` + `ggml-large-v3-turbo-q5_0.bin`，也可下载 `ggml-large-v3-turbo-q8_0.bin` 或 `ggml-large-v3-q5_0.bin` 直接对比效果。
2. **方言 / 长句 / 抗幻觉场景**：在「模型管理」切换至 `llama-server` 后端，搭配 **`Qwen3-ASR-0.6B-Q8_0.gguf`** 或 **`Qwen3-ASR-1.7B` 量化版**（+ 同目录 `mmproj*.gguf`）使用。
