# Swift–Python Worker Protocol v2

This document defines the current v2 transport contract. App and bundled worker upgrade together; reject protocol v1 at handshake before transmitting a credential. New plain-text jobs use `translation.v3`. New Markdown jobs on the current plan use `translation.markdown.v5` and retained jobs use their recorded prompt. Alignment uses its v1 schema. Translation uses the batch or single-text v1 output schema. [Model workflow](model-workflow.md) owns model inputs/validation; [prompt assets](../../prompts/README.md) own model output schemas. This protocol is local process IPC, not a network service or public API.

## Transport and lifecycle

Launch one bundled worker lazily on the first operation. Use `Foundation.Process` with absolute bundle-derived executable URL and three pipes; never invoke a shell or search `PATH` for Python. No text or credentials in arguments, files, sockets, or environment variables. Keep the worker alive until the app exits, so subsequent operations avoid repeated interpreter startup. The gateway tracks one worker instance. Concurrent first requests wait for the same handshake.

Use UTF-8 newline-delimited JSON on stdin/stdout. Exactly one compact JSON object per LF-terminated frame; escape embedded newlines normally. Maximum frame: **1 MiB including LF**. Bound the byte accumulator before decoding, handle partial/multiple reads, and reject malformed UTF-8, duplicate JSON keys, non-finite numbers, missing required fields, invalid types, and unknown message kinds. Ignore additional envelope fields within v2 for forward-compatible metadata; model output objects remain strict. Swift uses the shared Core strict JSON preflight to detect duplicate decoded keys, including escaped aliases, before decoding frames with Foundation JSONSerialization; Python uses a rejecting `object_pairs_hook` before strict model validation. No pretty-printed frames, banners, logs, progress text, or JSON-RPC dependency.

One writer serializes complete frames on each side; flush immediately. Continuously drain stdout and stderr independently without blocking the UI or async model tasks. Stderr content is discarded in the app; count bytes for a sanitized diagnostic, never persist arbitrary traceback text. Worker entry-point errors emit known error codes, without raw request/exception representations. Network/model libraries must not print to stdout.

Before launch, construct a small environment containing only required system locale/temp settings; clear inherited Python path/home, provider credentials/base URLs, LangSmith/tracing, and SDK debug settings. Use the bundled environment with user site packages disabled. Configure HTTP clients with the request snapshot's validated Base URL and credentials, TLS verification enabled, and `trust_env=False`; do not silently use a developer proxy or alternate CA setting. System-level routing still applies. Missing network reachability is an environment failure; proxy UI/configuration is deferred.

After spawn, the app sends hello. No credential is sent until ready validates. Startup deadline is 10 seconds. If executable/assets are missing, version/capabilities mismatch, or startup times out, fail locally without a model request. Do not silently fall back to system Python.

```json
{"v":2,"type":"hello"}
```

```json
{"v":2,"type":"ready","worker_version":"0.1.0","max_inflight":4,"prompt_versions":["translation.v1","translation.v2","translation.v3","translation.markdown.v1","translation.markdown.v2","translation.markdown.v3","translation.markdown.v4","translation.markdown.v5","alignment.v1","single-text.v1"]}
```

`v` is integer 2 in every frame. `worker_version` is the actual packaged version string, not a success signal. All required prompt versions and `max_inflight: 4` must match this app's contract. Accept exactly one ready event after hello. An incompatible handshake may emit `fatal` and exit. Python does not write ready before successfully loading/validating its assets.

## Request envelope

| Field | Type / rule |
| --- | --- |
| `v` | Integer 2 |
| `type` | `request` |
| `id` | Fresh UUID string; never reuse within or across worker launches |
| `op` | `translate` or `align` |
| `config` | Required fields: `provider` (open profiles: `openai`/`anthropic`; retained profiles also accept `kimi`/`glm`/`deepseek`), nonempty `model` (at most 256 UTF-8 bytes), compatible `profile`, canonical HTTPS `base_url` (at most 2048 UTF-8 bytes), and `effort` from the configuration design. Open profiles also require `options` as defined below. Reject unknown config fields and malformed combinations before HTTP |
| `credentials` | Object: `api_key` string, at most 4096 UTF-8 bytes; nonempty except with open-profile no-auth mode. Open profiles also require `headers`, a validated string dictionary. Pipe-only and never echoed |
| `prompt_version` | The job's recorded plain-text or [Markdown translation prompt](#markdown-prompt-extension) for translate, or `alignment.v1` for align. |
| `recovery` | Optional. The only allowed value is `single-text.v1`, for a translate request with exactly one unit. Omit for normal translation and alignment |
| `input` | Exact operation object below; validate before HTTP |

