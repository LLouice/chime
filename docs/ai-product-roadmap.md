# Chime AI / UnimeType 替代能力产品路线图

时间：2026-12-24
状态：M0 真机闭环完成；M1 进行中

## 产品定位

Chime 已经拥有成熟、低延迟的中文拼音输入底座（Rime/神经拼音、候选栏、个人词库、离线语音、主题与热键）。我们不需要重造输入法，而是把 LLM 做成**无感融入输入过程的 AI 能力层**：

- 默认输入路径零阻塞、零强制改变；普通拼音/候选/语音/离线 rewrite 不受影响。
- 常用 AI 能力不藏在多级菜单里：输入时自动出现可一键采用的整句候选；选中文本或当前句子用**一个快捷键**呼出动作胶囊。
- 所有改写/转换结果可预览、可取消、可撤销；等待期间继续打字绝不覆盖新内容。
- 参考 UnimeType 产品特性（只借鉴产品交互，不依赖其闭源代码）：转换、换一个、润色风格、解释、剪贴板解释、末尾增量转换、个人记忆、防覆盖保护；Chime 额外发挥本地 Rime/候选栏/语音和离线能力。

外部产品对照（2026-12-24 读取官方文档 https://unimetype.com/zh/docs/actions）：
- UnimeType 强调“平时不改字母，按动作键才处理当前句”；Mac/Linux 可用 `Caps Lock` 或自定义 `Option+Return` 触发；动作菜单 `1/2/3` 选 Convert/Polish/Explain；支持换一个、解释只读、剪贴板解释、个人词库、末尾续写增量转换、输入框变化自动放弃。

## 交互设计原则（PM + 挑剔用户视角）

1. **先给候选，不抢输入**：AI 整句转换在候选栏/灰字里出现，默认 Rime Top-1 与 Space 语义不变；只有用户按 Tab/点击才采用。
2. **一次触发，不翻菜单**：`Option+Return`（可配置）在任何输入框呼出 AI 动作胶囊；选择文本处理选区，否则处理光标所在当前句；动作直接数字/字母键选择。
3. **自动融入**：拼音输入停顿后自动生成整句 AI 候选（可关闭/调延迟），不需要切模式、不需要找菜单；继续输入立即取消旧请求。
4. **可预期、可回滚**：预览面板实时流式显示；Enter 应用为单步撤销；Esc 取消；Tab/按钮可重试或换一个；选区/原文变化时改为复制，绝不误覆盖。
5. **失败静默降级**：未配置/超时/断网时保留正常输入与原文；只在用户主动调用时展示简短中文错误。
6. **性能预算**：输入主线程任何一次 AI 操作 <1ms 调度；本地 endpoint 首 token 目标 <500ms，整句建议 <1s；请求有防抖/取消/上限，不积累内存。
7. **隐私可控**：默认仅发送当前拼音/当前句/选中文本；上下文、剪贴板、自动整句均可开关；key 不打印、不进日志。

## 里程碑

### M0：真机安装闭环（2026-12-24，observed）

已把 `dist/Chime.app`（ad-hoc 签名）安装到 `~/Library/Input Methods/Chime.app`（原官方 app 备份在 `~/Library/Application Support/Chime/backups/Chime-v0.43.1-official-20261224.app`），保留 `config.toml`/词库/`llm.toml`。真机 TextEdit 实测：
- Chime 拼音普通输入 `nihao` → preedit `ni'hao`，Space 提交 `你好`（无回归）。
- 输入法菜单出现 AI 润色/改写/翻译/摘要/整句拼音转换 5 项。
- AI 润色：选区 → 菜单 → 预览 417 ms → Enter 替换；`Cmd+Z` 单步恢复原文。
- AI 摘要、翻译、改写、整句拼音转换（`nihaoshijie` → `你好世界`）均实测通过。
- 设置页 →「词库与 AI」显示真实 llm.toml 配置（API Key 为 SecureField）；点击「保存 AI 配置」返回「AI 配置已保存并生效」，文件仍为 0600 且 key 保留。

### M1：无感 AI 输入（当前目标）

