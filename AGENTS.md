# Chime Repository Agent Guide

This guide governs engineering, model iteration, documentation, and release workflows for **Chime** (`tyrchen/chime`), a 100% offline Apple Silicon neural Chinese Pinyin IME and bilingual voice dictation engine written in Rust, Swift 6, and MLX Metal.

---

## Mandatory Release & Documentation Sync Checklist

Every release PR (before tagging or publishing a GitHub Release) **MUST** keep code, version sources, GitHub Pages, bilingual READMEs, and—when warranted—the research paper synchronized in the same release cycle. Never ship a release leaving stale version ranges, outdated download tables, or old SOTA metrics behind.

### 1. Version Sources & Release Manifest (Always)
- Bump workspace version in `Cargo.toml` and keep `Cargo.lock` synchronized.
- Bump `CFBundleShortVersionString` and increment `CFBundleVersion` in `macos/Resources/Info.plist`.
- If the voice model pack changed, bump `VOICE_MODEL_VERSION` in `Makefile` and record the model provenance tag (`--model-tag <wave>-<quant>`) in its `manifest.json`.
- Build release artifacts and regenerate `site/releases-manifest.json` (`make release-artifacts` + `make write-releases-manifest`), verifying `version`, `app_zip_*`, `voice_model_version`, `voice_pack_*`, `pkg_sha256`, and `zip_sha256`.
- Regenerate `packaging/homebrew/Casks/chime.rb` (`make homebrew-cask`) and sync `Casks/chime.rb` in `tyrchen/homebrew-tap` immediately after publishing the GitHub Release.

### 2. GitHub Pages (`site/index.html`, `site/app.js`, `site/styles.css`, `site/releases-manifest.json`) (Always)
- Keep all dynamic version pills, artifact URLs, byte sizes, and SHA-256 digests driven by `site/releases-manifest.json` (never hardcode stale tag URLs or old release versions).
- Update section headings and narrative copy whenever a new release ships — especially benchmark progression titles (e.g., `v0.10.0 → vX.Y.Z`) and architecture cards.
- Maintain **both** official progression tables in `#benchmarks`:
  1. **Keyboard Pinyin Progression** (`v0.10.0 → latest`)
  2. **Offline Voice ASR & Chime Deliver Protocol Progression** (`Wave 5 → latest`)
- Keep `site/index.html` (Chinese default) and `I18N_EN` in `site/app.js` (English toggle) 100% in sync — every new `data-i18n` key must have an English translation.
- After merging to `main`, verify live `https://tyrchen.github.io/chime/` and `https://tyrchen.github.io/chime/releases-manifest.json`.

### 3. Bilingual READMEs (`README.md` & `README.en.md`) (Always)
- Update both `README.md` (Simplified Chinese) and `README.en.md` (English) together:
  - Lead summary and latest release version references.
  - Download & Installation table (`.pkg`, `.zip`, slim auto-update app bundle, offline voice pack, `.imepack` cartridges, optional Tier-2, `SHA256SUMS.txt`) with accurate sizes and links.
  - Core capabilities, dual-path architecture diagram (Keyboard + Voice), both Keyboard and Voice benchmark progression tables, and workspace directory structure.
  - BibTeX citation if the paper title or major version changes.

### 4. Academic Paper (`paper/chime-paper.typ`, `paper/figures.typ`, `paper/chime-paper.pdf`, `site/chime-paper.pdf`, `paper/arxiv/`) (When Material)
Update and rebuild the paper whenever a release introduces any **material scientific, architectural, or empirical advance**:
- A new SOTA benchmark result on Keyboard Pinyin (`test_holdout`, `dev_suite`, `test_holdout_10k`) or Offline Voice (`FLEURS`, `Bilingual-Tech-30`, `Deliver-75`, `Wave10-Eval`, multi-accent eval).
- A new training, distillation, or quantization law (e.g., Joint Encoder-Decoder QAT, new mixed-precision regime, Phonetic RAG, Dual-Path MLX LoRA, Hysteresis VAD Min-Cut).
- Any change that renders an existing limitation or "future work" statement in `§Discussion & Limitations` obsolete.

Pure bugfix / patch releases that do not change architecture or benchmark numbers do **not** require a paper rebuild. When the paper IS updated:
1. Edit `paper/chime-paper.typ` (and `paper/figures.typ` / `paper/refs.bib` as needed).
2. Rebuild Typst PDF and arXiv LaTeX bundle via `make paper-arxiv` (zero Typst / `pdflatex` errors).
3. Copy the newly built `paper/chime-paper.pdf` to `site/chime-paper.pdf` so GitHub Pages serves the updated preprint.

### 5. Signing, Notarization & Post-Release Verification (Always)
- Signing and Apple credentials are passed explicitly via files/env, never discovered from system stores: set `APP_SIGN_IDENTITY` / `INSTALLER_SIGN_IDENTITY` for Developer ID, and `ASC_KEY_ID` / `ASC_ISSUER_ID` / `ASC_KEY_PATH` (default `~/.config/chime/asc/AuthKey_<ASC_KEY_ID>.p8`, mode `0600`) for notarization, provisioning profiles, and TestFlight.
- Notarize and staple macOS release artifacts (`make release-notarize` with Developer ID + Apple Notary Service) and verify Gatekeeper acceptance (`spctl --assess`).
- Verify `site/releases-manifest.json` URLs resolve with HTTP 200 and matching SHA-256 checksums against the published GitHub Release assets.

