# Chime AI / LLM 能力开发计划

时间：2026-12-24
状态：进行中（自用分支 `feat/llm-ai-core`）

## 目标

在 Chime 现有成熟输入法宿主（Rust 核心 + Swift 6 IMK）上，逐步加入不依赖闭源 UnimeType 的自研 AI 能力：

1. **Phase 1（当前）**：OpenAI-compatible 远程 LLM 基础层，支持选区润色/改写与整句拼音转中文；
   - 纯 Rust 核心 `crates/llm`，配置独立放在 `~/Library/Application Support/Chime/llm.toml`；
   - 提供 CLI `chime llm ...` 与 C FFI；
   - Swift 宿主在输入法菜单提供「AI 润色选中文本」入口，复用 `RewritePreviewPanel` 的确认/取消/原子替换体验；
   - 不覆盖/不改动已安装的 `~/Library/Input Methods/Chime.app`，不改变默认 Rime/神经拼音路径；
   - 任何 LLM 失败都只影响 AI 功能本身，不影响普通打字。
2. **Phase 2（后续）**：整句拼音转换接入候选/预编辑、上下文与个人词库、识别（语音/图像/选区）与更多模型能力。

## 设计约束

- `llm.toml` 与 Chime 原生 `config.toml` 解耦，避免 Swift 设置 DTO 往返时丢失字段；后续再并入正式设置页。
- API key 只存在本地 `llm.toml`（0600），不写死到源码/日志，不在 Swift/CLI 输出。
- 请求使用标准 `POST {base_url}/chat/completions`，`stream: false` 先保证稳定性；超时、非 2xx、坏 JSON、空内容均返回有结构的错误。
- 默认不改用户现有 `config.toml`；LLM 是可选增强，禁用时与上游 Chime 行为一致。

## Phase 1 验收

- `cargo test -p chime-llm` 通过（本地 mock HTTP server 覆盖请求、响应、错误、配置、提示词）。
- `cargo run -p chime-cli -- llm polish --text "..."` 可调用本机 `http://127.0.0.1:8117/v1` 的 `group/deepseek-flash-a100` 并输出中文结果。
- `cargo check -p chime-ffi`（或完整的 `cargo test` 相关包）通过；C 头文件与 Rust FFI 一致。
- Swift 侧：`swift build`/`swift test` 能编译；菜单「AI 润色选中文本」可从活动 IMK 客户端读取选区、显示预览、Enter 替换、Esc 取消，选区变化时避免误覆盖。
- 不修改已安装的 Chime.app；所有改动留在 `feat/llm-ai-core` 分支。

## 文件规划

- `crates/llm/`：`LlmConfig`、`LlmClient`、prompt、错误与测试。
- `apps/cli/src/main.rs`：新增 `llm` 子命令（`rewrite` / `polish` / `convert-pinyin`）。
- `crates/ffi/src/lib.rs`、`crates/ffi/include/chime_ffi.h`：`chime_llm_status_json`、`chime_llm_rewrite`、`chime_llm_convert_pinyin`。
- `macos/Sources/ChimeIME/LLMRewriteController.swift` + `ChimeInputController.swift`：菜单入口与预览提交。
- 配置样例：`~/Library/Application Support/Chime/llm.toml`（本机自用，不入库；可参考 `docs/llm.toml.example`）。

## 验证命令

```bash
cd /Users/llouice/checkouts/llm-ai-core
cargo test -p chime-llm
cargo check -p chime-cli
cargo check -p chime-ffi
cargo run -p chime-cli -- llm polish --text "这个方案我觉得还行，不过我们可以再优化一下"
```

Swift 侧在 Rust staticlib 更新后：

```bash
cd macos
MACOSX_DEPLOYMENT_TARGET=14.0 swift build -Xlinker -L../target/debug -Xlinker -w
```

## Phase 2 待办

- 将 LLM 整句拼音转换接入 Chime 候选/提交路径（先独立 AI 模式，保留 Rime 快路径）。
- 设置页配置模型、base_url、API key、触发方式与隐私开关。
- 流式 SSE 预览、取消旧请求、缓存与防抖。
- 识别能力（可选语音/OCR 输入）与上下文润色策略。
