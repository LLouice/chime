# Chime AI / LLM 能力开发计划

时间：2026-12-24
状态：Phase 1 / Phase 2 已完成并提交于自用分支 `feat/llm-ai-core`（Phase 3 收尾验证见下）

## 目标

在 Chime 现有成熟输入法宿主（Rust 核心 + Swift 6 IMK）上，逐步加入不依赖闭源 UnimeType 的自研 AI 能力：

1. **Phase 1（基础层，已完成）**：OpenAI-compatible 远程 LLM 基础层，支持选区润色/改写与整句拼音转中文；
   - 纯 Rust 核心 `crates/llm`，配置独立放在 `~/Library/Application Support/Chime/llm.toml`；
   - 提供 CLI `chime llm ...` 与 C FFI；
   - Swift 宿主在输入法菜单提供「AI 润色选中文本」入口，复用 `RewritePreviewPanel` 的确认/取消/原子替换体验；
   - 不覆盖/不改动已安装的 `~/Library/Input Methods/Chime.app`，不改变默认 Rime/神经拼音路径；
   - 任何 LLM 失败都只影响 AI 功能本身，不影响普通打字。
2. **Phase 2（已实现于本分支）**：`llm.toml` 设置页编辑、多任务 LLM（rewrite/polish/translate/summarize）、SSE 流式核心/CLI、选区翻译/摘要/整句拼音入口与配置 FFI；后续候选/预编辑直连、上下文与个人词库、识别（语音/图像/选区）继续演进。

## 设计约束

- `llm.toml` 与 Chime 原生 `config.toml` 解耦，避免 Swift 设置 DTO 往返时丢失字段；后续再并入正式设置页。
- API key 只存在本地 `llm.toml`（0600），不写死到源码/日志，不在 Swift/CLI 输出。
- 请求使用标准 `POST {base_url}/chat/completions`：FFI/Swift 保持非流式稳定路径，Rust 核心与 CLI 提供 SSE 流式（`stream: true`）；超时、非 2xx、坏 JSON、空内容均返回有结构的错误。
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
- Phase 1 时 API key 明文保存在 `llm.toml`（仅靠 `0600` 权限保护）；M2c 已迁移到 macOS Keychain（`api_key=""` + `keychain_account`），旧文件仍兼容读取，见下方 M2c 结果。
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

## Phase 2 实施结果（2026-12-24，observed）

### 已落地
- **Rust `chime-llm`**：新增 `LlmTask`（`rewrite`/`polish`/`translate`/`summarize`）、`TranslationTarget` 自动方向（含 CJK→英文，否则→中文，可由 instruction 覆盖）、`LlmClient::translate/summarize/run_task`；新增 `run_task_stream` SSE 解析（`choices[0].delta.content`，忽略 reasoning，`[DONE]` 结束，回调返回 `false` 可提前停止）与单元测试；`LlmConfig::save` 改为同目录临时文件 + rename 原子写入并保持 `0600`。
- **C FFI**：`crates/ffi/src/llm.rs` 与 `chime_ffi.h` 新增：
  - `chime_llm_config_json(const char *config_path)`（返回 `ok/text/error/config`；文件不存在返回默认配置，错误对 api_key 脱敏）；
  - `chime_llm_save_config_json(const char *config_json, const char *config_path)`（校验后原子保存，失败不破坏原文件；成功 `text="saved"`）；
  - `chime_llm_apply(task, text, instruction, config_path)`（支持 rewrite/polish/translate/summarize；统一 `{ok,text,error}`）。
  - 全部走 `ffi_guard`；原有 `chime_llm_status_json` / `chime_llm_rewrite` / `chime_llm_convert_pinyin` 保持兼容。
- **CLI**：`chime llm` 新增 `translate` / `summarize`，并为 `rewrite` / `polish` / `translate` / `summarize` 增加可选 `--stream`（实时输出 SSE delta）。
- **Swift 设置页**：新增 `LLMConfigModel.swift`（DTO/编解码/任务映射/`LLMSettingsStore`）；`SettingsWindow.swift` 的「词库与 AI」Tab 新增「AI 润色与远程 LLM（llm.toml）」：启用开关、Base URL、模型 ID、API Key `SecureField`、timeout_ms、保存/重新载入与中文状态提示；后台调用 FFI，保存 0600，失败保留草稿和原文件；key 不入日志。`temperature` / `max_tokens` 不在 UI 展示但保存时原样保留。
- **Swift 菜单/控制器**：`LLMRewriteController` 泛化为 polish / translate / summarize / convert-pinyin 任务，复用 `RewritePreviewPanel` 与选区 range+文本双重校验原子替换、Enter/Esc、复制、迟到响应忽略；`ChimeInputController.menu()` 新增「AI 改写选中文本」「AI 翻译选中文本」「AI 摘要选中文本」「AI 整句拼音转换」（保留「AI 润色选中文本」）。整句拼音当前作用于**选中 ASCII 拼音**（例如选中 `ni hao`），尚未直接读取活动 preedit。
- **文件**：`crates/llm/src/lib.rs`、`crates/ffi/src/llm.rs`、`crates/ffi/include/chime_ffi.h`、`apps/cli/src/main.rs`、`macos/Sources/ChimeIME/{LLMConfigModel,LLMRewriteController,ChimeInputController,SettingsWindow}.swift`、`macos/Tests/ChimeIMETests/LLMTaskModelTests.swift`。

### 验证证据（最终状态实测）
- `cargo test -p chime-llm`：**13 passed**（含多任务 prompt、翻译方向、SSE chunked/early-stop/error 测试）。
- `cargo test -p chime-ffi --lib llm`：**8 passed**（含配置 JSON/保存 0600/失败保留原文件/错误脱敏/多任务 apply）。
- `cargo check -p chime-cli`：通过；`cargo clippy -p chime-llm -p chime-ffi -p chime-cli --lib --bins -- -D warnings`：通过；`cargo +nightly fmt --all -- --check`：通过。
- 真实本机 pilot（`http://127.0.0.1:8117/v1` + `group/deepseek-flash-a100`，key 来自 0600 `llm.toml`，未打印）：
  - translate：「这个方案我觉得还行，不过我们可以再优化一下」→ `I think this plan is okay, but we can refine it a bit more.`
  - summarize：返回中文简洁摘要；
  - translate --stream：返回 `敏捷的棕色狐狸跳过了那只懒狗。`；
  - convert-pinyin：`nihaoshijie` → `你好世界`；
  - rewrite --instruction「请改写得更正式」：`该方案尚可，我们再作进一步考量。`
- `MACOSX_DEPLOYMENT_TARGET=14.0 cargo build -p chime-ffi`：通过；Swift `swift build`：**Build complete**；`swift test`：**38 tests / 0 failures**（原 32 + 新增 6 个 LLM 模型/校验测试）。
- 构建 `dist/Chime.app`：`make swift-build`（release Rust FFI + Swift `ChimeIME`）成功；将 release 二进制与同版本 v0.43.1 已安装 app 只读复制的基础资源组装为 `dist/Chime.app`，ad-hoc 签名 `codesign --verify --deep --strict` 通过；构建阶段未修改已安装 app/`config.toml`，随后 M0 真机验证时已备份并安装新包（见下）。

