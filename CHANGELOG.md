# Changelog

本文件记录 Chime 自研分支的变更；上游变更见官方 README/Releases。版本遵循 SemVer 组合规则：`<官方基础版本>-our.<自研内部版本>`，自研内部版本从 `0.1` 开始递增（`0.2`、`0.3`……）。

## [0.44.0-our.0.3] - 2026-12-25

### Changed

- **彻底移除 LLM API Key 的 macOS Keychain 依赖**：删除 Rust `KEYCHAIN_SERVICE` / `lookup_keychain_secret` / `keychain_account` 与 `/usr/bin/security` 子进程调用；删除 Swift `SecurityKeychainBackend` / `LLMKeychainStore` / `LLMKeychainReadResult` 及所有 `SecItem*` 访问。
- `llm.toml` 直接保存 active 方案的 inline `api_key`（0600）；`llm_profiles.json`（0600）在每个 `LLMProviderProfile` 中保存各自 `api_key`；设置页保存/切换/复制/删除方案只读写这两个文件，启动与输入不再触发任何 Keychain 访问。
- 兼容旧数据：没有 `api_key` 的旧 `llm_profiles.json` 会自动采纳 `llm.toml` 中的 inline key 并回写；Rust 忽略旧 `keychain_account` 字段。
- 版本号 `0.44.0-our.0.3`；`CFBundleVersion` `8303`。

### Known Issues

- 当前 Karabiner profile 将物理 Caps Lock 映射为 RightCmd+RightOpt；Chime `english_toggle_key="caps_lock"` 需调整 Karabiner 映射或改用其他切换键（当前用户配置为 `both_shift`）。

## [0.44.0-our.0.2] - 2026-12-25

### Fixed

- 双拼（Xiaohe/Ziranma/Microsoft）两键完整音节的 `Exact`/`Fuzzy` 候选在最终排序、Route-A/tier2 合并及最终 snapshot 生成前保持优先，并在 Route-A 合并时保留 Stage-1 的 `Fuzzy`/`Exact` 来源、使用 fuzzy-aware 缩写判定；避免全量词典/神经重排下被全拼缩写、单字母快捷、代码切换或换键候选压后（实测 `fl`→黄 #1、`db`→定可见）；保持 Full Pinyin、无效双拼对及 M2e 换键候选行为不变（仅排除 `-24` 级穷举尾部 Unicode 单字）。
- API Key 内联模式优先：`llm.toml` 的 `api_key` 非空且 `keychain_account` 匹配 active profile 时，Swift bootstrap 与 priming 不再访问 Keychain，Rust `LlmConfig` 同样直接使用 inline key；避免 login keychain 锁定或 ad-hoc 签名更新时反复弹出 SecurityAgent。当前本机已切为 0600 `llm.toml` 明文回退（备份 `backups/llm-pre-inline-20261225.toml`）。

### Changed

- 版本号 `0.44.0-our.0.2`；`CFBundleVersion` `8302`。

### Known Issues

- 当前 Karabiner profile 将物理 Caps Lock 映射为 RightCmd+RightOpt；Chime 使用 `english_toggle_key="caps_lock"` 时收不到物理 Caps Lock 的 `flagsChanged`，需调整 Karabiner 映射或改用其他切换键。现有用户配置仍为 `both_shift`。

## [0.44.0-our.0.1] - 2026-12-25

基于上游 `v0.44.0`（提交 `46dee90`、`073c48b`、`a338590`）的自研首版组合构建。

### Added

- AI 自动整句与短词召回（`✨ AI 整句` / `✨ AI 召回`，流式请求、取消、重试、多候选切换、Tab/点击采用）。
- 一键 AI 动作胶囊（Option+Return）：拼音转换、润色、翻译、摘要、改写；支持选区、内联 diff、备选循环与 Esc 关闭。
- 自研 AI 输入元数据：双拼还原全拼、智能模糊/简拼/混合/声母证据、`womne`/`nhiao` 等倒序与键对颠倒纠错。
- macOS Keychain API key 存储与多 provider profile；本地训练样本记录（`typing_samples` + `input_timeline`，可由设置关闭）。
- 脱敏 AI 诊断与性能基线记录。

### Changed

- 版本号改为官方基础版本 + 自研内部 SemVer：`0.44.0-our.0.1`；`CFBundleVersion` 为 `8301`（官方 0.44.0 的 83 × 100 + 内部 0.1）。
- 合并上游 v0.44.0 代码修复：双拼模糊音前置展开（#115）、日期/时间快捷候选稳定与全双拼支持（#116）、切回 Chime 自动恢复中文开关（#117）、Caps Lock 无权限切换与菜单栏英文徽章（#118）。
- 保留官方 README、站点、Homebrew cask 与 `site/releases-manifest.json` 的上游 0.44.0 发布数据；自研版本以本文件及 `docs/llm-core-plan.md` 为准。

### Fixed

- 双拼模糊对（如 `fl`→`huang`、`sl`→`shuang`、`db`→`ding`、`lf`→`leng`）与自研倒序/召回逻辑共存。
- Swift 配置 DTO 与 Rust 配置字段在合并后保持一致；旧 `config.toml` 缺失新字段时使用默认值。

### Verification

- Rust：`chime-core` 63、`chime-decoder` 26、`chime-phonetics` 12、`chime-llm` 28、`chime-ffi` 30 tests 通过；`fmt`、目标 crate `clippy` 通过。
- Swift：190 tests 全通过（含版本 lockstep 与 ReleaseContract 测试）。
- Release：`make swift-build` 通过，组装 `dist/Chime.app` 并安装到 `~/Library/Input Methods/Chime.app`，ad-hoc `codesign --verify --deep --strict` 通过。

### Known Issues

- 新 ad-hoc CDHash 首次访问旧 Keychain item 时可能弹出 SecurityAgent（需输入 login keychain 密码）；需要点 **Always Allow** 后完成真实 API endpoint 冒烟。
- Caps Lock/菜单栏英文徽章、双拼 fuzzy/日期候选及 M2e/AI 召回的真机 UI 交互仍待补测。
- 当前构建为 ad-hoc 签名；Developer ID/公证尚未配置。