产品目标：用户不找菜单也能自然用上 AI；AI 结果可流式、可取消、可重试；设置完整持久化。

#### M1a 已完成（2026-12-24，代码与 headless 测试；真机 UI 待解锁后补测）

- **一键动作胶囊**：默认 `Option+Return`（支持 `control_return` / `option_space` / `none`，设置页可改）；`ChimeInputController` 仅在 LLM 已加载且 `enabled=true`、非安全输入、无活动拼写 preedit 时拦截；选中文本优先，否则从光标读取当前句（自适应上限 4000 UTF-16，含句末标点/闭引号边界处理）；非激活胶囊支持 `1/C 转换、2/P 润色、3/T 翻译、4/S 摘要、5/R 改写`、点击/键盘、Esc、点击外部/失焦/10s 自动关闭；中文非 ASCII 目标时 `1/C` 标注不适用。
- **真流式 + 真取消 + 重试**：新增 FFI `ChimeLlmStreamCallback`、`chime_llm_apply_stream`、`chime_llm_convert_pinyin_stream`、`chime_llm_convert_pinyin_context`、`chime_llm_cancel`；每请求 final 恰好一次，支持首 token 前取消快速 final、普通 JSON 非 SSE 回退、reader 线程可取消读取；Swift 50ms 合并 delta、显示流式进度、Esc 传 cancel、R/按钮重试（AI 模式普通字母透传，避免吞拼音/Cmd 快捷键），错误态清空 partial；`ensureLoaded` 失败可重试。
- **设置持久化**：`llm.toml`/DTO 新增 `streaming`、`action_hotkey`、`auto_pinyin`、`auto_pinyin_delay_ms`、`auto_pinyin_min_chars`；设置页新增 temperature/max_tokens/streaming/热键/auto_pinyin 参数，按钮改为「保存并测试连接」（保存当前草稿后测试，防旧测试结果残留）；Rust/Swift 校验一致，保存 0600、失败保留原文件/草稿、key 不打印；输入法菜单增加「AI 动作胶囊（当前热键）…」入口。
- **双盲 review 修复**：修复 voice arming 与 Option+Return 冲突、预览面板误吞普通字母/快捷键、partial error 误提交、560 窗口截断当前句、闭引号/括号句界、`enabled=false` 误拦截、`ensureLoaded` 失败不重试、流式渲染节流、测试连接旧配置等。
- **测试**：Rust `chime-llm` 17、FFI llm 14、Swift 84（0 failures）、clippy/fmt/check 通过；M0 真机 UI 已过；M1a 真机 UI 因测试期间屏幕锁定未完成，解锁后补测 Option+Return 胶囊/流式/取消/重试。

- **自动整句 AI 候选（M1b 已完成，代码/headless 测试；真机 UI 待解锁后补测）**：活动拼音停顿（默认 300ms、字母数≥6、≥2 音节、仅全拼方案；可关闭/调延迟/min_chars）后后台 `chime_llm_convert_pinyin_stream`（带 best-effort 左上下文）自动生成「✨ AI 整句」候选，非侵入式显示在候选栏下方（面板在光标上方时显示在上方）；按 `Tab` 或点击采用，单次 `insertText` 上屏；继续输入改变 preedit 才取消旧请求并重排，方向键/翻页/网格/标点等 preedit 不变操作保留原 suggestion，不重复调用；鼠标选候选/commit/deactivate/语音/Command 快捷键统一失效旧 session；失败/取消静默降级，迟到结果按 generation 忽略；配置草稿校验失败/关闭/双拼方案时静默禁用（双拼转全拼留 M2）。双盲 review 修复了鼠标交互旧 session、双拼误转、导航误重发、配置草稿门控、AI pill 定位/hover/tooltip、stream delta 主线程 hop 等问题。
- **M1 设计基线（M1a 已实现；后续差异以 M1a/M1b 条目为准）**：一键动作胶囊默认 `Option+Return`，`1/C 拼音转换、2/P 润色、3/T 翻译、4/S 摘要、5/R 改写`；有选区处理选区，无选区自动提取当前句；动作直接数字/字母键触发；Esc 关闭；3/5 空选区剪贴板暂未实现（后续 M2）。
- **流式 UI + 真取消 + 重试（M1a 已实现）**：Rust SSE 通过 C ABI 回调到 Swift；预览面板增量更新，取消快速终止；错误显示简短提示并可重试；结果保持单步撤销。
- **完整设置持久化**：`llm.toml` 扩展字段：`streaming`、`auto_pinyin`、`auto_pinyin_delay_ms`、`auto_pinyin_min_chars`、`action_hotkey`、`temperature`、`max_tokens`；设置页支持编辑/校验/保存/重新载入与「测试连接」，不打印 key；保留 0600。
- **上下文与交互细节**：提取当前句（按中英文标点/换行边界，UTF-16 安全、上限 4000）；预览面板显示当前动作/耗时；选区变化复制回退；不抢焦点。