### 安装 / 使用 / 回滚
- **已执行安装**：官方 app 备份在 `~/Library/Application Support/Chime/backups/Chime-v0.43.1-official-20261224.app`；`dist/Chime.app` 已替换到 `~/Library/Input Methods/Chime.app`（保留 `config.toml` 与 `llm.toml`），并完成 M0 真机验证。回滚时退出 Chime 后将备份复制回原位。下一里程碑与 UX 设计见 `docs/ai-product-roadmap.md`（M1 无感 AI 输入：自动整句候选 + Option+Return 动作胶囊 + 流式/取消 + 完整设置持久化）。
- **配置**：打开偏好设置 →「词库与 AI」→「AI 润色与远程 LLM」，填写 Base URL / 模型 / API Key / 超时并保存；对应 `~/Library/Application Support/Chime/llm.toml`（0600）。也可直接编辑该文件或使用 `CHIME_LLM_CONFIG` 覆盖路径。
- **使用**：在活动输入框选中文本 → 输入法菜单选择「AI 润色选中文本 / AI 改写选中文本 / AI 翻译选中文本 / AI 摘要选中文本」；预览面板 Enter 原子替换、Esc 取消，选区变化则复制到剪贴板防误覆盖。整句拼音：选中 ASCII 拼音（如 `ni hao`）→「AI 整句拼音转换」。
- **回滚**：退出 Chime，将备份的 `Chime.app.bak` 放回 `Chime.app`；删除或重命名 `llm.toml` 可关闭远程 AI；未改 `config.toml`；代码回滚在 `feat/llm-ai-core` 分支上进行。

### M0 真机验证（2026-12-24，observed）
- 备份官方 `Chime.app` 到 `~/Library/Application Support/Chime/backups/Chime-v0.43.1-official-20261224.app` 后，安装 `dist/Chime.app` 到 `~/Library/Input Methods/Chime.app`（ad-hoc 签名校验通过）；保留原 `config.toml`、词库与 0600 `llm.toml`。
- TextEdit 真机验证：`nihao` 拼音候选→Space 提交 `你好`；输入法菜单显示 AI 润色/改写/翻译/摘要/整句拼音转换；AI 润色预览 417ms→Enter 替换→`Cmd+Z` 单步恢复原文；AI 摘要/翻译/改写/整句拼音（`nihaoshijie`→`你好世界`）均成功；设置页加载真实 llm.toml 并保存成功（0600、key 保留）。
- 真机测试完成后已退出 TextEdit、关闭设置窗口；Chime 新进程 PID 35427 由 o2ctl 服务 `chime` 登记。

### 已知边界 / 风险（后续 Phase）
- 已做 M0 真机 TextEdit 菜单/设置/撤销手测；其他宿主（Terminal、Safari/Chrome、Notes、VS Code、微信）仍待 M1/M3 覆盖。
- `dist/Chime.app` 为本地 ad-hoc 签名测试包，未做 Developer ID 公证；正式替换前可按需重签。
- 整句拼音目前是选区入口，不读取活动 preedit/候选路径；后续将接入独立 AI 输入模式并保留 Rime 快路径。
- SSE 流式仅在核心 crate + CLI；FFI/Swift 仍走非流式，Esc 只取消 UI 并忽略迟到结果，无法中断已发出的 HTTP；timeout 覆盖整个请求（长流不会按分片重置）。
- M1 时 API key 明文存 `llm.toml`（0600），M2c 已接 Keychain；diff/备选/M2b1 双拼已在后续里程碑完成；多轮追问、上下文策略与识别（语音/OCR）等仍待后续。
- 当前分支提交尚未 `ovnfs land` 回主 clone；交付后可按需执行 `ovnfs land llm-ai-core`。
- M1a 流式取消时底层 reader 线程可能阻塞到下一 delta 或 `timeout_ms` 才回收（final 已在 ~25ms 返回，不影响 UI）；未知文档长度宿主仅左侧窗口并标记 truncated；M1b 前 `auto_pinyin*` 字段仅持久化、尚无消费者。

## M1a 实施结果（2026-12-24，observed；真机 UI 待补测）

- 一键动作胶囊 + 当前句提取 + 可配置热键（`AITextContext.swift`、`AIActionPalettePanel.swift`、`ChimeInputController.swift`）已实现；当前句自适应读取上限 4000 UTF-16，处理句末标点/闭引号边界、截断标记、未知文档长度保守降级。
- 流式 C ABI（`ChimeLlmStreamCallback`/`apply_stream`/`convert_pinyin_stream`/`convert_pinyin_context`/`cancel`）与 Swift 流式预览、50ms delta 合并、真取消、重试、错误清空 partial、普通字母 pass-through/dismiss 已实现；Rust reader 线程取消可在首 token 前约 25ms 返回 cancelled final，支持非 SSE 普通 JSON 回退。
- 配置新增 `streaming`、`action_hotkey`、`auto_pinyin`、`auto_pinyin_delay_ms`、`auto_pinyin_min_chars`；设置页完整字段、保存并测试连接、失败草稿保留、`ensureLoaded` 失败重试、菜单发现入口均已实现。
- 双盲 review 两路（正确性/契约；产品/UX）发现已修复：语音 arming 吞 Option+Return、预览面板误吞 R/C/Tab/Command、partial 错误残留、560 窗口截断、句末标点与闭引号边界、禁用/未加载误拦截、节流/测试连接/菜单发现性等。
- 验证：`cargo test -p chime-llm` 17 passed；`cargo test -p chime-ffi --lib llm` 14 passed；`cargo check -p chime-cli`、相关 clippy、`cargo +nightly fmt --check` 通过；`swift build` 成功；`swift test` 84 tests / 0 failures（M1a 基线）。
- 未完成：M1a 新包的真机 UI 手测（测试期间 macOS 屏幕锁定，无法激活 TextEdit/胶囊；M0 真机菜单/设置/撤销已测）；M1b 活动拼音自动候选已在下方实现（headless 验证；真机待补测）。

## M1b 实施结果（2026-12-24，observed；真机 UI 待补测）

- 新增 `AIWholeSentenceController.swift` + `AIWholeSentenceTests.swift`：`AIWholeSentencePolicy` 门控（已加载/启用/auto_pinyin/配置校验通过/全拼方案/非 inline English/非安全输入/字母数>=min_chars/≥2 音节/active marked preedit）、左上下文剥离当前 preedit 并截到 240 字符、`AIWholeSentenceTracker` generation/requestID 状态机、`chime_llm_convert_pinyin_stream` final-only 更新（delta 不 hop 主线程）、`Unmanaged` final-once 释放、取消/迟到忽略、静默失败、`Tab`/点击采用单次 `insertText` 上屏并清 composition/marked/pill。
- `CandidatePanel` 增加非侵入式「✨ AI 整句」可点击 pill（候选栏/ghost/网格下方；面板在光标上方时在候选栏上方）、snapshot/anchor 保持、tooltip 全文、主题 normal/hover 背景；`ChimeInputController`/`ChimeBridge` 在所有 core 变更入口统一调用 `handleCoreResponse`（同一 preedit 保留状态，变化才重排，空清空），鼠标选候选/commit/语音/reset/deactivate/Command 快捷键正确失效旧 session；plain Tab 有 suggestion 时优先采用，否则透传 Rime。
- 双盲 review（正确性/契约 + 产品/UX）修复：鼠标点击后旧 AI pill/session 残留、双拼键位被当全拼（M1b 显式仅 Full，双拼转全拼留 M2）、方向键/网格/标点误重发 LLM、设置草稿未校验/关闭后仍生效、hidden panel 盲插、pill 位置翻转/hover/tooltip、stream delta 主线程 hop。
- 验证：`swift test` 97 tests / 0 failures（84+13）；`swift build`；Rust `chime-llm` 17 / FFI llm 14 / clippy / fmt 通过；真实端点 sync convert-pinyin `ni'hao'shi'jie` → `你好世界`（CLI 冒烟，2.44s，key 未打印）。
- 已知边界：current pinyin combination 的左上下文读依赖 `safeReadSurroundingContext`（debounce 后一次同步 IPC；慢宿主可能延迟，待真机/性能验证）；双拼方案 M1b 静默禁用；M1b 与 M1a 新包真机 UI 交互、真实 SSE 取消/迟到、跨宿主 marked text 清理均待解锁后补测。
- 评审后补修（2026-12-24）：AI 整句采用提交不再先发空 `setMarkedText("")`，改为 `commitComposition` → `insertText(replacementRange: NSNotFound)` → 清 bridge `hadMarkedPreedit`，与标准提交路径一致，避免 Chromium 将空标记视为取消或增加撤销步（`ClientInput.swift` 注释依据）；补修后 Swift 97 tests 仍 0 failures。

