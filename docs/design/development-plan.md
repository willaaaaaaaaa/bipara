# Development plan

Use this read order: [requirements](requirements.md), [design principles](../rules/design-principles.md), [architecture](architecture.md), [technical design](technical-design.md), [model configuration](model-settings.md), [model workflow](model-workflow.md), [worker protocol](worker-protocol.md), [document format](document-format.md), [prompts](../../prompts/README.md), then [testing](../rules/testing.md).

Each document owns its topic. Resolve material contract conflicts before changing observable behavior; continue independent work. Keep shared document logic separate from presentation and provider frameworks. Do not introduce another runtime or service to work around a failed feasibility check.

## Context and scope

- **Implemented scope**: Packaged-worker feasibility (`M0`), core macOS document/reading/settings/tab/Markdown implementation (`M1`), multiplexed pipe IPC with cancellation, restart, and stale-result isolation (`M2`), and offline provider/prompt/output validation (`M3`) are implemented and covered by offline checks plus focused local native runs in [validation status](../reference/validation.md).
- **Pending targets**: Complete interactive native UI and accessibility acceptance for `M1`, bounded opt-in real-provider semantic, compatibility, latency, and cost evidence (`M4`), and formal tagged DMG distribution, cross-version/clean-machine verification, and final local installation and upgrade qualification (`M5`).

## Delivery gates

| Gate | Scope |
| --- | --- |
| M0 | Packaged-worker startup, assets, local pipes, lifecycle and copied-development-bundle feasibility |
| M1 | Document integrity, native reading/settings/tabs, save/close and responsiveness |
| M2 | Multiplexed IPC, task fairness, cancellation/draining, restart and stale-result isolation |
| M3 | Offline provider/prompt composition, output validation and message/privacy canaries |
| M4 | Bounded opt-in real-provider semantic, compatibility, latency and cost evidence |
| M5 | Distribution under the tagged policy (initially ad-hoc without notarization), binary deployment-target checks, local installation and upgrades with the tested OS recorded, and accessibility |

Acceptance is cumulative but reported per check and tested revision. Fixtures do not qualify real models, and copied development bundles do not qualify a clean Mac. Use [current validation status](../reference/validation.md) and [open-source preparation](../rules/open-source-preparation.md) for remaining release work.

## Working commands

The [Markdown delivery sequence](#markdown-delivery-sequence) describes the Markdown feature and its acceptance criteria.

Run `script/setup.sh` once per checkout. During a requested acceptance round, run `script/check.sh` for the default offline suites, packaged-worker checks and native build. Routine edits do not trigger acceptance; follow the [acceptance triggers](../rules/testing.md#acceptance-triggers). The full check requires full Xcode, uv and a macOS window session for native package tests. See [Tests/README.md](../../Tests/README.md).

Use `script/build_dmg.sh --install` for the daily installation. Use `script/build_and_run.sh` for a temporary Debug launch and `script/build_dmg.sh --development` for an explicitly ad-hoc local package. Formal tag builds and publication follow [releasing](../rules/releasing.md). A bounded real-provider verifier remains separate from default tests; never expose credentials or infer a live pass from a fixture.

Write technical outcomes and limitations to the owning document. Keep complete execution logs and temporary reports in `.local/`; long-lived private material stays outside the checkout. A milestone or command description is not a publication action.

## Markdown delivery sequence

Native table and selection feasibility led to explicit TextKit 1 for Markdown. Local planning, worker capability, schema 3, the reader and export build on that projection. The [test plan](../rules/testing.md#markdown-acceptance) specifies the supported flows and the [validation status](../reference/validation.md#markdown-validation) records which ran. Real-provider checks use their own agreed call and cost budget.