### M2：深度能力与产品打磨（M1 后）

- **换一个 / 备选循环 + 内联 diff（M2a 已完成代码/headless；真机 UI 待解锁）**：同任务/原文/生成配置结果存内存 LRU（newest-first、去重、4/键、24 键、进程内不落盘、key 不含 API key）；再次触发同动作命中缓存不请求网络；面板「⇄ 换一个」或再次按动作热键循环备选，缓存耗尽带排除说明（独立 extra_instruction 通道，保留任务默认指令；polish/translate/summarize/rewrite/convert 全支持）请求新备选，失败/流式取消/非流式 running no-op 处理；完成态 polish/rewrite 显示内联 diff（插入绿底、删除红色删除线），流式/错误/超长回退普通文本；测试 18 Rust/17 FFI/120 Swift 全绿；双盲 review 修复 prompt 默认指令、convert 排除说明、计数重置、滚动与请求堆积等问题。
- **双拼自动整句（M2b1 已完成代码/headless；真机 UI 待解锁）**：`EngineResponse` 新增 `pinyin_text`（双拼按键 best-effort 还原全拼，英文/代码 code-switch 保留 raw，`lo`→`luo`）与 `pinyin_complete`（奇数尾键不触发）；Swift 用 full pinyin 门控/请求，raw-first 上下文剥离，保持 Full 行为；`min_chars` 文案改为“最少全拼字母数”并注明双拼按全拼计；core 56 / Swift 123 tests 全绿；锁屏待真机验证。
- **智能模糊/双拼/简拼/声母/混合 + 自动整句多候选（M2d 已完成 headless + 真机 demo）**：core 新增 `AiPinyinInput` 结构化证据（schema/raw/pinyin/tokens/hints/简拼/双拼单键/trailing_initial/likely_english/CJK/fuzzy_enabled）；全拼超级简拼、混合简拼、双拼+单键声母、双拼 `v`/键面簇、模糊 hints、英文代码保留；LLM 新 prompt + `chime_llm_convert_pinyin_candidates_stream` 单请求最多 3 候选（line/JSON lenient parser、去重、cap、reasoning 预算 1024），候选 final JSON；AI 行单行当前候选 + `‹ 1/N ›` 点击/动作热键循环，`Tab` 采用当前，5x5 网格展开隐藏 AI 行，动作热键在拼写中切换候选不打开胶囊；配置加载异步时 6s 重试；测试 core 60 / llm 27 / ffi 26 / Swift 179 全绿；真机验证 `nhsj`(简拼/声母 1/3 切换/Tab 上屏/撤销)、`zongguo`(模糊)、`nihaosj`(混拼)、`nihaochrome`(混代码)、小鹤 `vsgo`(中国 1/3)。
- **打字倒序/字母位置颠倒纠错（M2e 已完成代码/headless + Full 真机 demo）**：全拼原有单音节内相邻 swap/neighbor/repeat 保留，新增跨音节相邻颠倒 rescue（`nhiao`→`你好`、`zhognguo`→`中国`、3+ 词段 DP `zhongguonhiaoshijie`→`中国你好世界`、撇号 `nh'iao`、`lue/nue` 别名、`m/n/ng` 裸声母误拆修复、独立 segmenter 兼容 `jintiawnomne`、保留 UserStore rejection）；双拼新增键对颠倒 `lu`→`ul`/双、`lupb`→双拼、微软 `;x`；`AiPinyinInput` 顶层 `TypoCorrected` 时修正 Full/Shuangpin 的 `pinyin`/`tokens`（`womne`→`wo'men`、`lu'pb`→`shuang'pin` 且 token raw 保持原键），prompt 明确 rank-1 TypoCorrected 优先，Swift 仅在 top hint 为 TypoCorrected 且 letters>=5+tokens>=2 时放宽 min_chars（避免 `nihao`/`wifi` 误触发）；真机 `womne` 显示 Rime 我们 + AI `1/3 我们。`，Option+Return 切到 `2/3 我闷。`、Tab 上屏、Cmd+Z 撤销，`nhiao`/preedit `nh'iao` 显示 你好 + AI `1/3`；测试 decoder 25 / core 60 / llm 27 / ffi 26 / Swift 180 全绿；已知边界：双拼完整词典中精确/模糊同音词可能排在 pair-swap 前（如 `lupb` 的卢频/陆平），且此时 top hint 非 TypoCorrected，AI typo 放宽不触发。
- **润色风格菜单**：仅改错字语法 / 口语去水精简 / 职场专业 / 委婉高情商 / 换语言；设置中可选默认风格。
- **解释模式**：只读浮层，速览 / 生词 / 潜台词分层；支持选中内容、当前句、剪贴板；多语言输出。
- **增量转换与个人记忆**：末尾续写只转换新增片段；记住人名/专有词/永不转换英文词；按应用偏好。
- **Keychain 与多 provider profile（M2c 已完成代码/headless + 真机迁移/AI 冒烟；设置 UI 多方案手测待补）**：API key 移入 macOS Keychain（service `app.tyrchen.inputmethod.Chime.llm`，account=profile UUID；`kSecAttrAccessibleAfterFirstUnlock`）；`llm.toml` 只存 active 非敏感配置+`keychain_account`（api_key 空），`llm_profiles.json` 0600 存多方案（不含 key）；设置页 Picker 切换/复制/删除确认/改名，切换自动保存有效草稿并 materialize `llm.toml`，缺 Key 方案可切换后补填保存；旧明文 key 首次无感迁移，失败保留明文回退并提示，损坏 profiles 自动备份；App 内 FFI 通过 runtime API key override 工作，不 spawn `/usr/bin/security`（避免授权弹窗），CLI 保留 keychain fallback + 2s timeout；Rust 24/FFI 22/Swift 151 tests 全绿；真实迁移 + runtime key polish（543ms）与 CLI Keychain fallback 冒烟通过。
- **识别能力**：语音 LLM 润色/翻译、可选 OCR 识图，与 Chime 现有语音/本地模型编排；本地快路径 + 远程强能力路由。