## 安装状态与回滚说明（2026-12-24；为解锁后真机验证覆盖）

- 当前 `~/Library/Input Methods/Chime.app` 为最新 M2d 构建（2026-12-24 12:52:55 安装，二进制 SHA-256 `7ae3b3c7…` 与 `dist/Chime.app` 一致，PID 47481 运行中）；当前输入源为 `app.tyrchen.inputmethod.Chime.Pinyin`，`config.toml` scheme 已恢复 `full`（demo 临时切小鹤后已恢复）。
- 覆盖原因：总体目标原要求不覆盖已安装 App，但为解锁后直接在真机验证 M1a（Option+Return 胶囊/流式）与 M1b（自动整句 Tab 上屏），经前序授权保留最新构建安装；官方 `v0.43.1` 与 M0 备份均在 `~/Library/Application Support/Chime/backups/`，可一键回滚：
  `ditto "$HOME/Library/Application Support/Chime/backups/Chime-v0.43.1-official-20261224.app" "$HOME/Library/Input Methods/Chime.app"`（重启 Chime 即可）。
- 真实配置未改：`config.toml`（1484 bytes，mtime `2026-12-23 23:23:38`）与 `llm.toml`（0600，215 bytes，mtime `2026-12-24 01:18:19`，key 未打印）均未被本次构建/安装修改。

## M2a 实施结果（2026-12-24，observed；真机 UI 待补测）

- 新增 `LLMTextDiff.swift`（中文字符/英文词 token 的有界 LCS diff，公共前后缀裁剪、1200 token 上限回退普通文本，equal/insert/delete 合并与属性样式）和 `LLMAlternativeStore.swift`（内存 LRU 备选缓存、newest-first、去重、4/键 24 键、生成配置签名 key，不含 api_key；exclusionInstruction 编号列表截断/去重）。
- `LLMRewriteController`：同 key 再次触发直接展示缓存结果；`换一个`/动作热键循环缓存备选，耗尽后请求新备选；新增 ABI `chime_llm_apply_with_extra` / `chime_llm_apply_stream_with_extra` / `chime_llm_convert_pinyin_with_extra` / `chime_llm_convert_pinyin_stream_with_extra`，extra_instruction 独立追加到任务默认/用户 instruction 之后（不覆盖 polish 默认、translate 方向、summarize 约束），convert 也可带排除说明；流式 running 取消旧请求重排，非流式 running 切换 no-op 防堆积；attempt/requestID 迟到丢弃。
- 面板：完成态 `⇄ 换一个`/失败 `点击 重试`，instruction 显示 `备选 i/n`，生成/失败重置计数；完成态 polish/rewrite 内联 diff（insert 绿色+浅绿底、delete 红色删除线），流式/错误/占位普通文本，超长回退；备选显示滚动到开头；预览热键分支先关闭动作胶囊；保留 M1a/M1b 旧行为。
- 双盲 review（2 路）修复：Polish/Convert 丢弃排除说明、Translate/Summarize 默认指令被覆盖、备选计数错误态残留、非流式取消堆积、缓存命中长文滚到底、胶囊叠加等；验证：`cargo test -p chime-llm` 18、`cargo test -p chime-ffi --lib llm` 17、`swift test` 120（0 failures）、`cargo check/clippy/fmt`、`swift build`、`make swift-build` 通过。
- 未覆盖：真机 diff 颜色/长文滚动/热键循环/按钮点击/真实 endpoint 备选请求待解锁补测；失败后旧备选可回退 UI、转换上下文、Keychain、多 provider、双拼自动候选仍待 M2 后续。

## M2b1 实施结果（2026-12-24，observed；真机 UI 待补测）

- Core：`EngineResponse` 新增 `pinyin_text`（Full=formatted preedit；Xiaohe/Ziranma/Microsoft best-effort 还原全拼；`partial_prefix` 拼接）与 `pinyin_complete`（双拼奇数尾键不完整）；`full_pinyin_for_ai` 复用 code-switch 判定保留 `chrome`/`useEffect` raw，完整按键对优先更长规范音节（`lo`→`luo`），奇数尾键不补全；Full 复用已有 segmented 结果避免重复计算；标点提交同步清字段。Core 56 tests 通过。
- Swift：`ChimeResponse` 新增 `pinyin_text`/`pinyin_complete`（旧 JSON fallback `preedit_text`/true）；`AIWholeSentenceController` 移除 Full-only 门控，用 full pinyin 阈值/请求，保存 full+raw，`raw-first` context stripping（修零声母残留），generation/final/accept 同时校验 full/raw/complete；`ChimeInputController`/`ChimeBridge` 传入；设置文案改为“自动拼音最少全拼字母数”并加说明。Swift 123 tests / 0 failures。
- 双盲 review（2 路）修复：`lo` 歧义选长音节、英文/代码误展开、奇数尾键误补全/提前触发、raw-first 上下文、测试语义失真；`cargo test -p chime-core` 56、`cargo test -p chime-llm` 18、`cargo test -p chime-ffi --lib llm` 17、`swift test` 123、core/FFI/clippy/fmt/check、`swift build`、`make swift-build` 均通过。
- 已知边界：双拼全拼还原为 best-effort（歧义对取更长规范音节，无 apostrophe 时仍可能忽略引擎实际最短分词/简拼；未完成单键不触发）；锁屏无真机 Xiaohe/Ziranma/Microsoft 输入、pill/Tab/取消/上下文手测；转换上下文、Keychain、多 provider profile 仍待 M2 后续。

## M2c 实施结果（2026-12-24，observed；真机迁移与 runtime-key AI 冒烟通过）

