# Chime AI / LLM 能力开发计划

时间：2026-12-24
状态：Phase 1 已完成并提交于自用分支 `feat/llm-ai-core`（Phase 2 待开发）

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

## Phase 1 实施结果（2026-12-24，observed）

### 已落地
- Workspace 依赖已接入 `chime-llm`（`Cargo.toml`、`apps/cli/Cargo.toml`、`crates/ffi/Cargo.toml`）。
- CLI：`chime llm rewrite --text ... [--instruction ...] [--config ...]`、`chime llm polish --text ... [--config ...]`、`chime llm convert-pinyin --text ... [--config ...]`；默认读取 `~/Library/Application Support/Chime/llm.toml`，错误信息不含 API key。
- FFI：`chime_llm_status_json`、`chime_llm_rewrite`、`chime_llm_convert_pinyin` 已加入 `crates/ffi/src/llm.rs` 与 `crates/ffi/include/chime_ffi.h`。返回值统一为 `{"ok": bool, "text": String, "error": String | null}`；全部经 `ffi_guard` 捕获 panic，错误信息为面向 Swift 的中文提示且不包含 key。
- Swift：新增 `LLMRewriteController.swift`；`ChimeInputController.menu()` 增加「AI 润色选中文本」入口；读取当前 IMK 客户端选区/range/caret，`Task.detached` 后台调用 FFI，复用 `RewritePreviewPanel`（隐藏语音专用的 Tab/R 操作按钮）；Enter 仅在选区 range 与文本均未变化时原子 `insertText` 替换，否则复制到剪贴板防误覆盖；Esc/复制/取消会取消会话并忽略迟到响应；未配置、禁用、网络/API 失败均在面板显示友好中文错误。
- 本机真实配置已写入 `~/Library/Application Support/Chime/llm.toml`（权限 `0600`，`enabled = true`，`base_url = "http://127.0.0.1:8117/v1"`，`model = "group/deepseek-flash-a100"`）；key 来自 `~/.omp/agent/models.yml` 的 `magpie.apiKey`（环境变量名优先解析规则）。配置未入库，未修改 `config.toml` 与已安装的 `~/Library/Input Methods/Chime.app`。

### 验证证据（均在本 checkout 实测）
- `cargo test -p chime-llm`：7 passed。
- `cargo test -p chime-ffi --lib llm`：4 passed（含 mock HTTP 验证 rewrite/convert_pinyin 统一 JSON、缺失/禁用配置与 key 不泄露）。
- `cargo check -p chime-cli`、`cargo check -p chime-ffi`：通过。
- `cargo clippy -p chime-llm -p chime-cli -p chime-ffi --lib --bins -- -D warnings`：通过。
- `cargo +nightly fmt --all -- --check`：通过。
- 真实 CLI：`cargo run -q -p chime-cli -- llm polish --text "这个方案我觉得还行，不过我们可以再优化一下"` 返回 `我觉得这个方案还可以，不过我们可以再优化一下。`，exit 0，输出不含 key。
- 真实 C ABI：用 `clang` 按 `chime_ffi.h` 链接 `target/debug/libchime_ffi.a` 调用 `chime_llm_status_json` / `chime_llm_rewrite`，返回 `{"ok":true,"text":"ready","error":null}` 与 `{"ok":true,"text":"我觉得这个方案还可以，不过我们可以再优化一下。","error":null}`，输出不含 key。
- Swift：`MACOSX_DEPLOYMENT_TARGET=14.0 swift build -Xlinker -L../target/debug -Xlinker -w` 成功；`swift test` 32 tests / 0 failures。

### 未覆盖风险与 Phase 2 关注点
- **未在真实 IMK 宿主内做 UI 端到端手测**：按约束未替换已安装的 `Chime.app` 或重启输入法；Swift 侧只验证了编译与现有单测。需构建并安装新包后手测菜单、选区读取、预览面板、Enter/Esc 与撤销（单次 `insertText` 应产生单步 Cmd+Z）。
- 已安装的 `Chime.app` 仍是 v0.43.1，不含本次功能；本机真实 `llm.toml` 为机器本地配置，需要复制/重建到其他机器。
- API key 明文保存在 `llm.toml`（仅靠 `0600` 权限保护），尚未接入 Keychain；Swift/CLI 未回显 key。
- 请求为非流式（`stream: false`），Esc 仅取消 UI 会话并忽略结果，无法中断已发出的 HTTP 请求；超时由 `timeout_ms`（默认 15s）控制。
- 目前无 diff 预览、多轮追问、缓存、防抖；选区上限 Swift 侧为 4000 UTF-16 单元，CLI 未限制。润色结果直接替换选区，依赖 range+文本双重校验防误覆盖。
- 仅支持选区润色/本次 CLI/FFI 验证的整句拼音转换；整句拼音尚未接入候选/预编辑路径。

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

- 构建/安装新版 Chime 后完成 IMK 宿主内「AI 润色选中文本」端到端手测与截图/日志留档。
- 将 LLM 整句拼音转换接入 Chime 候选/提交路径（先独立 AI 模式，保留 Rime 快路径）。
- 设置页配置模型、base_url、API key（优先 Keychain）、触发方式与隐私开关；llm.toml 与设置 DTO 的迁移策略。
- 流式 SSE 预览、取消旧请求、缓存与防抖；引入 diff 预览与多轮追问。
- 识别能力（可选语音/OCR 输入）与上下文润色策略。
