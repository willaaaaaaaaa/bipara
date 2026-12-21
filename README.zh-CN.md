# Bipara

> 用你自己的大语言模型翻译长文，在原生 macOS 窗口里双语对照阅读。

[English](README.md) · **简体中文** · [安装](#安装) · [核心特性](#核心特性) · [安全与隐私](#安全与隐私) · [从源码构建](#从源码构建) · [Releases](https://github.com/willaaaaaaaaa/bipara/releases) · [更新日志](CHANGELOG.md)

[![Latest release](https://img.shields.io/github/v/release/willaaaaaaaaa/bipara?style=flat-square&color=0a0a0c)](https://github.com/willaaaaaaaaa/bipara/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-0a0a0c?style=flat-square)](docs/rules/releasing.md)
[![Architecture](https://img.shields.io/badge/arch-arm64_%7C_x86__64-1f2937?style=flat-square)](docs/rules/releasing.md)
[![Homebrew](https://img.shields.io/badge/brew-willaaaaaaaaa%2Ftap%2Fbipara-f59e0b?style=flat-square)](#homebrew)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138?style=flat-square)](Package.swift)
[![License: MIT](https://img.shields.io/badge/license-MIT-2563eb?style=flat-square)](LICENSE)

<p align="left">
  <img src="Sources/BiparaApp/Resources/Assets.xcassets/AppIcon.appiconset/icon-256x256.png" alt="Bipara 应用图标" width="84" />
</p>

Bipara 是一款使用 Swift 6 编写、内置 Python 3.13 管道 worker 的原生 macOS 14+ 长文翻译与双语阅读应用。粘贴文章或打开 UTF-8 文本与 Markdown 文件，接入你自己配置的 OpenAI Responses 或 Anthropic Messages 接口，即可在一个原生窗口中按段落与章节精准对齐阅读原文和译文。

**适用范围与非目标。** Bipara 目前专注于本地纯文本与 Markdown 的**英译中**和**中译英**对照阅读。PDF、Word、OCR、网页抓取、云端同步、共享账号以及常驻本地 HTTP 服务或后台守护进程均不在本项目范围内。如需建议新增语言对，欢迎[提交语言支持需求](https://github.com/willaaaaaaaaa/bipara/issues/new?template=feature_request.md)。

<p align="left">
  <img src="assets/images/bilingual-reader.png" alt="Bipara 并排显示英文 Git 指南和中文译文，两栏保留了相同的标题层级、行内命令与食谱改动示例" width="840" />
</p>

*源码版预览。两栏完整保留了 Git diff 增删行、行内命令与章节结构，切换布局时阅读位置保持同步。*

## 为什么做 Bipara

- **对照读或专心读，阅读位置都不跑偏。** 左右两栏按段落与章节身份联动滚动，而不是粗略按滚动条百分比同步；随时可切换为逐段/逐章交替对照，或切到「译文主栏」一路顺畅读下去，遇到难句再切回对照核对原文。
- **读技术文档时，命令、代码和链接都在原处。** 借助本地 `swift-markdown`（`cmark-gfm`）解析器，标题、列表、任务清单、引用块和 GFM 表格结构完整保留，代码块、行内代码与链接目标地址原样不动。
- **长文翻译不怕中断，也不怕单批部分出错。** 按单元 ID 乱序匹配模型返回结果，单批部分异常时自动保留有效译文并在受控预算内重试未完成单元；保存为 `.bipara` 文档后可离线重开并接着翻译剩余段落。
- **多篇文章并发翻译，配置互不干扰。** 一边翻译长文，一边在其他标签页继续阅读；每个任务在启动时冻结其模型、推理力度与接口地址快照，在工具栏切换默认模型不会污染正在运行或暂停中的任务。
- **自带模型接口，无需折腾本地服务。** 自由配置任意 OpenAI Responses 或 Anthropic Messages 兼容接口，并显式指定四档推理力度（`关闭`、`低`、`中`、`高`）。应用内置 Python 3.13 worker 并通过私有进程管道通信，终端用户无需安装 Python 或启动本地服务。

## 安装

### Homebrew

通过自定义 Homebrew Tap（`willaaaaaaaaa/homebrew-tap`）一键安装与升级：

```sh
brew install --cask willaaaaaaaaa/tap/bipara
brew upgrade --cask willaaaaaaaaa/tap/bipara
```

若 Homebrew 首次提示需要信任第三方 Tap，先执行 `brew trust willaaaaaaaaa/tap` 再重试。Cask 会自动匹配当前 Mac 芯片对应的 Apple silicon（`arm64`）或 Intel（`x86_64`）DMG 并校验 SHA-256。维护者可通过 `script/render_homebrew_cask.py` 生成 Cask 更新，详见[Homebrew Cask 分发说明](docs/rules/releasing.md#homebrew-cask-distribution)。

### 从 GitHub Releases 下载

要求 macOS 14.0（Sonoma）或更高版本，提供独立的 Apple silicon（`arm64`）与 Intel（`x86_64`）安装包。

1. 前往 [GitHub Releases](https://github.com/willaaaaaaaaa/bipara/releases/latest) 下载与你 Mac 芯片对应的 `Bipara-<version>-arm64.dmg`（Apple 芯片）或 `Bipara-<version>-x86_64.dmg`（Intel），并同时下载对应的校验文件（`SHA256SUMS` 或 `SHA256SUMS-x86_64`）。
2. 打开磁盘映像前先校验 SHA-256 摘要：

```sh
shasum -a 256 -c SHA256SUMS --ignore-missing
```

3. 打开通过校验的 DMG 并运行其中的 `Bipara.app`，即可使用内置安装器原子安装到 `/Applications`（自动验签并阻止意外降级）；也可以手动将 `Bipara.app` 拖入 `/Applications` 后推出映像。完整升级与校验流程见[安装与发布说明](docs/rules/releasing.md#install-and-publish)。

> **首次启动说明（ad-hoc 签名版本）。** 当前发布包采用 ad-hoc 签名，尚未经 Apple Developer ID 签名与公证。若首次启动时 macOS 提示无法验证开发者，请前往 **系统设置 -> 隐私与安全性**，点击 **仍要打开** 并确认 **打开**。若系统提示应用已损坏或包含恶意软件，请立即停止并勿打开。参考 [Apple 安全打开应用指南](https://support.apple.com/zh-cn/102445)。

### 第一次翻译

1. 打开 **设置 -> 模型 -> 添加**（`Cmd+,`），依次填写名称、协议（**OpenAI Responses** 或 **Anthropic Messages**）、模型 ID、推理力度、HTTPS API Base URL 与 API 密钥，然后点击 **保存**。全新安装时，保存的第一个配置会自动成为当前使用模型。
2. 按 `Cmd+T`（或点击 **+**）新建标签页，粘贴纯文本或 Markdown 文章（也可按 `Cmd+O` 打开 `.txt`、`.md`、`.markdown` 文件），然后点击 **翻译**（`Cmd+Return`）。
3. 随时切换 **左右对照**（`Cmd+1`）、**段落 / 章节对照**（`Cmd+2`）或 **译文主栏**（`Cmd+3`）；翻译完成后可在阅读底栏一键 **复制译文**、导出纯文本或 Markdown，或按 `Cmd+S` 保存为 `.bipara` 文档。

API 密钥保存在 macOS 钥匙串中。翻译时，Bipara 会把原文单元及相邻上下文发送到你配置的 HTTPS 地址，服务商可能收取费用。保存的文档留在本机。详见[隐私说明](PRIVACY.md)。

### 从源码构建

需要 macOS 14.0+、完整版 Xcode 26.6 或更高版本、供工具脚本使用的 Python 3.12+ 以及 [uv](https://docs.astral.sh/uv/)。首次构建会自动下载锁定版本的 Swift 与 Python 依赖，并将 Python 3.13 worker 打入应用包。

```sh
git clone https://github.com/willaaaaaaaaa/bipara.git
cd bipara
script/build_and_run.sh
```

运行完整离线测试与构建检查请使用 `script/check.sh`，制作本地 ad-hoc 开发 DMG 请使用 `script/build_dmg.sh --development`。开发流程见[本地设置与检查](CONTRIBUTING.md#local-setup-and-checks)与[测试命令说明](Tests/README.md)。

## 核心特性

- **三种阅读布局与段落级锚点同步。** 支持 **左右对照**（`Cmd+1`）、**段落 / 章节对照**（`Cmd+2`）与 **译文主栏**（`Cmd+3`）。原生文本选区独立留在当前栏内，切换布局不会丢失阅读位置，也不会触发重复翻译。
- **本地自动识别 Markdown 与预览 / 源码双视图。** 粘贴内容在本地自动判别格式且不发起任何模型请求（支持单文档 **自动 / Markdown / 纯文本** 切换）；预览模式渲染标题、强调、列表、引用、代码块与自适应 GFM 表格，源码模式保留按章节对齐的原始 Markdown 便于核对。
- **可续传的 `.bipara` 本地归档与整篇导出。** 将原文、部分或完整译文、布局与阅读位置保存为带版本号的本地 JSON，离线重开即可继续阅读；续译前需显式绑定匹配的本地模型配置；完成后可一键复制整篇译文或导出纯译文 / 双语对照 Markdown 与纯文本。
- **多标签并发翻译与任务快照隔离。** 支持多文档并发翻译（单文档最多 2 个并发批次，全局最多 4 个物理操作），每个标签独立展示翻译耗时、单元进度与脱敏后的错误诊断信息。
- **自带接口的自定义模型管理。** 支持按名称管理多个 OpenAI Responses 与 Anthropic Messages 实例，提供四档推理力度选择、按配置隔离的钥匙串凭据存储以及阅读工具栏即时切换默认模型。
- **原生 macOS 个性化与免重启双语界面。** 支持跟随系统 / 浅色 / 深色外观、三套阅读主题（**动态胶囊**、**烟色浮窗**、**渐变窗框**）、三档阅读宽度（标准、较宽、窗口宽度）、字体与字号（12-28 pt）调节，以及 English 与简体中文界面免重启切换。
- **关于页面与可选的 GitHub Releases 更新检查。** 通过 **Bipara -> 关于 Bipara** 或 **设置 -> 关于** 查看版本号、Build 号与源码提交版本，支持手动检查更新、默认关闭的启动时自动检查开关（最多每 24 小时检查一次）、跳转经校验的发布页以及一键拷贝 Homebrew 升级命令。

## 典型使用场景

| 场景 | 输入与阅读方式 | Bipara 解决的问题 |
| --- | --- | --- |
| 精读英文技术长文、设计文档与 RFC | 粘贴 Markdown -> 左右对照（`Cmd+1`） | 自动识别 Markdown，完整保护行内命令、代码块和链接地址，并按章节标题对齐两栏。 |
| 顺畅阅读中文译文并随时回看原文 | 译文主栏（`Cmd+3`）<-> 左右对照（`Cmd+1`） | 切回对照时保持同一段落锚点不丢位置，全文完成后底栏一键复制译文。 |
| 跨天分次阅读与续译超长文章 | 保存 `.bipara`（`Cmd+S`）并离线重开 | 原文、已完成段落与阅读位置完整保存在本地；续译时显式绑定匹配配置，仅翻剩余段落。 |
| 同时翻译多篇文章或对比不同模型 | 多标签页 + 工具栏「使用模型」切换 | 后台标签并发翻译，同时锁定各自启动时的模型、力度与接口快照互不覆盖。 |

## 安全与隐私

- **零遥测，默认零后台网络请求。** 默认状态下，Bipara 仅在你主动启动翻译时发起外部网络请求。**设置 -> 关于**中的 **自动检查更新** 默认关闭；仅在你手动点击检查或主动开启后（开启时最多每 24 小时检查一次），应用才会使用无 Cookie、无本地缓存的临时会话访问 `https://api.github.com/repos/willaaaaaaaaa/bipara/releases/latest`，绝不发送文档内容或密钥。
- **按配置隔离的钥匙串凭据与按源站确认。** API 密钥存储在按配置隔离的 macOS 钥匙串条目中，绝不写入 `.bipara` 文档、导出文件、提示词或日志；修改协议、认证方式或 Base URL 会自动清除继承凭据，首次向新服务源站发送文本前会弹窗征得明确同意。
- **无监听端口的本地管道隔离边界。** 内置 Python 3.13 worker 仅作为私有管道子进程按需启动，关闭 LangSmith 追踪与环境代理透传；模型输出与远程发布说明均按不可信数据处理并做严格校验。
- **macOS 系统权限说明。** Bipara 不申请辅助功能、屏幕录制、完全磁盘访问或自动化权限，仅在读写你保存的 API 密钥时使用标准 macOS 钥匙串服务。详见[隐私说明](PRIVACY.md)与[安全策略](SECURITY.md)。

## 平台支持与验证状态

| 项目 | 状态 |
| --- | --- |
| 构建目标 | macOS 14.0（Sonoma）及以上；独立提供 Apple silicon（`arm64`）与 Intel（`x86_64`）DMG；内置 CPython 3.13 worker，无需用户预装 Python。 |
| 本机实测 | Apple silicon（`arm64`）、macOS 27.3、Xcode 27.3；已运行 Swift、Python 与工具链离线测试套件、原生 Debug/Release 构建及聚焦界面测试，详见[验证状态](docs/reference/validation.md)。 |
| 自动化 CI | GitHub Actions 在 Pull Request 与 `main` 上运行公开内容检查、工具链测试、Swift/Python 离线测试与原生 Debug 构建，并在正式 `v*` 标签上构建 `arm64`（`xcode-27`）与 `x86_64`（`macos-26-intel`）发布 DMG。 |
| 待补充验证 | Intel Mac 实机运行、macOS 14/15/26 跨版本实机运行、纯净系统环境、完整 VoiceOver 覆盖与真实模型语义质量评估仍处于开放阶段。Bipara 目前仍为实验性软件，欢迎通过 [Issues](https://github.com/willaaaaaaaaa/bipara/issues) 反馈实测结果。 |
| 界面语言 | 英文（默认）与简体中文（`zh-Hans`）。 |

## 文档导航

- 产品需求：[docs/design/requirements.md](docs/design/requirements.md)
- 系统架构与边界：[docs/design/architecture.md](docs/design/architecture.md)
- 阅读与设置交互设计：[docs/design/interaction.md](docs/design/interaction.md)
- 模型配置与凭据管理：[docs/design/model-settings.md](docs/design/model-settings.md)
- 发布流程与 Homebrew Cask 分发：[docs/rules/releasing.md](docs/rules/releasing.md)
- 当前验证状态与边界：[docs/reference/validation.md](docs/reference/validation.md)
- 参与贡献：[CONTRIBUTING.md](CONTRIBUTING.md) · 支持：[SUPPORT.md](SUPPORT.md) · 隐私：[PRIVACY.md](PRIVACY.md) · 安全：[SECURITY.md](SECURITY.md)

## 开源协议

Bipara 自有代码采用 [MIT 许可证](LICENSE)。内置 Swift 与 Python 依赖的第三方声明见 [Sources/BiparaApp/ThirdPartyLicenses](Sources/BiparaApp/ThirdPartyLicenses/) 与 [Worker/THIRD_PARTY_NOTICES.md](Worker/THIRD_PARTY_NOTICES.md)。