- Keychain：Swift Security framework 封装 `LLMKeychainStore`（service `app.tyrchen.inputmethod.Chime.llm`，account=profile UUID，`kSecAttrAccessibleAfterFirstUnlock`）；真实迁移把原 `llm.toml` 明文 key 写入 Keychain，并重写 `llm.toml` 为 `api_key = ""` + `keychain_account = E2314DA9-…`；`llm_profiles.json` 0600 生成（383 bytes，无 key）；备份 `~/Library/Application Support/Chime/backups/llm-pre-m2c-20261224-112721.toml`。
- 多 provider profile：`LLMProviderProfile`/`LLMProfilesDocument`、`LLMProfilesStore`（原子写 0600、损坏备份 `.corrupt-<timestamp>`、迁移/回退/重试）；`LLMSettingsStore` 新增 profiles/activeProfileID/activeProfileName、select/duplicate/delete、切换前自动保存有效草稿、缺 Key 方案可切换后补填、名称去重、记录回滚、runtime key 同步；Settings AI 区新增配置方案 Picker/复制/删除确认/方案名称与 Keychain 说明，busy 禁用字段。
- Rust：`LlmConfig.keychain_account`；`lookup_keychain_secret`（`/usr/bin/security` + 2s 超时 + 清晰 Keychain 错误）；FFI `chime_llm_set_runtime_api_key(api_key, config_path)` 进程内按 path 覆盖，runtime 优先于 inline/Keychain；错误脱敏覆盖 runtime/inline/Keychain，runtime 非空时不再 spawn security；save 空 key+account 用 runtime/lookup 校验但落盘保留空 key+account。
- 验证：`cargo test -p chime-core`（core tests 基线）、`cargo test -p chime-llm` 24、`cargo test -p chime-ffi --lib llm` 22、`swift test` 151（0 failures）、clippy/fmt/check、`swift build`、`make swift-build` 通过；真实 app 迁移后无 SecurityAgent 提示，真机 TextEdit 触发润色请求成功（543ms，日志 `AI polish completed`），真实 CLI Keychain fallback 用临时 `-A` item 冒烟 `ni'hao` → `你好` 后清理；临时项已清理，配置备份保留。
- 已知边界：CLI 独立进程通过 `/usr/bin/security` 读取 Swift 创建的 Keychain item 首次可能触发系统授权提示（App 内走 runtime key 不触发；`security` 查询已加 2s 超时）；多 provider 设置 UI 的 Picker 切换/复制/删除确认/名称编辑仅 headless/逻辑测试，未真机逐一操作；损坏 profiles/Keychain 拒绝等异常 UI 未真机验证；旧 app 回滚不认识空 api_key+keychain_account（回滚需用备份 llm.toml）。

## M2d 实施结果（2026-12-24，observed；真机 demo 已执行）

- 融合三路并行设计（SmartPinyinArchitect/brain + SmartPinyinProduct/task + SmartPinyinScout/scout）后实现：
  - Core：`EngineResponse.ai_input: Option<AiPinyinInput>`，含 raw/scheme/partial_prefix/pinyin/terminal/complete/pinyin_letters/token_count/shorthand/shorthand_tokens/mixed/likely_english/has_cjk_candidate/fuzzy_enabled/tokens/hints；Full 简拼/混合简拼 token、双拼 mask/单键声母/trailing_initial、`v`/键面簇修复、模糊 hints、英文/code 保留、双拼 likely_english 降误报；旧 `pinyin_text/pinyin_complete` 保留。
  - LLM/FFI：`PINYIN_CANDIDATES_SYSTEM_PROMPT` + `convert_pinyin_candidates_stream_with_cancel`（line-first lenient parser，编号/围栏/引号/JSON array|object、去重、cap3、500 字符、空 JSON→Empty、时间/比例数字前缀保护；候选请求最小 max_tokens 1024 以防 reasoning 吃掉输出）；新 ABI `chime_llm_convert_pinyin_candidates_stream` final `{"candidates":[...]}`，取消/final-once/runtime key/错误脱敏复用；旧 convert 路径不变。
  - Swift：`AIPinyinInputDTO`/`ChimeResponse.ai_input`；structured policy（全拼普通 min_chars+token>=2；简拼/纯声母 letters>=3+token>=2；trailing_initial +150ms；trailing_incomplete/likely_english/无 CJK/单字母抑制；mixed 放行）；`AIWholeSentenceController` 多候选 tracker/cycle/select/accept，点击/动作热键切换（修复 cycle 被 voiceConsumed clear 的真机 bug）；`CandidatePanel` 单行当前候选 + `‹ 1/N ›`（28pt 热区、无障碍 role/label/press、仅候选文本点击采纳、箭头/计数独立、宽度按屏宽限幅、网格展开隐藏保留状态）；输入法菜单加 `AI 配置方案` 子菜单；配置异步加载期间 6s 重试，避免首次按键丢 AI。
  - Keychain：`SecurityKeychainBackend` 查询加 `kSecUseAuthenticationUIFail`（注意：该选项对 legacy login keychain 的解锁/ACL 弹窗并不总生效；同二进制创建的新 item 可无提示读取，ad-hoc 重建后旧 item 仍可能触发 SecurityAgent，应优先用解锁后的 Keychain 或临时明文 fallback）；真实迁移在新的 M2d 账号上无提示完成（llm.toml 335 bytes 0600 `api_key=""` + `keychain_account=8D8E2666-…`；llm_profiles.json 383 bytes 0600；旧配置/备份保留）。
- 双盲 review（正确性 + 产品 UX + 测试 worker）修复：双拼 v/簇误判英文、Full 混代码触发、空 JSON fallback、双拼 terminal 错误、网格/隐藏热键吞键、数字前缀误剥、点击误采纳/无障碍/热区、当前 profile 菜单重选清候选、混合/上下文/fallback 等；测试总览 core 60 / chime-llm 27 / FFI llm 26 / Swift 179（0 failures），clippy/fmt/check、swift build、release bundle 构建通过。
- 真机 demo（TextEdit + 真实 endpoint + OCR/AX，未打印 key）：
  - 全拼简拼/纯声母 `nhsj`：候选栏保留 Rime 候选，AI 行 `1/3`；动作热键 `Option+Return` 循环 `1/3 → 2/3 → 3/3`（候选文本变化）、`Tab` 采用当前并单次上屏、`Cmd+Z` 撤销回空；最终构建上首次输入即出现 `1/3`，无 SecurityAgent 提示。
  - 模糊 `zongguo`：Rime 提示“中国”（Fuzzy），AI 候选 `中国发展速度令人惊叹。`（1/3）。
  - 混拼简拼 `nihaosj`：AI 候选 `你好，世界！`（1/3）；混合代码 `nihaochrome`：AI 候选 `你好 Chrome`（1/3）。
  - 小鹤双拼（临时 config `scheme=xiaohe` 后恢复）：`vsgo` → Rime 中国，AI 候选 `中国是一个历史悠久的国家。`（1/3，Tab 采用可用）。
  - 物理 Keychain 重新迁移（新 profile 账号 `8D8E2666-…`）无提示完成；保留回滚证据备份 `llm-pre-m2c-20261224-112721.toml`、`llm-m2c-keychain-20261224-122825.toml`、`config-pre-m2d-20261224-122129.toml`（临时 demo backups 已清理）。
- 已知边界：上述模糊/多候选/混合 demo 已在本机真机跑通；多候选仅由单次请求生成最多 3 条，真实模型偶尔输出不足 3 条或重复（已解析去重）；显式“换一批”/provider 多模型对比仍属后续；小鹤 demo 依赖临时切 scheme；ad-hoc 重建后旧 Keychain item ACL 可能提示（`kSecUseAuthenticationUIFail` 对 legacy login keychain 解锁/ACL 弹窗不总生效；同二进制新 item/明文回退可用）；待跨宿主/暗色/窄屏真机回归。
- 待确认/后续清理：本轮多次 fresh migration 在同一 Keychain service `app.tyrchen.inputmethod.Chime.llm` 下留下了历史 account（已见 E2314DA9…、052F2769…、DC918119…、07A48470… 等，最终生效 `8D8E2666-…`）；无害但 Keychain Access 可见重复项。待 Keychain 解锁后清理旧 account（不要在锁定时执行以免再弹 SecurityAgent）：`security delete-generic-password -s app.tyrchen.inputmethod.Chime.llm -a <旧 account>`。

