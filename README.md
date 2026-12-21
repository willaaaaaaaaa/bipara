# Bipara

> Read long English and Chinese articles side by side, powered by your own LLM.

**English** · [简体中文](README.zh-CN.md) · [Install](#install) · [Features](#features) · [Security and privacy](#security-and-privacy) · [Build from source](#build-from-source) · [Releases](https://github.com/willaaaaaaaaa/bipara/releases) · [Changelog](CHANGELOG.md)

[![Latest release](https://img.shields.io/github/v/release/willaaaaaaaaa/bipara?style=flat-square&color=0a0a0c)](https://github.com/willaaaaaaaaa/bipara/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-0a0a0c?style=flat-square)](docs/rules/releasing.md)
[![Architecture](https://img.shields.io/badge/arch-arm64_%7C_x86__64-1f2937?style=flat-square)](docs/rules/releasing.md)
[![Homebrew](https://img.shields.io/badge/brew-willaaaaaaaaa%2Ftap%2Fbipara-f59e0b?style=flat-square)](#homebrew)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138?style=flat-square)](Package.swift)
[![License: MIT](https://img.shields.io/badge/license-MIT-2563eb?style=flat-square)](LICENSE)

<p align="left">
  <img src="Sources/BiparaApp/Resources/Assets.xcassets/AppIcon.appiconset/icon-256x256.png" alt="Bipara app icon" width="84" />
</p>

Bipara is a native macOS 14+ app written in Swift 6 with a bundled Python 3.13 pipe worker that translates long English and Chinese plain-text and Markdown documents for bilingual reading. Paste an article or open a UTF-8 file, connect your own OpenAI Responses or Anthropic Messages endpoint, and compare both languages in one native window with synchronized paragraph and section alignment.

**Scope and non-goals.** Bipara supports **English to Chinese** and **Chinese to English** translation for local plain-text and Markdown reading. PDF, Word, OCR, webpage scraping, cloud sync, shared accounts, and local HTTP servers or background daemons are out of scope. To suggest another language pair, open a [language pair request](https://github.com/willaaaaaaaaa/bipara/issues/new?template=feature_request.md).

<p align="left">
  <img src="assets/images/bilingual-reader.png" alt="An English Git guide and its Chinese translation in Bipara, showing aligned headings, inline code spans, and the same recipe diff in both columns" width="840" />
</p>

*Source build preview. Both columns preserve the exact Git diff lines, inline commands, and section structure while keeping your place across layouts.*

## Why

- **Compare passages without losing your place.** Scroll paired columns locked by paragraph and section identity rather than raw percentages, switch to alternating paragraphs or sections, or focus on Translation Reader for an uninterrupted read and switch back at the same passage.
- **Translate technical Markdown with syntax intact.** Local `swift-markdown` (`cmark-gfm`) parsing keeps headings, lists, task lists, blockquotes, and GFM tables aligned while leaving fenced code blocks, inline code spans, and link URLs untouched.
- **Survive mid-article interruptions and partial batch failures.** Bipara matches returned rows by unit ID in any order, salvages valid rows when a batch partially fails, retries only unfinished units within a bounded budget, and saves `.bipara` archives with source, translations, and reading position for offline reopening.
- **Run multiple articles at once without mixing configurations.** Translate long documents concurrently across tabs while reading another; each job freezes its model, effort, and endpoint snapshot at start so toolbar switches never mutate an active translation.
- **Bring your own model with zero local servers.** Point Bipara at any OpenAI Responses or Anthropic Messages endpoint with four explicit reasoning effort levels (`Off`, `Low`, `Medium`, `High`). The app bundles its own Python 3.13 worker over private process pipes, so you never manage a local daemon or separate Python environment.

## Install

### Homebrew

Install and upgrade Bipara through the custom Homebrew tap (`willaaaaaaaaa/homebrew-tap`):

```sh
brew install --cask willaaaaaaaaa/tap/bipara
brew upgrade --cask willaaaaaaaaa/tap/bipara
```

If Homebrew asks you to trust the third-party tap first, run `brew trust willaaaaaaaaa/tap` and retry. The Cask selects the Apple silicon (`arm64`) or Intel (`x86_64`) DMG for your Mac automatically and verifies its SHA-256 digest. Maintainers render Cask updates with `script/render_homebrew_cask.py`; see [Homebrew Cask distribution](docs/rules/releasing.md#homebrew-cask-distribution).

### Download from GitHub Releases

Requires macOS 14.0 (Sonoma) or later on Apple silicon (`arm64`) or compatible Intel (`x86_64`) Macs.

1. Download `Bipara-<version>-arm64.dmg` (Apple silicon) or `Bipara-<version>-x86_64.dmg` (Intel) together with its checksum file (`SHA256SUMS` or `SHA256SUMS-x86_64`) from [GitHub Releases](https://github.com/willaaaaaaaaa/bipara/releases/latest).
2. Verify the SHA-256 checksum before opening the disk image:

```sh
shasum -a 256 -c SHA256SUMS --ignore-missing
```

3. Open the verified DMG and launch `Bipara.app` to run its built-in `/Applications` installer (which verifies signatures and prevents accidental downgrades), or copy `Bipara.app` into `/Applications` and eject the image. For full upgrade steps, see [install and publish](docs/rules/releasing.md#install-and-publish).

> **First launch (ad-hoc signed releases).** Current release packages are ad-hoc signed and not notarized by Apple. If macOS blocks the first launch because it cannot verify the developer, open **System Settings -> Privacy & Security**, click **Open Anyway**, and confirm **Open**. If macOS reports that the app is damaged or contains malware, stop and do not open it. See [Apple's guide to safely opening apps](https://support.apple.com/en-us/102445).

### Your first translation

1. Open **Settings -> Models -> Add** (`Cmd+,`), enter a Name, Protocol (**OpenAI Responses** or **Anthropic Messages**), Model ID, Reasoning Effort, HTTPS API Base URL, and API key, then click **Save**. On a fresh install, the first configuration you save becomes the active model.
2. Press `Cmd+T` (or click **+**), paste a plain-text or Markdown article (or press `Cmd+O` to open a `.txt`, `.md`, or `.markdown` file), and click **Translate** (`Cmd+Return`).
3. Switch between **Side by side** (`Cmd+1`), **Paragraphs / Sections** (`Cmd+2`), and **Translation Reader** (`Cmd+3`), copy the finished translation from the footer, export Markdown or plain text, or press `Cmd+S` to save a `.bipara` document.

Bipara stores API keys in macOS Keychain. Translation sends source units and adjacent source context to the HTTPS endpoint you configure, which may incur provider charges. Saved documents stay on your Mac. See [Privacy](PRIVACY.md).

### Build from source

Requires macOS 14.0+, full Xcode 26.6 or later, Python 3.12+ for build tooling, and [uv](https://docs.astral.sh/uv/). The first build downloads pinned Swift and Python dependencies and bundles the Python 3.13 worker.

```sh
git clone https://github.com/willaaaaaaaaa/bipara.git
cd bipara
script/build_and_run.sh
```

Run the full offline test and build suite with `script/check.sh`, or build a local ad-hoc development DMG with `script/build_dmg.sh --development`. See [local setup and checks](CONTRIBUTING.md#local-setup-and-checks) and [test commands](Tests/README.md).

## Features

- **Three reading views with synchronized anchors.** Compare **Side by side** (`Cmd+1`), alternate in **Paragraphs / Sections** (`Cmd+2`), or read uninterrupted in **Translation Reader** (`Cmd+3`). Native text selection stays local to the active pane, and switching layouts preserves your exact paragraph or section anchor.
- **Automatic Markdown detection and dual Preview / Source views.** Pasted text is classified locally with zero model calls (with per-document **Auto / Markdown / Plain Text** overrides). Preview renders headings, emphasis, lists, blockquotes, code blocks, and wrapped/stacked GFM tables; Source shows aligned raw Markdown for inspection.
- **Resumable `.bipara` archives and whole-document exports.** Save partial or completed translations with layout and reading position in schema-versioned local JSON, reopen offline, resume unfinished units after explicit local configuration binding, copy the completed translation from the reading footer, or export translation-only and bilingual plain text or Markdown.
- **Multi-tab concurrent workflow with frozen job snapshots.** Translate up to two batches per document (four physical worker operations globally) across tabs while reading other documents. Each tab tracks independent elapsed time, progress, and sanitized failure diagnostics.
- **BYOK custom model management.** Configure multiple named instances over OpenAI Responses and Anthropic Messages with explicit reasoning effort (`Off`, `Low`, `Medium`, `High`), Keychain-scoped credentials, and instant active-model switching from the reading toolbar.
- **Native macOS customization and bilingual UI.** Choose System, Light, or Dark appearance, three reading themes (**Dynamic Capsule**, **Smoked Glass**, **Gradient Frame**), reading width (`Standard`, `Wide`, `Window`), typography (`Monospaced`, `System`, `Serif`, 12-28 pt), and live English / Simplified Chinese interface switching.
- **About page with opt-in GitHub Releases update checks.** Open **Bipara -> About Bipara** or **Settings -> About** to inspect release version, build number, and source revision, run manual update checks, opt into automatic launch-time update checks (at most once every 24 hours), open validated release pages, or copy the Homebrew upgrade command.

## Common workflows

| Workflow | Input and layout | What Bipara handles |
| --- | --- | --- |
| Long English engineering blogs and RFCs | Paste Markdown -> Side by side (`Cmd+1`) | Auto-detects Markdown, preserves inline commands, fenced code, and link targets, and aligns every section heading. |
| Focused Chinese reading with spot-checks | Translation Reader (`Cmd+3`) <-> Side by side (`Cmd+1`) | Keeps your logical passage anchored when switching back to inspect an original sentence, with one-click Copy Translation when finished. |
| Multi-session reading across days | Save `.bipara` (`Cmd+S`) and reopen offline | Restores source, completed passages, and reading position without calling a model; resumes remaining paragraphs after explicit model binding. |
| Comparing models or translating several articles | Multiple tabs + toolbar Active Model picker | Runs background tabs concurrently while freezing each job's original model, effort, and endpoint snapshot. |

## Security and privacy

- **Zero telemetry and zero unasked background traffic.** By default, Bipara sends external network requests only when you start a translation. Optional GitHub Releases update checks (`Automatically check for updates`, off by default) query `https://api.github.com/repos/willaaaaaaaaa/bipara/releases/latest` using an ephemeral session without cookies, document text, or credentials.
- **Keychain-isolated credentials and per-origin consent.** API keys live in configuration-scoped macOS Keychain items and are excluded from `.bipara` documents, exports, prompts, and logs. Changing a configuration's protocol, authentication, or Base URL invalidates inherited keys, and every new destination origin prompts for explicit transmission acknowledgement before sending text.
- **Isolated local pipe boundary with no listener.** The bundled Python 3.13 worker runs strictly as a child process over private pipes with LangSmith tracing and inherited environment overrides disabled. Model outputs and release notes are treated as untrusted data and validated structurally before display.
- **macOS permissions.** Bipara requires no Accessibility, Screen Recording, Full Disk Access, or Automation permissions; standard macOS Keychain access is used only when storing or reading your API keys. See [Privacy](PRIVACY.md) and [Security](SECURITY.md).

## Supported platforms and verification

| Category | Status |
| --- | --- |
| Build target | macOS 14.0 (Sonoma) or later; separate Apple silicon (`arm64`) and Intel (`x86_64`) DMGs; bundled CPython 3.13 worker (no user-installed Python required). |
| Locally verified | Apple silicon (`arm64`), macOS 27.3, Xcode 27.3. Offline Swift, Python, and tooling suites plus native Debug/Release builds and focused UI checks; see [validation status](docs/reference/validation.md). |
| Automated CI | GitHub Actions runs public-content, tooling, Swift, Python, and native Debug checks on pull requests and `main`, and builds signed `arm64` (`xcode-27`) and `x86_64` (`macos-26-intel`) release DMGs on formal `v*` tags. |
| Open runtime checks | Interactive runtime acceptance on Intel Macs, macOS 14/15/26, clean machines, VoiceOver coverage, and live provider semantic quality remain open. Bipara is experimental; reports via [Issues](https://github.com/willaaaaaaaaa/bipara/issues) are welcome. |
| Interface | English (default) and Simplified Chinese (`zh-Hans`). |

## Docs

- Product requirements: [docs/design/requirements.md](docs/design/requirements.md)
- Architecture and boundaries: [docs/design/architecture.md](docs/design/architecture.md)
- Reading and Settings interaction: [docs/design/interaction.md](docs/design/interaction.md)
- Model configuration and credentials: [docs/design/model-settings.md](docs/design/model-settings.md)
- Releasing and Homebrew Cask distribution: [docs/rules/releasing.md](docs/rules/releasing.md)
- Validation status and limits: [docs/reference/validation.md](docs/reference/validation.md)
- Contributing: [CONTRIBUTING.md](CONTRIBUTING.md) · Support: [SUPPORT.md](SUPPORT.md) · Privacy: [PRIVACY.md](PRIVACY.md) · Security: [SECURITY.md](SECURITY.md)

## License

Bipara is released under the [MIT License](LICENSE). Bundled Swift and Python dependencies retain their notices in [Sources/BiparaApp/ThirdPartyLicenses](Sources/BiparaApp/ThirdPartyLicenses/) and [Worker/THIRD_PARTY_NOTICES.md](Worker/THIRD_PARTY_NOTICES.md).
