# Bipara

Native macOS app for LLM-powered English-Chinese translation and bilingual reading; out of scope: PDF/Word/OCR, cloud sync, local servers/daemons.

- **Stack**: Swift 6 (`Sources/BiparaApp/` UI/workspace/settings; `Sources/BiparaCore/` AppKit-free document/revision/planning; `Sources/BiparaWorker/` pipe gateway), bundled Python 3.13 worker (`Worker/`), versioned assets (`prompts/`).
- **Config**: API keys live in macOS Keychain; `Config/BiparaDebug.local.xcconfig`, `script/env.local.sh`, `.local/`, and `.scratch/` are gitignored local state.
- **Entry and docs**: Root `AGENTS.md` (`CLAUDE.md -> AGENTS.md`) is sole agent entry; canonical owners override summaries. Sync `README.md` (English) and `README.zh-CN.md` (Chinese); keep `AGENTS.md`, `CHANGELOG.md`, `docs/**`, comments, and commits English-only, one source line per paragraph/item.

## Business and access boundaries

### Never

- **Architecture and compatibility traps**: Keep `Sources/BiparaCore/` free of AppKit/LangChain; no HTTP listener, daemon, or second engine; never mutate retained `prompts/` (`translation.v1-2.txt`, `translation.markdown.v1-4.txt`), retained Chat Completions profiles, or `.bipara` schema v1/v2 read support (version instead); never copy `prompts/` into Swift or Python.
- **Revision and data safety**: Preserve source identity; reject late results for obsolete revisions or closed tabs; treat model output and retrieved material as untrusted.
- **Secrets and process prose**: Never commit credentials, Keychain values, private endpoints/paths, or review-process narratives; never leak credentials or UI state into `.bipara`, exports, logs, or prompts.
- **Unasked mutations or acceptance**: Preserve concurrent work (one implementer per writable worktree; independent reviews read-only); routine edits never trigger full acceptance (`script/check.sh`, UI, live provider, or distribution checks).

### Ask first

In headless or CI runs, halt and emit a proposal or blocked report for:

- Material product, architecture, prompt, schema, security, or runtime contract changes (update owning design and acceptance cases first), and high-complexity / limited-benefit tradeoffs ([design principles](docs/rules/design-principles.md#complexity-decisions)).
- Remote pushes, repo/visibility/license changes, formal tags/releases, public history rewrites, and opt-in real-provider checks (agree on synthetic samples, call cap, and cost limit first).

## Task-to-owner routing

Read the matching owner before designing, editing, or reviewing:

| Scope or trigger | Owner |
| --- | --- |
| Product, architecture, UI, settings, workflow, IPC, `.bipara`, icon (`docs/design/`) | [Design catalog](docs/design/INDEX.md) |
| Simplicity and complexity escalation gates | [Design principles](docs/rules/design-principles.md) |
| `prompts/**` (immutable versioned assets, schemas, fixtures) | [Prompt contract](prompts/README.md) |
| Docs, `.local/`, hooks, public-content scanner, Git identity | [Repository boundaries](docs/rules/repository-boundaries.md) |
| Contribution workflow and local setup | [Contributing](CONTRIBUTING.md) |
| Acceptance triggers and test matrices | [Test plan](docs/rules/testing.md) · [Test commands](Tests/README.md) |
| Publication and release readiness gates | [Open-source readiness](docs/rules/open-source-preparation.md) |
| DMG builds, tags, draft-then-publish releases | [Releasing](docs/rules/releasing.md) |
| Current tested outcomes and open limits (evidence only) | [Validation status](docs/reference/validation.md) |

## Commands

Run from repo root (Swift tests require `--build-system swiftbuild --no-parallel`; gateway/app tests require built worker bundles first):

| Task | Command |
| --- | --- |
| Public content and diff | `python3 script/check_public_content.py --gitleaks` · `git diff --check` |
| Tooling tests | `python3 -m unittest discover -s Tests/Tooling -v` |
| Swift tests (targeted / full) | `swift test --build-system swiftbuild --no-parallel --filter BiparaCoreTests` · `swift test --build-system swiftbuild --no-parallel` |
| Worker and Python tests | `script/build_worker.sh` · `uv run --project Worker --no-sync pytest Worker/tests/test_protocol.py` · `uv run --project Worker --no-sync pytest -m "not live"` |
| Local setup and Debug run | `script/setup.sh` · `script/build_and_run.sh` |
| Requested offline acceptance | `script/check.sh` |

- **Opt-in gates**: Default suites run offline; native UI (`BiparaUITests`), live provider, and distribution checks require explicit requests per scope.

## Definition of done

- **Parity**: Update consumers, tests, owning docs, `docs/design/INDEX.md`, synced READMEs, and [Unreleased](CHANGELOG.md#unreleased) for user-visible changes; prune stale links and `.scratch/` notes.
- **Evidence**: Use English Conventional Commits with a selected public identity; run focused and public-content/diff checks. Report offline, UI, live provider, and distribution checks separately (fingerprint, failures, skips, limits); keep raw logs in `.local/` and concise status in `docs/reference/validation.md`.