## M2e 实施结果（2026-12-24，observed；真机 demo 已执行）

- Core/decoder：Full 保留既有单音节 swap/neighbor/repeat，新增 `rescue_full_transposition_candidates`：
  单字母相邻 swap 探测（去撇号探测但 `consumed_bytes` 保留原 raw 长度）、独立 DP segmenter（允许每 token 一个本地 typo、支持 `lue/nue`、不依赖 UI `format_segmented_preedit` 的 code-switch early return、裸 `m/n/ng` 仅整串生效）、3+ 段 lexicon 短语 DP、UserStore 个性化 delta + 只补缺不覆盖已有候选。
- 双拼：新增 pair-swap TypoCorrected 边（`lu`→`ul` 双、`lupb` 双拼；微软 `;x` 支持 `;`）；对 swapped pair 后紧跟单键尾声母（`inh`→你好）局部补 trailing-initial 边，不改变常规 `shuangpin_initial_mask`（避免现有 omitted-final 测试回归）；populate 单字 typo 过滤改为 scheme-aware，Shuangpin 不再误伤罕见单字（`;x`→兴）。
- AI：`build_ai_pinyin_input` 在顶层 hint 为 TypoCorrected 时用相同相邻 swap 探测并校验 lexicon surface，修正 Full `pinyin`/`tokens`（`womne`→`wo'men`）与 Shuangpin metadata（`lu'pb`→`shuang'pin`，token raw 保持原键 `lu`/`pb`），消除 LLM 元数据自相矛盾；candidates prompt 明确 rank-1 TypoCorrected 覆盖仍显示 pre-swap 键的 `meta.pinyin/meta.tokens`；Swift `hasTypoCorrectedEvidence` 只看 top hint，typoOK 要求 letters>=5 && tokens>=2（避免 `nihao`、`wifi`、`name` 误触发）。
- 双盲 review（Rust + 产品 UX）后修复：3+ 词段 DP、双拼 pair-swap+trailing initial、微软 `;`、撇号输入、`lue/nue`、独立 segmenter、UserStore 合并、top-hint/英文误触发、Shuangpin metadata 冲突。
- 验证：decoder 25 / core 60 / llm 27 / ffi-llm 26 / Swift 180 全绿；clippy（decoder/phonetics/core/llm/ffi `-D warnings`）、`cargo +nightly fmt --all --check`、release bundle 构建通过。
- 真机 demo（TextEdit + 真实 endpoint + AX，未打印 key；Config 全程 `scheme=full`，临时小鹤验证后已恢复）：
  - `womne`：Rime 候选 `1. 我们`；AI 行 `1/3 我们。`；`Option+Return` 轮播到 `2/3 我闷。`；`Tab` 采用上屏 `我闷。`；`Cmd+Z` 撤销。
  - `nhiao`（preedit 显示 `nh'iao`）：Rime `1. 你好` + AI 行 `1/3 你好。`；撇号输入 `nh'iao`/`nhi'ao` CLI 亦恢复 `你好` TypoCorrected。
  - 小鹤双拼（临时 `scheme=xiaohe` 后恢复）：`lupb` 真机显示原始 pair 读音候选（卢频/陆平），双拼 pair-swap 候选在核心 probe 中为 `双拼` TypoCorrected 但被完整词典精确/模糊同音排序压到后面；小鹤/微软 `lu`→双、`inh`→你好、`;x`→兴 由单元/CLI 验证。
  - 真实 endpoint probe：`womne` 的完整 meta + 修正 pinyin `wo'men` 3/3 成功返回候选；`nh'iao`/`womne` 真机 `ai_input` 顶层 hint 均为 TypoCorrected，`pinyin_text` 已修正。
- 已知边界：双拼精确/模糊同音词可压过 pair-swap（`lupb` 完整词典下 top hint 非 TypoCorrected，AI typoOK 不触发）；跨音节 rescue 每次只探测一个相邻 swap（其余本地 swap 可由 DP 吸收）；`jintiawnomne` 等跨音节+本地组合已覆盖但多个跨音节 swap 未覆盖。
- 待确认/后续清理：本轮多次 fresh migration 在 Keychain service `app.tyrchen.inputmethod.Chime.llm` 留下历史 account（E2314DA9…、052F2769…、DC918119…、07A48470…、40FCD323…、8D8E2666…、906929FF…、33E77D76… 等，最终生效 `B1B477D7-40B7-4A49-BC81-9D72FD2C4AC1`）；无害，解锁 Keychain 后用 `security delete-generic-password -s app.tyrchen.inputmethod.Chime.llm -a <旧 account>` 清理，勿删当前 account。

## M3a 阶段性结果（2026-12-24，observed；未完成全宿主矩阵/签名）

- 脱敏 AI 诊断：`ChimeDiagnostics` 新增 `recentAIEvents`（max 30）/`recordAIEvent(kind:fields:)`/`recentAIEventLines()`，字段只允许 `[A-Za-z0-9._:-]`，任何非允许字符（空格/CJK/标点）整体回退 `-`，截断 48；`buildDiagnosticSummary` 输出 `AI Events` 与最近 8 条；Settings 复制诊断/反馈自动包含。
- 事件埋点：`AIWholeSentenceController` 新增 `os.Logger` category `ai-auto` 与脱敏事件（start_failed/final/cancelled，含 status/outcome/reason/candidates/elapsed_ms/letters/tokens/hint；不记文本/pinyin/key；取消在 `clear()`/generation bump 前记录）；`LLMRewriteController` 记录 action 的 cached/ok/error/cancelled（task/status/elapsed_ms/alternatives/reason）；`ChimeDiagnostics.classifyFailureReason` 将错误映射为 timeout/config/network/parse/empty/api/cancelled/error。
- 测试：`DiagnosticsTests` 覆盖非允许字符回退、截断、30 条环、最近 8 条 summary、错误分类；Swift 全量 **183 tests / 0 failures**（新增 coreResponseAction 配置加载期 reschedule 单测）。
- 性能基线（release `ChimeEngine::with_data_dir` 实际 support dir；normal+typo 共 243 次按键）：**mean 0.47ms / p50 0.28ms / p95 1.45ms / p99 2.09ms / max 4.10ms**；进程自动测量的 peak memory footprint 约 503 MB、max RSS 843 MB（mmap/资源加载口径，仅记录基线，暂不作硬门禁）。真实 endpoint 候选 probe 3/3 成功（0.8–3.6s）。
- 真机冒烟（TextEdit + Terminal + Safari，AX 实测）：`womne`/`nhiao` 选出正确 TypoCorrected 候选，AI 行显示 `我们。`/`你好。`；Terminal 同样显示 `你好` + AI `1/3`；Safari 本地 contenteditable `womne` → 候选 `1. 我们` + AI `1/3 我们走吧。`。VS Code 因首次启动 Release Notes/WeChat 抢焦点未完成，Chrome/Notes/微信/飞书仍待测。
- 回滚与恢复：工作构建 `c222d4e4…`（commit `1417bbc` 经签名后 SHA）及迁移态配置已备份至 `backups/Chime-M3a-20261224.app`、`backups/config-m3a-20261224.toml`、`backups/llm-m3a-migrated-20261224.toml`、`backups/llm_profiles-m3a-migrated-20261224.json`。若新构建导致 Keychain/SecurityAgent 或输入异常：停 Chime → 用备份 app 覆盖 `~/Library/Input Methods/Chime.app` → 恢复对应配置 → 启动 → 切到 Chime 触发迁移/验证 `nihao` 与 `womne` AI → 切回 ABC。当前恢复后 active Keychain account `0590628B-…`；历史 account 待清理。
- 签名/公证：本机 `security find-identity -v -p codesigning` 返回 **0 valid identities**，Developer ID/公证 blocked；当前仍为 ad-hoc 签名，更新后可能触发 Keychain ACL 提示（以备份恢复/迁移规避）。
- 首键 AI 丢失修复：`AIWholeSentencePolicy.coreResponseAction` 新增 `configLoaded` 参数；配置尚未加载时对非空 preedit 返回 `.reschedule` 而非 `.clear`，从而进入 `schedule` 的 configRetry（`ensureLoaded` + 6s 重试），不再吞掉 fresh launch/Keychain migration 后首个组合；新增 policy 单测。
- 已知未收口：Notes/Chrome/VS Code/微信/飞书与暗色/窄屏/大字号矩阵未跑；Developer ID/公证 blocked（0 identities）；历史 Keychain account 清理未做。当前安装的是已验证 `c222d4e4…`（`1417bbc`）；`db17253` 首键配置加载修复已在 `main`，待下次构建安装。
- 待确认/后续清理：本轮 fresh migration 继续新增历史 account（当前 active 以 `llm.toml` 为准；历史 E2314DA9/052F2769/DC918119/07A48470/40FCD323/8D8E2666/906929FF/33E77D76/B1B477D7 等），解锁 Keychain 后用 `security delete-generic-password -s app.tyrchen.inputmethod.Chime.llm -a <旧 account>` 清理，勿删当前。