Open profiles are `openai-responses-v3` and `anthropic-messages-v3`, with provider equal to the protocol ID and effort exactly `off`, `low`, `medium` or `high`. Their required `options` object carries `authentication`, `headerName`, `apiVersion`, `outputMode`, `translationTokens`, `alignmentTokens`, `extraBodyJSON` and optional `endpointURL`/`temperature`. Values and bounds are defined by [model configuration](model-settings.md#configuration-record-and-editor). Exact fields, strict JSON, protected task fields and header constraints are validated before HTTP. These profile extensions stay in envelope version 2; ship app and worker together. Model IDs are not capability-gated for these profiles.

Retained profiles are `openai-json-schema-v1/v2` and `glm-json-v1/v2` (the slash abbreviates two literal IDs), plus `kimi-json-v2` and `deepseek-json-v2`, all within the v2 envelope. Ship the app and worker as a pair. Legacy profiles accept only their original Standard API Base URL and effective effort; v2 profiles follow [model configuration](model-settings.md#effort-capabilities-and-wire-mapping). Base URLs and keys travel only in local request frames; neither is echoed in metadata, model messages, errors or diagnostics. The worker must never substitute a hardcoded/environment endpoint. A local missing/deleted/changed configuration is `configuration_unavailable` before worker dispatch, not a new Python wire error.

The app keeps request ownership in its registry: tab session ID, document ID, source revision, job ID, attempt generation, operation, selection identity if applicable, expected units, and target generation. Do not send this entire state to Python or the model. The request ID is the transport correlation key; a result only updates the registry's current owner after all generation checks pass.

### Translate input

Required fields: `source_language`, `target_language` (`en`/`zh`, distinct); `context_before`, `context_after` (strings); `units` (1–64 objects containing exactly `unit_id`, `kind`, `text`). Unit IDs are unique UUID strings in application IPC. Kind is `sentence` or `fragment`. Text is nonempty, trimmed at its outer boundaries. Apply all byte and context limits from model workflow.

```json
{
  "v": 2,
  "type": "request",
  "id": "11111111-1111-4111-8111-111111111111",
  "op": "translate",
  "config": {"provider": "openai", "model": "gpt-4.1-mini-2025-04-14", "profile": "openai-json-schema-v2", "base_url": "https://api.openai.com/v1/", "effort": "auto"},
  "credentials": {"api_key": "SYNTHETIC_TEST_CREDENTIAL"},
  "prompt_version": "translation.v3",
  "input": {
    "source_language": "en",
    "target_language": "zh",
    "context_before": "",
    "context_after": "",
    "units": [{"unit_id": "22222222-2222-4222-8222-222222222222", "kind": "sentence", "text": "The window is open."}]
  }
}
```

These examples are pretty-printed for reading; the actual wire frame is compact and occupies one line. The credential above is deliberately synthetic, not a key format example.

### Align input

Required fields: `reading_text`, `counterpart_text`, and `selection` with `before`, `text`, `after`. All are strings. The selection must be nonempty, and its three parts must concatenate exactly to reading_text. Apply the selection/unit and serialized-input limits from model workflow. Config selects the existing translation job's frozen profile/model/effort/endpoint, not the current default. Reverse selection swaps reading/counterpart sides without changing the protocol.

```json
{
  "v": 2,
  "type": "request",
  "id": "33333333-3333-4333-8333-333333333333",
  "op": "align",
  "config": {"provider": "glm", "model": "glm-4.7-flash", "profile": "glm-json-v2", "base_url": "https://open.bigmodel.cn/api/paas/v4/", "effort": "off"},
  "credentials": {"api_key": "SYNTHETIC_TEST_CREDENTIAL"},
  "prompt_version": "alignment.v1",
  "input": {
    "reading_text": "I can can fruit.",
    "counterpart_text": "我会把水果装罐。",
    "selection": {"before": "I can ", "text": "can", "after": " fruit."}
  }
}
```

## Terminal responses

Every accepted request produces exactly one terminal event: `result`, `error`, or `cancelled`. Different requests may finish out of order. Python owns the terminal-event guard, including cancellation/success races. An unknown or duplicate terminal ID from the current live worker is a protocol failure: do not mutate a document, stop that worker, and fail its remaining requests. Callbacks from an already invalidated worker instance are simply ignored. Never attach an unknown result to the currently selected tab.

For ordinary translation, the worker validates one row per requested ID and emits lowercase UUIDs in request order. UUID hex digits may use either case in model output. For single-text recovery, the provider returns only `{"text":"…"}`. The worker validates the text for the sole source unit and attaches its ID before emitting the same result frame. Both paths report the job’s original prompt version.

A result contains `v`, `type`, `id`, `data`, and `meta`. `data` is the canonical validated model output. Required `meta` fields: `provider`, `requested_model`, `requested_effort`, nullable `returned_model`, `prompt_version`, nullable nonnegative integer `input_tokens` and `output_tokens`. Match provider/requested model/requested effort/prompt to the registry. Effort echoes the canonical requested value, including Auto; it is not a claim about measured provider reasoning. A returned model name is attribution, not permission to select a different requested model.

```json
{
  "v": 2,
  "type": "result",
  "id": "11111111-1111-4111-8111-111111111111",
  "data": {"translations": [{"unit_id": "22222222-2222-4222-8222-222222222222", "text": "窗户开着。"}]},
  "meta": {"provider": "openai", "requested_model": "gpt-4.1-mini-2025-04-14", "requested_effort": "auto", "returned_model": null, "prompt_version": "translation.v3", "input_tokens": null, "output_tokens": null}
}
```

```json
{
  "v": 2,
  "type": "result",
  "id": "33333333-3333-4333-8333-333333333333",
  "data": {"status": "matched", "matches": [{"quote": "装罐", "occurrence": 1}], "reason": "none"},
  "meta": {"provider": "glm", "requested_model": "glm-4.7-flash", "requested_effort": "off", "returned_model": null, "prompt_version": "alignment.v1", "input_tokens": null, "output_tokens": null}
}
```

An error contains `v`, `type`, `id`, `code`, and `retry_after_ms` (null or an integer 0–3600000). Codes: `invalid_request`, `unsupported_capability`, `missing_credential`, `authentication`, `model_unavailable`, `quota_exceeded`, `rate_limited`, `network`, `timeout`, `context_limit`, `output_limit`, `refused`, `invalid_output`, `busy`, `worker_failed`. Swift owns localized messages and actions. The optional diagnostics are `http_status` (integer 300–599), `provider_code` (a recognized provider code as a string), and `validation_reason` (a fixed worker validation category). Omit unavailable values. Swift accepts legacy error frames and discards unrecognized optional diagnostics. Never forward provider messages, response bodies, exceptions, credentials, or document text. Retry policy is defined in model workflow; there is no model call for a preflight/validation error.

For rate-limit responses, convert the HTTP `Retry-After` delay in seconds or HTTP date to the existing bounded millisecond field. An elapsed date yields zero and an unavailable or unparseable value yields null. The raw header stays in the worker.

```json
{"v":2,"type":"error","id":"11111111-1111-4111-8111-111111111111","code":"rate_limited","retry_after_ms":2000,"http_status":429,"provider_code":"1302"}
```

Malformed requests with a valid unique request ID receive `invalid_request`. An unidentifiable/malformed frame, duplicate active request ID, or invalid handshake is fatal because correlation cannot be trusted. A fifth concurrent request receives `busy` with no HTTP call (four physical slots); this is an app scheduling defect to test, not a normal hidden queue.

## Cancellation, deadlines, and exit

```json
{"v":2,"type":"cancel","id":"11111111-1111-4111-8111-111111111111"}
```

```json
{"v":2,"type":"cancelled","id":"11111111-1111-4111-8111-111111111111"}
```

Cancel uses the target request ID and has no separate acknowledgement/request ID. For active requests, cancel the async task and its HTTP operation, then emit cancelled once unless another terminal event already won. For unknown/already terminal IDs, do nothing. Do not close a shared HTTP client in a way that cancels another request.

Swift cancellation invalidates the result generation immediately, resumes its caller with cancellation, and keeps a small draining registry entry until the terminal event or worker failure. A physical concurrency slot is released only then. Resume waits for the prior translation requests of that tab session (up to two concurrent batches) to drain. A late result may release that slot but cannot commit text. Python enforces the 120-second total invocation deadline and normally returns a per-request `timeout` error. Use a separate 130-second transport watchdog from actual dispatch: only absence of any terminal frame by that later deadline poisons/stops the unresponsive worker and explicitly fails remaining active requests. The 10-second margin permits normal timeout/cancellation-frame delivery; a normal 120-second provider timeout must leave another live request intact. Cancellation responsiveness is a separate acceptance gate, not permission to block the UI during either deadline.

On malformed output, unexpected EOF, or worker crash, invalidate every request owned by that worker instance, retain committed text, and show the failure. A job that loses an in-flight request fails. A job whose remaining requests were all waiting to be sent pauses unless it already has a translation failure. Never auto-replay a paid operation after losing the worker. Later batches, unit recovery and automatic rate-limit retries from the same attempt stay on its original worker. An explicit Resume, Retry or Translate can use a new instance after the old one exits. Associate callbacks with a worker-instance UUID so old pipe callbacks cannot affect its replacement.

On approved application quit, send shutdown, close stdin, and stop accepting work:

```json
{"v":2,"type":"shutdown"}
```

Worker cancels active tasks, closes HTTP clients, emits stopped, and exits. Stdin EOF has the same effect even if the parent crashed. Swift waits asynchronously up to 2 seconds, sends terminate if necessary, then force-kills only its owned child after a further second and reaps it. Never terminate by a global process-name match. The onedir helper must not leave a launcher/grandchild behind.

```json
{"v":2,"type":"stopped"}
```

Fatal process errors use a bounded code, then exit nonzero:

```json
{"v":2,"type":"fatal","code":"incompatible_protocol"}
```

Other fatal codes are `invalid_frame`, `missing_asset`, and `worker_failed`. The app does not wait for terminal events after a fatal/EOF; it resolves outstanding operations from its registry. Authentication and model failures are per-request errors and must not normally kill the worker.

## Required cross-language checks

Turn every JSON example here into a shared fixture consumed by the Swift gateway and Python worker. Add negative cases for split UTF-8 reads, embedded newlines, duplicate keys/IDs, wrong versions, unknown fields/kinds, oversize frames, corrupt JSON, stdout pollution, out-of-order completion, duplicate terminal events, cancellation races, hung worker, EOF, and no-credentials-before-ready. Tests must launch the real worker in a fixture-only mode without network access; fixture mode is unavailable in a release bundle.

A fake provider proves transport, not provider compatibility. Both live-provider and copied-bundle checks remain required by the [test plan](../rules/testing.md).

## Markdown prompt extension

The v2 worker advertises the current `translation.markdown.v5` prompt and Markdown v1 through v4 in the ready handshake. The app requires all supported assets before sending credentials.

The Markdown input has the same top-level keys as Translate: `source_language`, `target_language`, `context_before`, `context_after`, `units`. Each unit still contains exactly `unit_id`, `kind`, `text`; its kind is `markdown_inline` for a whole inline payload or `markdown_fragment` for an oversized payload fragment. These kinds are valid only with the Markdown prompt. Context carries at most 512 UTF-8 bytes on either side; each nonempty trimmed text and the sum of unit texts are at most 8,192 bytes, with 1–64 units and a 32 KiB serialized input. LF represents semantic hard breaks only; canonical input contains no CR or blank lines. Swift supplies locally normalized inline syntax and retains all node IDs, native offsets, section paths and source maps in its request registry.

```json
{
  "source_language": "en",
  "target_language": "zh",
  "context_before": "",
  "context_after": "",
  "units": [
    {"unit_id": "22222222-2222-4222-8222-222222222222", "kind": "markdown_inline", "text": "Read the **setup guide** at [Documentation](https://example.org/docs)."}
  ]
}
```

The model uses `translation-output.v1.schema.json`. For example, `阅读**安装指南**，详见[文档](https://example.org/docs)。` preserves the link and emphasizes the translated label. The worker returns accepted rows in source order.

Python enforces 32 KiB per translated unit, 128 KiB for the decoded model reply, and the requested units' line limits. For an ordinary Markdown v5 request, a partial worker result may also contain `incomplete_unit_ids`. Only the worker can add this field. Its nonempty list and the nonempty translation rows must be disjoint, in request order, and together cover exactly the requested IDs. Missing IDs, duplicate identities, and invalid row text stay unfinished. Unrequested rows never supply translations. If every requested row is unusable, the worker returns a typed error. Older prompts require a complete result. Swift checks the protected inline content and reconstructed blocks before commit. See [model workflow](model-workflow.md#model-contract-and-structural-validation).

Alignment continues to use `alignment.v1` and its existing wire schema. The app projects visible text before making that request; native ranges or AST objects never cross the pipe. Swift and Python fixtures cover prompt-kind matching, hard breaks, budgets and retained jobs.