---

## Voice Architecture Discipline (First-Principles 3-Layer Split)

Keep voice post-processing and model training cleanly separated into three layers:
1. **Permanent Systems Layer** (stays in Rust/Swift code forever): protocol parsing (`[APPEND]`/`[REWRITE]`/`[NOOP]` + truncated-prefix hardening), anti-swallow / anti-truncation safety guards (with Mode-K gloss exemptions), Phonetic RAG retrieval, Hysteresis VAD Min-Cut, Cursor-Guided PLD, Dual-Path MLX LoRA runtime, flight-recorder provenance logging (`app_version`, `model_version`, `stage_trace`).
2. **Tagged Graduating Scaffolds** (explicitly annotated `/// [MODEL-GRADUATION SCAFFOLD -> Wave N ...]`): narrow, zero-false-positive deterministic patches for urgent live gaps. Every scaffold MUST carry a retirement criterion and be removed once the neural model hits near-zero trigger rate in `tools/voice_debug_score.py`.
3. **Pure Model Weights Layer**: all linguistic intelligence (bilingual ASR, ITN, filler deletion, spoken kebab-case identifiers, character-gloss elision, punctuation, multi-accent robustness) graduates into QAT weights or pluggable `adapters/*.safetensors` LoRAs, gated by a monotonic Champion-vs-Challenger evaluation matrix before shipping.

---

## Verification & Git Hygiene

- Before committing Rust changes, run:
  ```bash
  cargo +nightly fmt --all
  cargo clippy --workspace --lib --bins -- -D warnings
  cargo test --workspace --lib
  ```
- Never add `Co-Authored-By:` trailers or any AI tool attribution to commit messages, PR descriptions, or release notes.
- Never commit untracked local scratch scripts (e.g. `tools/modal_v16_opt2.py`, `tools/prep_v16_opt2_local.py`).

## Self-Developed Fork Versioning & Changelog

- Combined version format: `<upstream-version>-our.<internal-semver>`; internal semver starts at `0.1` and increments `0.2`, `0.3`, ... for each custom build. Use `our`, not `ai`, because future custom features may not be AI-only.
- Maintain root `CHANGELOG.md` for every custom release: record upstream base, custom features/fixes, verification, and known issues.
- Keep upstream README/site/cask/releases-manifest release data on the upstream version unless publishing a separate fork release; sync Cargo/Info.plist/iOS version files and `Cargo.lock`.
- Branch layout: `our/main` is the self-developed main line (tracks `origin/our/main` on the fork); local `main` is the clean upstream mirror tracking `upstream/main`. Keep upstream updates and custom work separated; never commit custom work directly on `main`.
- Use ephemeral `ovnfs` worktrees based on `our/main` for features, upstream merges, and experiments; land commits back to `our/main` and remove finished worktrees with `ovnfs rm`.

### Self-Developed Fork Workflow

- **Feature / fix**: start from synced `our/main`; open `ovnfs new --name <task> --rev our/main`; implement and test in the checkout; commit there; `ovnfs land <task>`; remove the finished checkout with `ovnfs rm <task>`; push `origin our/main`.
- **Upstream sync**: fetch GitHub through the required proxy (`git fetch upstream main --tags`); open an ephemeral ovnfs checkout from `our/main`; merge the upstream release tag/commit, resolve conflicts, and run Rust/Swift tests plus focused real smoke; land to `our/main`; record the upstream base in `CHANGELOG.md`; push `origin our/main`.
- **Custom release**: update `CHANGELOG.md` and bump `<upstream>-our.<internal-semver>` in `Cargo.toml` (workspace + all `chime-*` deps), `Cargo.lock`, `macos/Resources/Info.plist`, and `ios/project.yml`; update `CFBundleVersion` monotonically; keep upstream README/site/cask/releases-manifest on the upstream version unless publishing a separate fork release.
- **Build / install / rollback**: run `make swift-build`; assemble `dist/Chime.app` from the installed app resources + new release binary + updated `Info.plist`; sign ad-hoc with `macos/Resources/Chime.entitlements`, verify with `codesign --verify --deep --strict`; back up the current app/config under `~/Library/Application Support/Chime/backups/` before replacing `~/Library/Input Methods/Chime.app`; verify `CFBundleShortVersionString`, `CFBundleVersion`, process startup, and code signature; create and push `v<custom-version>` tag to `origin`.
- **Verification gate**: for code changes run `cargo +nightly fmt --all -- --check`, targeted `cargo clippy ... -- -D warnings`, affected Rust tests, and Swift tests; for releases add version lockstep tests, codesign/Info checks, and real app smoke (typing, upstream new features, custom AI/recall). Report unverified UI paths explicitly.