## M3b 短词补充召回（2026-12-24，observed；代码/测试 + endpoint probe）

- 背景：截图 `fan'chuang` 想打“帆船”，本地候选为翻窗/方窗/焊穿…，AI 却给整句“他翻窗进了房间。”；根因是短词走整句预测且 `uan/uang` 近音召回缺失。
- 模式路由：`AIAutoMode`（`recall`/`sentence`），`AIWholeSentencePolicy.responseMode` 在 `input.tokens` 非空时按完整 token 数（含 English/code，不受 apostrophe 影响）≤3 判为召回，空时回退 `token_count`/preedit 音节数；`fan'chuang`（2 tokens）走 `✨ AI 召回`，`nihaoshijie`（4 tokens）保留 `✨ AI 整句`。
- LLM/FFI：新增 `PINYIN_RECALL_SYSTEM_PROMPT`、`build_pinyin_recall_messages`、`LlmClient::convert_pinyin_recall_stream_with_cancel`、`chime_llm_convert_pinyin_recall_stream`；prompt 约束只输出 1–4 字短词/短语、不扩句，显式支持 `an/ang`、`uan/uang` 等近音并避免复读 hints，给出 `fan'chuang` 可召 `帆船` 的示例；recall 最多取 5 条以抵消本地 hints 过滤，复用解析/去重/1024 reasoning 预算。
- Swift：`AIWholeSentenceController` 短词调用 recall FFI（请求 5）；`CandidatePanel` 支持 `✨ AI 召回`/`✨ AI 整句` 标签；recall 结果复用 parser `dedupeKey`（去空白/标点+小写）过滤本地 hints 后再 cap 3；Tab/点击/动作热键继续工作；诊断事件（含进行中取消）带 `mode`；上屏 toast 按模式显示。
- 验证：真实 endpoint recall probe `fan'chuang` 3/3 返回 `帆船`（首位，其余为翻船/翻窗/返厂）；`cargo test -p chime-llm` 28、`cargo test -p chime-ffi --lib llm` 27、Swift **187** 全绿；clippy/`cargo +nightly fmt --check` 通过。
- 真机：新构建安装触发 recall 请求（`ai-auto` log reason/mode 已埋点），首轮请求真实 endpoint 返回 `reason=empty`（14.9s），未捕获最终 `✨ AI 召回` 行；留待下次真机复测。已安装构建 `bafc528c…`（M3b 首版；最新去重/cap5/mixed 修复已入源码待下次构建），输入源已恢复 ABC，配置已迁移 Keychain。

## 本地训练 / Prompt 优化数据记录（2026-12-24，observed）

- 开关：Settings 已有 `record_training_samples`（SettingsWindow “记录本地打字训练样本”）；本轮已在本机 `config.toml` 设为 `true`，重启 Chime 生效。
- `typing_samples`（`~/Library/Application Support/Chime/user_store.db`）：记录 `left_context`、`raw_keys`、`committed_surface`、`app_bundle_id`、`created_secs`；普通 Rime 提交路径已有；本轮新增 `chime_record_ai_pinyin_commit`，AI 自动召回/整句被 `Tab`/点击/动作热键接受时也写入 raw→AI final，并更新用户 commit habits。
- `input_timeline`：普通/修复路径已有；本轮 AI 自动接受记录 `modality="ai_auto"`（`diff_old=raw_keys`, `text/diff_new=final`）；AI 动作应用时由 `LLMRewriteController.accept` 记录 `modality="ai_<task>"`（如 `ai_polish`/`ai_translate`，`diff_old=original`, `text/diff_new=final`）。
- 隐私与范围：仅本机 SQLite；不写 API key；包含输入/上屏文本/上下文/前台 app bundle ID；关闭开关即停止追加；可备份/删除 `user_store.db`。`typing_samples` 可供 `chime bench --replay` 与 `corpus-export`/LoRA 导出管线使用；AI 反馈可用 SQL 或后续导出工具分析。
- 验证：`test_ai_training_commit_records_typing_sample_and_action_timeline`（core）覆盖样本/timeline；Swift 187 tests 通过；最终构建待真机确认 AI 接受落库。

## 上游 v0.44.0 代码修复合并（2026-12-25，observed；仅源码合并，未重装）

- 上游 `v0.44.0` 含 3 个提交；本轮合并 `46dee90`（#118 Caps Lock 无冲突切换 + 菜单栏英文徽章）与 `073c48b`（#115 双拼模糊前置展开、#116 日期快捷候选稳定、#117 切回自动中文开关）；后续已 cherry-pick release commit `a338590` 并设置自研组合版本，见下一节。
- 冲突解决：唯一冲突在 `macos/Sources/ChimeIME/ChimeBridge.swift`（新配置 DTO 字段、全局/本地事件监听重构、Caps Lock 分支）；保留自研 `ChimeResponse` 扩展、AI 配置字段与训练记录/诊断调用，同时接入上游新字段与 Caps Lock 逻辑。其余 Rust/Swift 文件自动合并。
- 语义核对：decoder 自动合并后同时保留上游 `expand_shuangpin_pair_with_fuzzy`/`shuangpin_initial_mask_with_fuzzy` 与自研 M2e pair-swap/rescue/phrase candidate 逻辑；core 两处 `datetime::strip_date_time_candidates` 已合入；`crates/phonetics/src/shuangpin.rs` 无自研冲突。
- 验证（observed）：`cargo +nightly fmt --all -- --check`、`cargo clippy -p chime-phonetics -p chime-decoder -p chime-core -p chime-llm -p chime-ffi --lib -- -D warnings` 通过；`cargo test -p chime-phonetics -p chime-decoder -p chime-core -p chime-llm -p chime-ffi --lib` 分别为 phonetics 12 / decoder 26 / core 63 / llm 28 / ffi 30，全通过；Swift `swift test` 190 tests 全通过。
- 验证注意：Swift 测试前需在 checkout 重新 `cargo build -p chime-ffi` 更新 `target/debug/libchime_ffi.a`，否则会链接旧 FFI 导致新增配置字段测试失败；从原 clone 复制的 `macos/.build` 可能含绝对 ModuleCache 路径，必要时清理后重跑。
- 未做/后续：后续已重建 release 并安装；早期内部标签 `ai.1`/`ai.0.1` 经用户要求统一改为 `our.0.1`，当前构建见下一节；Caps Lock/菜单栏徽章真机交互、双拼 fuzzy 真机、M2e 倒序与 AI 召回真机仍待补测。