### M3：稳定性与体验抛光

- **M3a 阶段性（2026-12-24，已落地脱敏 AI 诊断 + 性能基线 + TextEdit/Terminal 冒烟；未完成全宿主矩阵/签名）**：
  - `ChimeDiagnostics` 新增 AI 事件环（max 30，仅 ASCII enum/count/timing；含非允许字符整体 fallback，不外泄文本/CJK/key），`buildDiagnosticSummary` 输出 `AI Events` 与最近 8 条；AI 自动候选记录 `status/outcome/reason/candidates/elapsed_ms/letters/tokens/hint`，动作记录 `task/status/elapsed_ms/alternatives`（cached/cancelled/ok/error 均覆盖）；错误分类 `timeout/config/network/parse/empty/api/cancelled/error`；Swift 测试 183 全绿（含配置加载期首键 reschedule）。
  - 性能基线（release engine + 实际 support dir，243 keys 含 normal/typo）：mean 0.47ms、p50 0.28ms、p95 1.45ms、p99 2.09ms、max 4.10ms；真实 endpoint 候选请求 probe 3/3 成功（0.8–3.6s）。
  - 真机冒烟：TextEdit `womne`/`nhiao` 选出正确 TypoCorrected 候选并出现 AI 行（`我们。`/`你好。`）；Terminal 同样显示 `你好` + AI `1/3`；Safari 本地 contenteditable 页面 `womne` 显示 `1. 我们` + AI `1/3 我们走吧。`。修复 fresh launch 首个 typo composition 偶发丢失 AI 行：`coreResponseAction` 在 `configLoaded=false` 且 preedit 非空时返回 `.reschedule`（而非 `.clear`），让 `schedule` 进入既有 configRetry 窗口；新增单测（Swift 183）。
  - 回滚/恢复：已验证工作构建 SHA-256 `c222d4e4…` 与当前迁移态配置已备份到 `~/Library/Application Support/Chime/backups/Chime-M3a-20261224.app`、`config-m3a-20261224.toml`、`llm-m3a-migrated-20261224.toml`、`llm_profiles-m3a-migrated-20261224.json`；恢复时停 Chime → 替换 `~/Library/Input Methods/Chime.app` → 恢复 config/llm 文件 → 重启 → TIS 选择 Chime 验证 `nihao` 候选与 `womne` AI。
  - 待办：Notes/Chrome/VS Code/微信/飞书、暗色/窄屏/大字号真机矩阵；AI 延迟/空响应率持续 benchmark 门禁；Developer ID/公证 blocked（`security find-identity -v -p codesigning` 0 valid identities）；Keychain 历史 account 清理。VS Code 首次启动被 Release Notes/WeChat 抢焦点未完成；Chrome 避免干扰用户会话未测。
