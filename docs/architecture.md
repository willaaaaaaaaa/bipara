# Architecture

## Decision status

| Topic | Current decision |
| --- | --- |
| Product | LLM-powered translation and bilingual reading; native macOS first, with future iPhone/iPad adaptation possible |
| Local execution | App-owned logic; no separately deployed server, HTTP listener, or daemon |
| Languages/runtime | Swift + app-bundled Python child process over pipes |
| Providers | OpenAI Responses and Anthropic Messages through one worker boundary, independent of vendor labels/model catalogs, with editable connections and four effort levels. Retain old Chat Completions profiles for existing configurations/jobs. |
| Framework | LangChain first; explicitly authored LangGraph orchestration deferred |
| UI | Native reading, Settings and multiple document tabs; English-default interface; System-default appearance with Light/Dark overrides |
| Markdown | Local detection, Swift-owned translation planning, rendered bilingual sections, and native selection. [Native design](design/technical-design.md#markdown-structure-and-rendering) |
| Implementation baseline | Swift 6, arm64/x86_64 and CPython 3.13; compatibility targets are macOS 14.0 or later on compatible Apple silicon and Intel Macs and local-machine acceptance |
| Validation | Native app and packaged worker run on the development machine; M0 feasibility passed, M1 native acceptance partial; see [current evidence](validation.md) |
| Distribution | MIT; tagged formal DMGs; separate arm64/x86_64 installers; mobile and App Store qualification remain separate |

The bundled process trades additional packaging/signing work for a narrow provider boundary. iOS/iPadOS will need a separately evaluated execution layer. Packaging feasibility and distribution qualification are separate.

## Ownership and flow

```mermaid
flowchart LR
    UI[Native reader and settings] --> App[AppRuntime and TranslationCoordinator]
    App --> Core[BiparaCore document and job rules]
    App --> Gateway[PythonModelGateway]
    Gateway <-->|Local process pipes| Worker[Bundled Python worker]
    Worker --> LC[LangChain prompt and model invocation]
    LC --> API[Responses / Messages / retained Chat Completions APIs]
    App --> Files[DocumentFileService]
    App --> Settings[SettingsStore]
    Settings --> Keys[macOS Keychain]
```

Swift owns source identity, segmentation, whole-document scheduling, task state, validation of native ranges, local files, and UI. Python owns a single model operation: prompt composition, provider call, structured-output validation, and normalized results/errors. There is one authoritative document workflow, not parallel Swift/Python engines.

`ModelGateway` has two operations: translate a bounded batch and analyze a selection against existing translated text. The app resolves credentials through SettingsStore. The real gateway owns the child process and sends credentials in operation frames after the handshake. Fixture gateways supply deterministic tests. Versioned profiles encapsulate concrete differences in provider parameters and output modes. No planner, tools, agent team, generic plugin platform, message queue, or database is needed.

Global preferences are independent of document state. Jobs retain provider/model/prompt snapshots. Every async result is tied to its tab session, document revision, job/attempt and request. Reading layouts share the same canonical text. Text selection stays in the active pane.

The [model configuration contract](design/model-settings.md) freezes endpoint/effort and local credential bindings in runtime job snapshots. It uses the worker and LangChain boundary, preferences schema 2, pipe protocol 2 and portable document schema 3 with v1/v2 reading compatibility. Supported profiles and prompt versions are explicit runtime contracts; see the linked specifications below.

The app owns the Markdown document. The worker advertises its supported prompts in the v2 handshake, and the app verifies them before dispatch. See [document schema 3](design/document-format.md#schema-3-for-markdown) and the [worker prompt extension](design/worker-protocol.md#markdown-prompt-extension).

## Detailed contracts

| Owner document | Contents |
| --- | --- |
| [Native application](design/technical-design.md) | Modules, state, concurrency, AppKit boundary, Settings, appearance, credentials and packaging |
| [Model configuration](design/model-settings.md) | Model CRUD, active selection, six-field custom editor, protocol and effort settings, endpoint/credential binding and preferences migration |
| [Model workflow](design/model-workflow.md) | Pinned dependencies, current and retained request profiles, segmentation, commit, alignment and retry rules |
| [Worker protocol](design/worker-protocol.md) | Exact pipe frames, typed errors, cancellation, deadlines and process lifetime |
| [Document format](design/document-format.md) | Versioned local file fields, example, validation and compatibility |
| [Prompt assets](../prompts/README.md) | Complete system prompts, schemas, message composition and synthetic evaluation corpus |
| [Development plan](development-plan.md) | Implementation sequence, milestones, commands and contract escalation |
| [Self-test plan](testing.md) | Automated/native/live/package checks, requirement traceability and evidence expectations |

Design and prompt changes update their owning contracts and acceptance checks before implementation.

## Packaged runtime and validation

M0 in the development plan checks the pipe worker as a **packaged app component**, including dependency assets, lifecycle, cancellation, and a copied bundle without developer Python. Use PyInstaller onedir as the selected first packaging mechanism. Record actual versions, notices, size, cold/warm start, memory and process behavior in the [native integration report](validation.md).

A test-only direct-call baseline compares equivalent model requests with LangChain in M4. Do not ship both paths. If measured complexity is high **and** benefit is limited, apply the owner's [complexity rule](design-principles.md#complexity-decisions) before continuing beyond the already approved scope; do not infer that every hard implementation detail needs new permission.

The runtime must not install packages or require Python from the end user's system. Packaging failures cannot justify an unapproved server, daemon, additional language, or embedded-interpreter rewrite. Real calls, local installation/upgrade, signing/notarization and native UI remain distinct evidence gates. Local acceptance does not establish clean-machine or cross-version behavior.

## Future boundaries

Keep reusable text/domain logic free of AppKit and LangChain objects. A future mobile version can retain Swift models, prompts, and provider contracts, but `Process`-based execution is not a promised mobile implementation. A service or another runtime needs a future design decision.

Compatible providers require only saved connection settings. A new wire protocol requires a small profile/factory and contract tests. Add LangGraph only for a demonstrated branching/resumption requirement the existing workflow cannot reasonably handle. "LangGraph later" means explicitly authored graph orchestration; record actual transitive packages rather than pretending an indirect dependency is an authored application graph.

Public dependency facts, model protocol contracts, asset provenance, and portable build instructions stay in this repository. Machine-specific configuration and private account details stay outside tracked files. Secrets remain in Keychain or a dedicated secret store. Follow [repository boundaries](repository-boundaries.md).