## 自研版本与本地构建（2026-12-25，observed；当前 0.44.0-our.0.1，真机 UI 冒烟待补）

- 版本号规则：**官方基础版本 + 自研内部 SemVer**，格式为 `<upstream>-our.<internal-semver>`；自研内部版本从 **`0.1`** 开始递增（`0.2`、`0.3`……）。当前为 **`0.44.0-our.0.1`**（官方 0.44.0 + 自研内部 0.1）；前缀统一用 `our` 以覆盖后续非 AI 自研功能（早期 `ai.1`/`ai.0.1` 是临时命名，历史备份文件名保留 `ai`）。`CFBundleVersion` 当前为 `8301`（官方 0.44.0 的 83 × 100 + 内部 0.1 对应 01）。
- 元数据：cherry-pick 官方 release commit `a338590`（commit `3d52f09`）；`c5f487c` 设 `0.44.0-ai.1`，`27ca4d6` 改为 `0.44.0-ai.0.1`，`c5ce66b` 改为 **`0.44.0-our.0.1`** 并新增根目录 `CHANGELOG.md` 与 `AGENTS.md` 自研版本/变更日志规则。更新 `Cargo.toml` workspace + 10 个 chime-* 依赖（含 `chime-llm`）、`Cargo.lock`、`macos/Resources/Info.plist`、`ios/project.yml`。官方 README/站点/cask/`site/releases-manifest.json` 保留官方 0.44.0 上游发布数据；内置更新器按 `-` 截断比较，`0.44.0-our.0.1` 与官方 0.44.0 视为同一基础版本，不会被同版本官方包误判为更新。
- 验证（observed）：`cargo metadata` 各 workspace crate 显示 `0.44.0-our.0.1`；`cargo test -p chime-core -p chime-ffi --lib` 63 + 30 通过；Swift tests **190** 全通过（含 `testReleaseManifestAndBundleVersionsStayInLockstep`）；此前合并代码后的 phonetics 12 / decoder 26 / core 63 / llm 28 / ffi 30、fmt、目标 crate clippy 已通过。release `make swift-build` 成功，二进制内嵌 `0.44.0-our.0.1+c5ce66b`。
- 打包与安装：备份旧 `0.44.0-ai.1` app 到 `backups/Chime-v0.44.0-ai.1-20261225.app`（二进制 SHA-256 `9963bb5f…`）；用其资源 + 新 release 二进制 + 新 `Info.plist` 组装 `dist/Chime.app`，ad-hoc codesign `--verify --deep --strict` 通过；安装至 `~/Library/Input Methods/Chime.app`，确认 `CFBundleShortVersionString=0.44.0-our.0.1`、`CFBundleVersion=8301`、安装签名二进制 SHA-256 `72553741e109eb9bb3ebf444c812e0cf4d05c09e25aec553f9fe13c58d286abf`，进程启动（安装检查时 PID 53435）。
- 备份（保留）：此前 `Chime-v0.43.1-custom-20261225.app`（`29bafad0…`）、`Chime-v0.44.0-ai.1-20261225.app` 及 `config/llm/llm_profiles-pre-v0.44.0-ai.1-20261225.*`（历史命名）；安装前后用户配置未改。
- 已知真机现象/未覆盖：新 ad-hoc CDHash 访问旧 Keychain item 再次触发 SecurityAgent（需 login keychain 密码；本次未输入密码、未读取/打印 key），需用户点击 **Always Allow** 后补测真实 endpoint AI；Caps Lock/菜单栏英文徽章、双拼 fuzzy/日期候选、M2e 倒序与 AI 召回真机 UI 待补测。自研变更日志维护于根目录 `CHANGELOG.md`。

### 真机补测（2026-12-25，observed；0.44.0-our.0.1）

- 日期快捷（#116）：全拼 `rq` 候选面板显示 `1. 日期`、`2. 2026-12-25`、`3. 2026年12月25日`、`4. 2026/12/25`，等待 900ms 后候选仍保持。
- 自研 M2e / AI 召回：`womne` 首项 `我们`，并出现 `✨ AI 召回`（1/3），Tab 采用当前 AI 候选得到 `我闷`；`nhiao` 首项 `你好`，空格提交 `你好`。
- 自动整句：`nihaoshijie` 出现 `✨ AI 整句`（1/3 `你好世界`），Tab 提交 `你好世界`；release CLI `chime llm convert-pinyin --text nihaoshijie` 在真实 Keychain + `llm.toml` endpoint 下返回 `你好世界`。
- 双拼模糊（#115）：临时将 `scheme` 切为 `xiaohe` 并重启（测试后恢复 `full` + `single_letter_shortcuts=true`，当前配置 SHA-256 与备份一致）。`vsgo` → `中国` 证明方案生效；`single_letter_shortcuts=true` 时 `fl` top9 被 `l` 单字母候选占满；关闭单字母后 `fl` 出现 `黄`（#7）/`还`/`换`，`sl` 出现 `双`（#9），`lf` 翻页/展开可见 `人`/`能`/`任`/`仍`，`db` 的 `定` 未进 top9。全量词典 + 个性化排序把模糊候选压后（上游最小词典单测通过），功能存在但排序体验待优化。
- Caps Lock / 菜单栏英文徽章（#118）：临时设 `english_toggle_key="caps_lock"`（已恢复 `both_shift`）；通过 IOHID 置硬件 Caps 状态并发送 `flagsChanged` 模拟物理按键：Chime 清除硬件 Caps（hw off）、切到 inline English（输入 `abc` 直出、无候选面板），System Events 读到菜单栏 status item tooltip `Chime 当前处于英文输入模式（按 Caps Lock 或点击切回中文）`；再次触发后恢复中文，`nihao` → 候选 `你好`，status item 消失。
- 仍未完成：物理键盘 Caps Lock 按键本身（本轮用 IOHID+flagsChanged 模拟）；其余列出的真机项已补测。

## 0.44.0-our.0.2 双拼排序与免弹窗热修（2026-12-25，observed；已安装）