- **本地训练/Prompt 优化数据记录（2026-12-24）**：启用 `record_training_samples`；`typing_samples` 记录 raw pinyin→final surface（含 AI 自动接受，新增 `chime_record_ai_pinyin_commit`），`input_timeline` 记录 `ai_auto` 与 `ai_<task>` 动作对（original→final）；仅本机 SQLite，不含 API key，可在 Settings 关闭/删除 `user_store.db`。
- **AI 短词补充召回（M3b 首批，2026-12-24）**：tokens≤3 自动走 `✨ AI 召回` 而不是整句预测（mixed 按完整 `input.tokens` 计数，避免撇号切换模式）；新增 recall prompt（短词/短语、`uan/uang` 等近音、示例 `fan'chuang` 可召 `帆船`、避免复读本地 hints）与 `chime_llm_convert_pinyin_recall_stream`（最多 5 条，过滤本地重复后保留 3 条）；Swift 过滤使用与 parser 一致的去空白/标点/小写去重键、保留 `✨ AI 整句` 给 >3 tokens；真实 endpoint `fan'chuang` 3/3 返回 `帆船` 首位；Swift 187 / llm 28 / ffi-llm 27 tests。

- 真机全场景回归（Terminal、Notes、Safari/Chrome、VS Code、微信、飞书、邮件）；输入法切换/安全输入/多屏/暗色/大字号。
- 性能基线与回归门禁：按键延迟、内存、AI 首 token、取消延迟、失败回退。
- 安装/更新/回滚/诊断与用户文档；双盲评审收敛。

## 性能与质量门禁

- 普通输入主路径不因 AI 增加可见延迟；AI 调度在主线程外完成。
- 自动整句：停顿 300ms + 本地模型目标 <1s 返回；每 200ms 内最多一个 in-flight 请求，过期响应必须丢弃。
- 流式预览：首 token 目标 <600ms；取消后不再修改 UI/文档；超时可配置并兜底。
- 每次里程碑：Rust/Swift 单测、clippy/fmt、真实 endpoint、真机 UI 至少一条闭环；**双盲交叉 reviewer**（互不可见）挑刺，父 agent 核验修复后再 commit。

## 当前实现基线

- `crates/llm`：OpenAI-compatible client、多任务、SSE 核心/CLI、配置原子 0600。
- `crates/ffi`：配置读写、多任务 apply、convert-pinyin；当前非流式。
- Swift：设置页 AI 配置、菜单 5 项动作、`LLMRewriteController` + `RewritePreviewPanel`。
- 关键文件：`macos/Sources/ChimeIME/{LLMConfigModel,LLMRewriteController,ChimeInputController,RewritePreviewPanel,SettingsWindow}.swift`；`crates/ffi/src/llm.rs`；`crates/llm/src/lib.rs`。