- 版本：`0.44.0-our.0.2`，`CFBundleVersion=8302`；代码提交包含 `0284b2f`、`ca32c0e`、`9f3ad86`、`16ed990`、`7bd6e0e`、`d78441a`、`f90bf30`；已安装并 ad-hoc 签名校验通过。
- 双拼模糊排序：新增 `prioritize_shuangpin_pair_candidates`，在 decoder finalize、sync rerank、async Stage-2、Route-A/tier2 merge 和最终 `build_snapshot` 前统一保证两键完整双拼对的 `Exact/Fuzzy`（含低分 tail Fuzzy）优先于缩写/单字母/CodeSwitch/换键候选；Route-A merge 保留 Stage-1 `Fuzzy` 来源并使用 fuzzy-aware 缩写判定，排除 `-24` 穷举 Exact 尾部以保留 M2e 换键行为。
- 真机验证（xiaohe + classic fuzzy，测试后已恢复用户 `full` 配置）：`fl` → `黄/还/换/分类/fl/法律/FL/Fl/法兰`（黄 #1）；`db` → `顶/丁/钉/订/盯/定/...`（定可见）；此前 `fl` 被 `分类/fl/法律/.../黄#7` 压后的现象消失。
- Caps Lock / Karabiner：当前用户 Karabiner 配置将物理 Caps Lock 映射为 RightCmd+RightOpt；Chime `english_toggle_key="caps_lock"` 依赖 keyCode 0x39 的 `flagsChanged`，物理键不会触发；如需使用 Caps Lock 切中英，需调整 Karabiner 映射或在 Chime 使用其他切换键。用户配置当前为 `both_shift`。
- 免 Keychain 弹窗：Login Keychain 锁定/ACL 及每次 ad-hoc 新 CDHash 会导致 Chime 访问 `app.tyrchen.inputmethod.Chime.llm` 弹 SecurityAgent。已将本机 `llm.toml` 切为 0600 inline key（备份 `backups/llm-pre-inline-20261225.toml`），并修改 Swift `LLMProfilesBootstrapper`/`primeRuntimeKeyBeforeFetch`：inline key 与 active profile 匹配时跳过 Keychain 读取与写回；Rust `LlmConfig` 亦优先 inline。重启与输入验证无 SecurityAgent。注意：若之后在 Settings 保存方案，可能重新写入 Keychain/materialize 空 key。
- 验证：Rust core 64 / decoder 27 / ffi 30 / llm 28 / phonetics 12；Swift 191（含新增 inline-key 与 lockstep 测试）；用户 `config.toml` 已恢复为 `scheme="full"`、`english_toggle_key="both_shift"`、`single_letter_shortcuts=false`，SHA-256 与用户测试前备份一致。

## 0.44.0-our.0.3 彻底移除 Keychain（2026-12-25，observed；已安装）

- 版本：`0.44.0-our.0.3`，`CFBundleVersion=8303`；commit `6f2de38`（push 到 `origin/our/main`）；已安装 `~/Library/Input Methods/Chime.app`，ad-hoc 签名校验通过，二进制 SHA-256 `a613ebceab5c03ad7f82213c01df749e45a547db283ebf0b62e376eb41e4b444`。
- 实现：彻底删除 Rust `KEYCHAIN_SERVICE` / `keychain_account` / `load_with_lookup` / `lookup_keychain_secret` / `/usr/bin/security` 子进程与错误提示；彻底删除 Swift `SecurityKeychainBackend` / `LLMKeychainStore` / `LLMKeychainReadResult` / `SecItem*` / `import Security`。`llm.toml`（0600）保存 active 方案 inline `api_key`；`llm_profiles.json`（0600）中每个 `LLMProviderProfile` 保存 `api_key`；bootstrap 对旧 profiles 缺失 key 自动采纳 `llm.toml` inline key 并回写，Rust 忽略旧 `keychain_account` 字段。设置页保存/切换/复制/删除方案只读写两个明文文件；失败回滚恢复 profiles 文件与上一次 runtime key。
- 验证（observed）：`cargo +nightly fmt --all -- --check` 通过；`cargo clippy -p chime-llm -p chime-ffi -p chime-core -p chime-decoder --lib -- -D warnings` 通过；Rust lib tests phonetics 12 / decoder 27 / core 64 / llm 23 / ffi 30 全通过；Swift tests **171** 全通过（新增/重写 `LLMProfilesStoreTests` 9 项覆盖 inline key bootstrap、profiles round-trip/0600、切换/复制/删除、保存失败回滚与 legacy 兼容）；release CLI `chime llm convert-pinyin --text nihaoshijie` 返回 `你好世界`（真实 endpoint + inline key）。
- 真机迁移：启动 `0.44.0-our.0.3` 并在 TextEdit 输入后，`llm.toml` 自动去掉 `keychain_account` 且保留 inline key（59 bytes），`llm_profiles.json` active profile `默认配置` 写入 `api_key`（59 bytes），两文件权限均 `0600`；全程无 SecurityAgent 弹窗；用户 `config.toml` 保持 `scheme="full"`、`english_toggle_key="both_shift"`、`single_letter_shortcuts=false`。迁移前备份保留在 `backups/llm-pre-no-keychain-20261225.toml` 与 `backups/llm_profiles-pre-no-keychain-20261225.json`；旧 App 备份 `backups/Chime-v0.44.0-our.0.2-20261225.app`。
- 清理：曾用于 service `app.tyrchen.inputmethod.Chime.llm` 的 17 个旧 Keychain item 已通过 `security delete-generic-password` 逐项删除（含 `E2314DA9…`、`0590628B…`、`76569F63…` 等全部历史 account）；复查 `security find-generic-password -s app.tyrchen.inputmethod.Chime.llm` 无 item，全程无 SecurityAgent。M2c 历史 Keychain 设计由本节取代。

## 后续待办

- 已安装 `0.44.0-our.0.1`（官方 0.44.0 基础 + 自研内部 SemVer 0.1）；待用户批准新 CDHash 的 Keychain 权限并补做 Caps Lock/菜单栏徽章/双拼 fuzzy/日期候选/M2e/AI 真机验证；恢复备份见上节；后续自研版本按 `0.2` 递增并同步更新根目录 `CHANGELOG.md`。
- 真机已补测 M1a/M1b/M2a/M2b1/M2d 主交互（Option+Return 胶囊/流式预览/备选循环/Enter 替换/Cmd+Z/Esc；`nihaoshijie` 自动整句 Tab；`nhsj` 多候选 `1/3→3/3` 切换/Tab/撤销；模糊 `zongguo`、混拼 `nihaosj`、混代码 `nihaochrome`、小鹤 `vsgo`）；仍待补测：M2a diff 颜色视觉、设置页多方案 Picker/复制/删除确认/名称编辑/损坏恢复、跨宿主（Chrome/Notes/Terminal）与暗色/窄屏视觉。
- M2 补真实认证宿主回归与性能优化。
- M2 引入润色风格/解释模式、个人记忆、增量转换与更多识别能力；语音/多宿主深度打磨。
- 引入更多识别/上下文能力，持续对标 UnimeType 产品特性。
- M2d/M2e 后续：真实模型多候选质量评估/显式换一批、跨宿主/暗色/窄屏/双拼多方案真机回归、Keychain 全应用 ACL/自动更新权限策略；Shuangpin 同音歧义时评估是否扩大 TypoCorrected hint 选择（需避免 `nihao` 误触发）。
- M3a 已阶段性落地（脱敏 AI 诊断/性能基线/TextEdit+Terminal 冒烟，见上）；剩余：真机宿主矩阵（Notes/Safari/Chrome/VS Code/微信/飞书、暗色/窄屏/大字号）+ AI 延迟/空响应率门禁 + fresh launch 首 typo AI 偶发丢失 + Developer ID/公证与 Keychain 残留清理/回滚文档；随后 M3b UI 轮询与 M4 增量转换/个人记忆。
