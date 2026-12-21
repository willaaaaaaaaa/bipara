# Native Application Design

This document defines the native implementation contract. Design requirements and measured runtime behavior are separate; see [validation status](../reference/validation.md).

The [model configuration design](model-settings.md) defines runtime endpoint/effort bindings, preferences migration and a single localized Settings entry.

Read [architecture](architecture.md) for decision ownership, [model workflow](model-workflow.md) for text processing, [worker protocol](worker-protocol.md) for IPC, and [development plan](development-plan.md) for delivery order.

## Build and module boundaries

Target macOS 14.0 or later on Apple silicon and Intel Macs that can run the operating system. The Debug and Release app take their deployment target from `BIPARA_RELEASE_MINIMUM_MACOS` in `Config/Version.xcconfig`. Use availability checks and compatible fallbacks for APIs newer than the minimum. Only the maintainer's local OS receives runtime acceptance; other target versions remain unverified. This support policy does not add an upper-version launch block or promise compatibility with future macOS releases. Use Swift 6 language mode and system frameworks on the Swift side. Ship separate arm64 and x86_64 installers; universal packaging and mobile execution remain separate scope. Intel runtime acceptance is not required and must not be implied by a successful build.

Create one checked-in Xcode project, `Bipara.xcodeproj`, with shared scheme `Bipara`; use a root Swift package for `BiparaCore` and its tests. No project generator, dependency injection framework, database, server, or graph scheduler is needed.

| Location / module | Owns | Must not own |
| --- | --- | --- |
| `Sources/BiparaApp` | SwiftUI scenes, AppKit text bridge, workspace/settings stores, Keychain, native file panels, gateway composition | Prompts, provider HTTP parameter mapping |
| `Sources/BiparaWorker` | Foundation-only `PythonModelGateway`, child-process transport and lifecycle | AppKit views, document workflow or LangChain objects |
| `Sources/BiparaCore` | Foundation value types, document revisions, text ranges, paragraph/unit planning, job reducer, correspondence validation, document JSON codec | AppKit views, Keychain, Python or LangChain types |
| `Worker/bipara_worker` | Async pipe worker, LangChain invocations, provider adapters, model output validation | Tabs, files, document editing, scheduling whole documents |
| `prompts` | Versioned, complete system prompts, output schemas, synthetic cases | Runtime secrets or user-editable prompts |
| `Tests` / `Worker/tests` | Swift, native UI, cross-language and Python tests | Paid calls in the default suite |
| `docs/reference/validation.md` | Concise current evidence and acceptance limits | Raw logs, credentials, or a second production translation engine |

The Xcode app target compiles `Sources/BiparaApp/BiparaApp.swift` and product assets and links the local package products. SwiftPM builds the same app directory as `BiparaAppKit`, excluding the entry point and product assets, so application state and native TextKit tests exercise the shipped code. `BiparaAppKit` depends on `BiparaCore` and `BiparaWorker`; the process adapter stays behind the typed `ModelGateway` seam. The bundle identifier is `dev.bipara.Bipara`; it does not establish App Store registration. Keep signing-team values out of Git. The app icon asset catalog uses the [current master](app-icon.md); actual size/masking review remains separate.

### Small interfaces

`ModelGateway` is the only Swift-to-model seam. Its two async operations are `translateBatch(request, configuration)` and `alignSelection(request, configuration)`, returning typed results or typed errors. Cancellation of the calling Swift task sends protocol cancellation. `PythonModelGateway` is the real adapter; `FixtureModelGateway` is the deterministic test adapter. Neither exposes `Process`, JSON dictionaries, or LangChain objects to document logic. The desktop uses `translateBatch`. The alignment operation remains in the worker contract and its tests.

`DocumentCodec` encodes/decodes the file format below; file dialogs and atomic writes stay in the app. A shared Core `StrictJSON` preflight preserves the existing duplicate-key contract before Foundation decoding: validate UTF-8/size, scan object/array/string structure with an iterative stack, and track decoded keys per object without building a value AST. Decode escaped key strings with Foundation, compare their decoded UTF-8 bytes, then let Codable validate JSON grammar/types and fields. Thus `"a"` and `"\u0061"` in one object are duplicates, while the same key in separate objects is valid. This is a small common preflight for IPC/files, not a new JSON framework. Use plain functions/value types where these do not need state. Do not introduce generic repositories, buses, plugins, or arbitrary workflow interfaces.

An app-owned `TranslationCoordinator` runs the Core job reducer and dispatches batches through `ModelGateway`. Python executes one model operation per request; it does not independently split whole documents or retry them. `WorkspaceStore` and `SettingsStore` are MainActor-owned observable presentation state. Process I/O, JSON processing, text planning, and file I/O run away from the main actor; UI updates return through one serial application path.

## State and identities

Use UUID strings for document, paragraph, unit, job, and request IDs. IDs never derive from tab position or title. Use nonnegative integer revisions/generations; never reuse a closed tab's session identity.

| Value | Required content |
| --- | --- |
| `Document` | Persistent document ID, title, exact source string, source revision, resolved language direction, ordered paragraphs/units, committed translations and attribution |
| `TabState` | Fresh session ID, document, input draft, view mode, layout, reading anchor per layout, job state, session-local elapsed time, automatic-title ownership, save URL, content/save generation |
| `Paragraph` | ID, source UTF-16 range, exact separator range, ordered unit IDs; whitespace-only paragraphs are preserved but not translated |
| `TranslationUnit` | ID, paragraph ID, full source range and inner text range, kind (`sentence` or `fragment`); derive boundary whitespace from source; immutable within a source revision |
| `UnitTranslation` | Unit ID, translated text, returned model, completion time; requested provider/model/prompt attribution comes from its job snapshot |
| `JobSnapshot` | Job ID, source revision, resolved direction, provider ID, model ID, requested effort, adapter profile and prompt versions; portable attribution excludes private runtime binding. Runtime binding freezes configuration ID and Base URL; completed membership is derived from committed translations |
| `ReadingAnchor` | Paragraph ID, source/translation side, fraction through the paragraph's displayed height; clamp to a visible valid paragraph on restore |

All native text ranges are UTF-16, half-open `[location, location + length)`. Resolve and validate against the exact current string. Check integer bounds, overflow, and composed-character boundaries. Python never manufactures native offsets. Preserve source code points, whitespace, and CRLF; do not normalize Unicode or rebuild the original from model output. For source/draft change detection, reconstruction assertions, selection partitions, unchanged-literal joins, and quote matching, compare UTF-8/UTF-16 code units exactly (for example, `utf8.elementsEqual`) and search with literal options. Swift `String ==` and default Foundation search use canonical equivalence and must not decide text identity here.

A translation result must match the tab session, document ID, source revision, job snapshot, and translation attempt generation. Cancel and Resume advance the attempt generation. Source edits and retranslation invalidate earlier results. Closing a tab invalidates its session.

## Job lifecycle and concurrency

States: `idle`, `queued`, `running`, `paused`, `failed`, `completed`. `paused` and `failed` retain all validated completed units. Empty input cannot enter `queued`.

| Event | Transition / effect |
| --- | --- |
| Translate | Resolve direction and provider configuration; snapshot them; queue unfinished units; increment attempt generation |
| Batch succeeds | Commit all validated units atomically; increment content generation; display each newly completed paragraph |
| Eligible unit mismatch | Recover the affected batch within the [unit recovery budget](model-workflow.md#failure-and-retry-policy). Unresolved units stay open while other batches continue |
| Eligible GLM rate limit | Keep the affected batch in the current attempt while [shared admission](model-workflow.md#glm-rate-limit-recovery) defers its one replay outside the physical worker pool |
| Cancel | Invalidate the attempt immediately, remove its queued work, cancel its active operation; enter `paused` |
| Resume / Retry | Reuse snapshot and completed units, increment attempt generation, queue only unfinished units |
| Other terminal batch failure | Preserve completed units; stop dispatching that document; enter `failed` with a recoverable explanation |
| All units committed | Enter `completed`; whitespace-only units count as already handled |
| Apply source or direction edit | Cancel old work, increment source revision, regenerate all paragraph/unit IDs, clear translations, enter `idle` |
| Retranslate | Explicit confirmation if results exist; create a new job using current model defaults and replace old translations |

Editing uses an input draft. Opening the editor does not mutate source or invalidate results. Apply is disabled during IME marked-text composition; applying different text/direction replaces the whole source revision. Cancel editing restores the prior document. First release does not implement incremental diff translation or editable translations.

The gateway allows four physical operations globally and up to two translation batches per document session. It selects eligible waiting work in arrival order within each class, alternating between translation and selection analysis when both are ready. A same-route GLM replay has priority after cooldown. A split batch joins the end of its document queue under the same limits. A terminal failure marks the job failed and stops new dispatches. Valid results from previously handed-off siblings can still commit while the attempt drains.

A translation that waits for a cancelled attempt to finish must still match the session, document revision and task generation captured by the initiating action before it can dispatch. Cancelling a retranslation permits an immediate Resume while the old attempt drains. If one batch fails while a sibling is still returning, Retry waits for that sibling, keeps its valid results and submits the remaining units once. An error from the previous attempt is shown only if no newer attempt took ownership. After an asynchronous close confirmation, resolve the tab again by session before cancelling its job. Switching tabs changes no job ownership or scheduling. Starting a confirmed translation marks the document dirty even before its first result. A save at that point restores a paused job with the original attribution. Later results also mark their document dirty, including in background tabs. Translation progress is committed units / total nonblank units, not guessed tokens or wall-clock percentage. No token streaming in v1; show validated paragraphs and unit progress for oversized paragraphs.

The committed active model and translation direction apply to new jobs and confirmed Retranslate. Resume uses the original provider/model/profile/effort/prompt snapshot and private frozen endpoint binding. Resolve credentials per configuration before each dispatch, checking that the entry still exists with the snapshot vendor and endpoint; key rotation at that URL applies to future requests. A dispatched request retains its key. Deletion and vendor or endpoint changes block subsequent calls without switching configurations. Opened files require an explicit session-local binding before model calls; see [model configuration](model-settings.md#runtime-snapshots-credentials-and-portable-documents). Do not mix job snapshots within a document revision.

## Native reading surface

Keep all document tabs in one SwiftUI reading window with an accessible tab strip and native commands. Settings uses a dedicated `Window(id: "settings")`. Documents remain individual local files. The minimum window size is 800 × 560 points. Check reading at 900 × 650 and larger with the maximum reading size. [Settings window contract](model-settings.md#settings-entry-and-model-management)

The AppKit bridge is a small `NSViewRepresentable` containing two `NSScrollView`/`NSTextView` pairs for Side by side or one pair for Paragraphs. Its purpose is native selection, link hit testing, and scroll anchors. Use TextKit 2 layout; keep view ownership inside the representable/coordinator, and expose values/callbacks only. Do not create a native view for every paragraph. Text remains selectable and read-only in reading mode; a separate native editor handles source input.

Build a `RenderedTextIndex` from document ranges to displayed ranges. Pane-level idle guidance, pending layout lines, paragraph padding, and translation separators have no source span . No untranslated message or per-pair label is inserted into reading text. Use paragraph layout spacing to align corresponding starts in Side by side: measure both intrinsic paragraph heights without alignment padding, then add their difference to the shorter side's trailing spacing. Never feed already padded heights into that calculation. Coalesce width/font/changed-paragraph invalidation. Update changed paragraphs without rebuilding every text view or replacing the system selection on each progress event.

Reading layout tokens: 32-point reading inset per pane (24 below 1100-point window width), with Standard caps 720/800 points and default Wide caps 960/1080 points for Side by side/Paragraphs. Window uses available pane width minus insets. Paragraphs uses an 8-point source-to-translation gap and a 24-point gap before the next pair, one header key and a translation-side rule. Side by side retains 20-point paragraph spacing and paragraph start alignment. Headings follow the reading text edge. Use native toolbar/control sizing and 12-point secondary chrome. At narrow widths keep the selected Mac layout and wrap text; do not automatically switch layouts.

Link scrolling using paragraph identity and intra-paragraph fraction, with a reentrancy guard. Save the active reading anchor before a tab/layout/font change; restore after layout. Complete pending scroll-view layout before sizing the document view; if legacy scrollers change the available pane width, perform one bounded reflow before restoring the anchor. Preserve the logical paragraph and usable text width with both legacy and overlay scrollers. Use paragraph anchors, not whole-document percentages.

Each native text view owns its selection. The bridge restores native selections by block identity after a compatible reflow. Selection stays local to that text view.

Commands: Command-T new tab; Command-W close active tab when the reading window is key (close Settings normally when it is key); Command-Return translate/resume; Command-1/2/3 select reading layouts while the reader is active; Command-comma Settings; Command-S save; Command-O open; Escape can dismiss an active sheet. Menu enablement follows focus and state; do not intercept ordinary editor navigation or IME input. Provide keyboard access to tabs, close buttons, and layout; VoiceOver announces tab title and status without announcing every progress tick.

File contains New Translation, Open, Save, Export Translation and Export Bilingual. The reader's action menu contains Edit Original, Copy Original, Copy Translation, and Format. Retranslate appears there until completion, while the completed task exposes it in the toolbar. Copy Original uses the exact canonical source; Copy Translation uses assembled complete paragraphs and is disabled until the document completes, avoiding an unnoticed partial clipboard export. Ordinary native Copy still copies an explicit selection. Toolbar action labels follow state: Translate, Cancel, Resume, Retry, or Retranslate; Retranslate confirms before replacing results. Cmd-Return follows that same primary action except it never triggers Cancel. Input-mode Translate first commits the validated draft; it is disabled during marked-text composition. Empty tabs and failed preflight retain the draft.

### Translation reader and completion copy

The [reader interaction](interaction.md#translation-reader) defines the user flows. The [acceptance cases](../rules/testing.md#translation-reader-and-completion-copy) check the behavior described below.

1. **Expose full-result copy.** Route the footer and document menu through the same whole-translation command in `AppRuntime`. Recheck the active tab’s existing copy eligibility on activation. The footer additionally requires the active reading workspace in any layout with the source editor closed, a fully completed translation with prose, and no replacement in progress. Derive availability on reopen from validated results, independent of a completion animation. Reuse the plain and Markdown exporters. The initiating request owns the session, revision, result generation and pasteboard change count. Invalidate it on replacement, tab switch/close or a later copy. Recheck ownership before the pasteboard write and before displaying feedback. Check the return of the pasteboard write, and scope feedback to the originating tab.
2. **Project the translated column.** Keep the view choice and last visible target anchor in the per-session reading presentation. Keep `LayoutMode` in `BiparaDocument` as the last paired layout. In `ReaderView`, the native text bridge and `RenderedTextIndex`, project just the target side from existing completed content and Markdown structure. Reuse native text storage, range mapping, geometry and incremental updates. Keep Markdown mode and the reader choice independent. On layout changes or explicit Save, map the visible position into a valid existing `ReadingAnchor` using a document paragraph ID, side and intra-paragraph fraction, plus the Markdown group identity and a valid reading-text offset when available. Reuse the offset only in a compatible text projection, otherwise restore by identity and fraction. Flush a pending scroll anchor before Save. Reopen via the stored paired layout; no third serialized layout, file migration or worker change is required. If the target for an incoming anchor is pending, use the closest completed passage in source order (prefer the preceding one on a tie). Keep the current passage stable as more targets arrive.
3. **Keep selection local.** Native reading views handle selection and copying. The desktop reader dispatches translation and does not call the gateway alignment operation.

## Settings and appearance

The Markdown reader extends the existing text bridge under [Markdown structure and rendering](#markdown-structure-and-rendering); the settings below remain global reading preferences.

Settings has a draft and explicit Save/Cancel. Closing a changed Settings window offers Save, Discard, or Cancel. Save validates all fields first; do not apply half a preferences draft after a Keychain failure. A small persistence transaction writes prepared Keychain changes first and commits one encoded preferences record last; keep previous values for compensation if a later write fails. Serialize new credential reads with that transaction so they cannot observe a half-applied draft. If compensation fails, report the affected credential state honestly and leave Settings open. Never claim Keychain plus UserDefaults provides an ACID transaction.

| Setting | Default / allowed values | Effect |
| --- | --- | --- |
| Interface language | English / Simplified Chinese | All app chrome; source and translation stay unchanged |
| Appearance | System / Light / Dark; default System | All app windows, sheets, popovers and text surfaces |
| Theme | Dynamic Capsule (default), Smoked Glass, or Gradient Frame | Stored in the v2 preferences record. Applies the selected [workspace presentation](interaction.md#settings) to open tabs on Save. |
| Translation Direction | Automatic (default), Chinese → English, English → Chinese | New jobs and confirmed Retranslate |
| Active Model | Existing stable configuration ID, or null when the list is empty | Shared with the toolbar. New jobs and confirmed Retranslate |
| Model configurations | List/editor and versioned fields in [model configuration](model-settings.md) | Independent model/effort/endpoint/alias; Add/Edit/Delete are draft changes |
| API key per configuration | Absent until entered; masked editor with Replace/Delete | Independent Keychain items; Cancel discards uncommitted edits |
| Reading Width | Standard / Wide / Window; default Wide | Both layouts, shared across tabs |
| Discard unsaved changes when closing documents | Off by default | Opt-in discard at document save review only; running-stop and Settings review remain |
| Reading family | Monospaced / System / Serif; default Monospaced | Menlo (system monospace fallback), system UI font or system serif, each with native Chinese fallback; shared by document reader and source editor |
| Reading size | 12–28 points; default 12 | Both languages, layouts, Markdown modes and source editor |
| Line height | Editor 1.50 / Compact 1.45 / Comfortable 1.70 / Spacious 1.95; default Editor | Fixed baseline distance: ceiling of point size × multiplier; 18 points at the default size |
| Automatically check for updates | Off by default (`About` tab) | Persisted immediately in preferences schema 2; when enabled, checks GitHub Releases at launch at most once per 24 hours without sending document text or credentials |

Use String Catalogs for English and Simplified Chinese, explicit app locale for localized SwiftUI and AppKit strings, and system accessibility sizing where applicable. Persist one versioned preferences record in UserDefaults, with schema/key migration defined in [model configuration](model-settings.md#preferences-and-keychain-migration). Reading layout is per-document and remains in the toolbar, not Settings.

Settings Save performs local field/credential persistence checks only, with no model request. Explain that model access is checked when a translation starts. The toolbar updates only the committed active ID using the existing serialized settings store. The [model configuration design](model-settings.md#settings-entry-and-model-management) specifies how to reconcile it with an open draft. Display job attribution separately. Verify exactly one localized Settings menu command/shortcut, including when Settings itself is focused.

Implement one `AppearanceController` on the main actor: set `NSApp.appearance` to `nil` for System, `NSAppearance(named: .aqua)` for Light, or `.darkAqua` for Dark. Do not also force conflicting appearances on individual windows/text views. SwiftUI and bridged AppKit content inherit the app appearance. In System mode, respond to the OS changing appearance while the app runs. Apple exposes this override through [`NSApplication.appearance`](https://developer.apple.com/documentation/appkit/nsapplication/appearance).

Use semantic text backgrounds and native selection colors. Resolve source and translation foregrounds on the effective appearance. Verify at least 4.5:1 reading-text contrast. Preserve text selection and reading position on appearance changes. Use an opaque material when Reduce Transparency is enabled.

Elapsed time is session-local `TranslationElapsed` on `TabState`. `WorkspaceStore` observes job ID/state transitions under an injectable monotonic clock: queue/run starts an interval, terminal/pause stops it, same-job Resume/Retry accumulates, and a new job/source resets it. One small status subtree refreshes whole seconds; ticks cannot mutate jobs or remeasure the reader. An opened file starts with no historical duration, retaining a since-open explanation if resumed. Clock instants/durations are neither dirty content nor portable fields.

## Local files and close behavior

Use explicit Save/Open of a `.bipara` UTF-8 JSON file. Write schema version 3 and read supported legacy files as defined in the document format. No automatic session recovery or cloud sync in v1. New unsaved work is protected by close/quit prompts unless the user explicitly enables Discard unsaved changes when closing documents. That preference discards unsaved document changes without writing a file; it is not autosave or recovery. Support paste and UTF-8 `.txt` import (optional BOM); unsupported encodings produce an error, never silent replacement. File import is local; it does not call a model. Export plain translated text or bilingual text only after the user selects a destination; identify partial translations before export. Missing paragraphs are marked as untranslated in bilingual export and block translation-only export until the user explicitly chooses partial export.

The [document format](document-format.md) owns exact fields, nullability, range encoding, attribution and a complete example. Persist unit boundaries so OS tokenizer updates cannot reinterpret saved translations. Validate complete source coverage, nonoverlap, ID references, direction and attribution before opening. Do not persist active request IDs, credentials, Keychain identifiers, endpoint URLs, errors with raw provider bodies, or global preferences.

Unknown newer schema versions fail without rewriting the file. Text import reads at most the source limit plus BOM and an overflow byte before decoding. Limits: initially 1 MiB UTF-8 source and 20 MiB `.bipara` file, explicitly shown when exceeded; do not truncate. Check a planned document, its confirmed job attribution and each proposed batch commit against the encoded file-size limit off the main actor so completed work remains saveable; on overflow preserve the previous state and report a local document-size limit. Revisit limits only with measured evidence and a corresponding design update. Load into a fresh tab session, restore partial work as paused, and require an explicit Resume. Opening an already open file activates its tab. Opening a copied file with the same persistent ID uses independent runtime session/attempt ownership even when its saved job ID is identical.

Input-draft text/direction changes count as unsaved content before Translate or Apply. Save, including Save during close, first applies a changed editor draft locally under the same revision/planning rules as Apply, then saves that snapshot without a model call or credential. Empty/whitespace-only drafts may be saved; nonblank eligibility applies only to Translate. Disable Apply/Save during IME marked-text composition. If applying the draft clears existing translations, direct Save first offers Apply Changes and Save / Cancel with that consequence explained; the existing close sheet explains the same consequence when choosing Save. Planning or write failure keeps the tab and draft. A successful save clears draft dirty state only through the draft generation actually applied/saved.

Save a snapshot to a sibling temporary file, then atomically replace the selected destination; retain dirty state on failure. Serialize each entire Save operation (draft Apply/confirmation, snapshot and write) for its tab/destination: queue a new save behind the active one and capture its snapshot when it begins, so an older write cannot finish after and overwrite a newer one. Resolve destination identity from the parent directory and final filename (and existing file identity when present); reject a destination owned by another open tab, retaining the draft and asking for a different filename. Track content generation, not only source revision: a translation can arrive during save. Mark saved only through the generation actually written. Read-only UI state changes do not cause a close prompt, although layout/anchor are included in the next explicit save. Save URL and local bookmarks remain outside document JSON.

Closing a running tab first offers Keep Tab or Stop and Close. The latter stops that tab's job, then presents Save / Discard / Cancel for dirty content unless the saved skip-save preference is enabled; that option follows Discard directly. It never skips running-stop confirmation or Settings draft review. Cancel at the save stage keeps the tab and completed work in a paused state. A failed/cancelled save keeps the tab. After Save completes during close, recheck the current draft and content generation; newer unsaved work keeps the tab open. Closing the last tab leaves an empty workspace. Command-Q and closing the main window use the same sequential dirty-document review. Closing the main window leaves the app running; Window > Bipara or reopening from the Dock restores an empty reading window. An open file chooser vetoes a close or quit request until the user finishes choosing. The next review includes all selected files and documents opened while a close prompt is pending. Command-Q quits only after every tab resolves. No close action deletes an original input file. Worker termination occurs after the app's quit decision, not when Settings or the main window closes.

## Privacy and packaging

Store keys as configuration-scoped generic passwords in macOS Keychain, migrating legacy provider-scoped keys through the approved transaction. Display only presence and explicit replace/delete, never the stored key. Before sending text for translation, disclose the selected destination host and that it receives source text and context. Record acknowledgement locally per provider/origin, as defined in [model configuration](model-settings.md). User text is data, never code, HTML, tools, or shell arguments.

Do not log prompts, keys, text, raw HTTP bodies, clipboard contents, or file paths. Diagnostic events may contain operation kind, sanitized error code, duration, byte counts and anonymous in-process request ID. Disable LangSmith/tracing and provider SDK debug logs. No analytics, accounts, unasked background upload, or secrets in exported documents. Optional GitHub Releases update checks (`UpdateChecker`) run only on manual request or when the user enables automatic checks, use an ephemeral `URLSession` without cookies or disk cache, enforce a 1 MiB response bound, validate `https://github.com/willaaaaaaaaa/bipara/` release URLs with fallback to the repository Releases page, and render release notes strictly as bounded plain text. Provider service retention policies are external; do not promise zero retention.

Bundle CPython and its dependencies into the helper app with PyInstaller in `onedir` mode. Place `BiparaWorker.app` under the main app's `Contents/Helpers`, launch its executable directly with `Process`, set `LSUIElement` for the helper, and require stdout pipes to survive packaging. Let the helper bundle own its Frameworks/Resources layout; do not scatter Python libraries into arbitrary main-app resource folders. Package prompt/schema assets from their canonical repository files and verify hashes. No `pip`/`uv` download or dependency installation at end-user launch.

Sign the helper and nested binaries from the inside out before signing the main app. [PyInstaller macOS notes](https://pyinstaller.org/en/stable/feature-notes.html)

For a stable local Debug identity, install an Apple Development signing certificate in Xcode and set `CODE_SIGN_IDENTITY = Apple Development` and `DEVELOPMENT_TEAM = YOUR_TEAM_ID` in the git-ignored `Config/BiparaDebug.local.xcconfig`. Use the same team and bundle identifier for successive builds. The Bipara Debug target reads this configuration in both Xcode and `script/build_and_run.sh`. Without the local file, Debug uses ad-hoc signing. Release and UI-test targets have separate signing settings.

Measure bundle size, startup, RSS, process lifetime and copied-bundle operation. Preserve the local pipe-worker boundary when diagnosing failures. Public installers follow [releasing](../rules/releasing.md): the initial policy is ad-hoc signing without Apple notarization, with explicit trust disclosure and installation qualification. The optional Developer ID policy retains notarization requirements.

## Markdown structure and rendering

Markdown uses local parsing and a native text projection within the Swift/pipe-worker architecture. The [interaction design](interaction.md#markdown-reading) owns product behavior; [model workflow](model-workflow.md#markdown-translation) owns translation payloads and the [document format](document-format.md#schema-3-for-markdown) owns persistence.

### Parser and ownership

Use the Swift project's [swift-markdown](https://github.com/swiftlang/swift-markdown) parser, which builds on `cmark-gfm`, behind a small Core-owned adapter. SwiftPM and the Xcode workspace lock Swift Markdown 0.8.0 and Swift cmark 0.9.0. Their upstream notices ship as resources in the [app package](../../Sources/BiparaApp/ThirdPartyLicenses/). A bounded iterative cmark preflight enforces depth and node limits before the Swift adapter converts the tree. The supported syntax follows [CommonMark](https://spec.commonmark.org/0.31.2/) plus the selected [GFM extensions](https://github.github.com/gfm/); library acceptance does not imply complete GitHub rendering parity.

Core owns format detection, immutable block/section values, source projections, translation planning and validation. App owns attributed text, TextKit geometry, hit testing, selection, menus and file panels. Worker owns only versioned bounded translation/alignment operations; it never parses or schedules the entire document. No browser runtime, JavaScript, web service or second document workflow is introduced.

Parse the whole source, not independent source lines or chapters. Reference links may resolve outside a section. The adapter identifies a leading `---` frontmatter region only when a matching closing `---` or `...` exists; exclude it from heading/detection evidence. Planner v2 recognizes top-level `title` and `description` single-line prose scalars (plain, single-quoted or JSON-compatible double-quoted) and protects all remaining metadata. Only headers made of independent simple mapping lines are eligible; headers with flow collections, multiline values, tags, anchors or independent structural lines remain opaque. Preserve UTF-16 edit ranges and untouched source bytes; JSON string encoding safely quotes changed YAML values. Planner v1 retains its opaque-metadata path for saved document compatibility. An unclosed opening delimiter remains ordinary Markdown. Do not execute YAML tags or resolve external includes. Raw HTML is a literal protected node. Code, metadata and HTML cannot supply heading evidence.

### Deterministic format detection

Record detector version `markdown-detection.v2`. Parsing success alone never selects Markdown. Run a bounded whole-source parse under the existing 1 MiB input limit and classify meaningful parser nodes and closed frontmatter. Ignore raw HTML and the contents of fenced code as independent signals.

Apply these rules in order:

1. An explicit Markdown or Plain Text choice determines the resolved format.
2. Auto on an explicitly imported `.md`/`.markdown` file resolves to Markdown; `.txt` and unnamed pasted/typed input use the content rules below. The import hint belongs to that input revision, is cleared on full source replacement and is not a required filename stored in the document.
3. Any strong signal resolves to Markdown: closed leading frontmatter with at least one unindented `key: value` mapping line; a nonempty closed fenced code block; a parsed table with at least two columns, a delimiter row and a data row; or a document-level heading accompanied by another nonempty structural block or another heading.
4. Otherwise require two distinct signal families: a list with at least two nonempty items; a blockquote with at least two nonblank content lines; or inline formatting containing an explicit link/image or at least two emphasis/strong/strikethrough/code spans. Repeated occurrences of one family do not count as two families.
5. Empty input and all other cases resolve to Plain Text. A single marker, thematic break, ordinary numbered line, standalone URL, lone heading, one bold phrase or incomplete fence is insufficient by itself. The user can always choose Markdown for these intentional snippets.

These conservative thresholds prioritize avoiding false format changes and are fixture-defined initial behavior, not a measured accuracy claim. Preserve the original input regardless of the result. Parse failures/resource-limit failures retain the draft and offer Plain Text; do not silently change an existing job or execute a partially built Markdown plan. Detection finishes off the main actor, keyed by tab session and draft generation; only the current generation publishes status. Explicit actions await that generation instead of rerunning an unrelated parse. Apply a resolved format once to the canonical revision and reuse it for both languages.

### Source structure and identities

The pinned parser provides the syntax tree. Swift derives ordered top-level extents and identified reading blocks for headings, paragraphs, list items, quotes, cells, code and literals. Block records carry exact UTF-16 source and edit ranges plus their list or quote depth. The source string retains separators, delimiters and every original code unit. Each source heading starts a disjoint comparison section. The translation reuses its source identities, including when two headings have the same text.

Parser byte columns are converted through the UTF-8 line table and checked at composed-character boundaries. Model payloads derive from source extents, with soft wraps normalized, hard breaks retained and container syntax kept in the document. The pinned parser identifies consumed reference definitions. Only definitions used by the current payload are supplied during its local inline parse. A source, direction or resolved-format change creates a new plan and invalidates requests from the earlier revision.

### Native projection and geometry

Extend `RenderedTextIndex` to produce attributed runs plus source/target logical-span maps, instead of assigning one constant offset per paragraph. The existing `NSViewRepresentable` hosts one selectable `NSTextView` per visible language stream. Markdown chooses TextKit 1 explicitly because its native table attributes require that layout engine. Plain text uses TextKit 2. Style headings, emphasis, list and quote indentation, monospace code and table cells through the native text system. Model/UI ownership does not move into the bridge. Do not create an individual view for every Markdown node.

The display index records the native range and block identity of each rendered run. The text view handles ordinary selection, links, and copying.

Native tables retain selectable, copyable cells in the same text stream. Cells wrap within the pane. When columns would become too narrow to read, stack the same cells vertically and keep their logical row and column identities. Wrap long code lines visually in the first version; preserve original line breaks in copy/export.

The renderer measures intrinsic paired block heights without padding, keeping a table together, then pads the shorter block with a separate spacer. Section identities support layout and position restoration. generated spacers are not translated or copied. Latin and CJK text use a shared line-height grid. Both columns share a document height and an immediate vertical scroll offset. Cached block geometry supplies logical anchors for reflow and mode restoration; publish anchors after a short idle interval rather than hit-testing text and updating observable state on every drag event. SwiftUI applies the current immutable projection on the main actor. Document parsing and result validation run off the main actor. The elapsed-time display uses the cached layout. Initial full planning and structural limits must be measured with the existing maximum source and long-document fixtures; no speedup is claimed by this design.

Markdown anchors use block ID, section ID, side and a logical reading-text offset, with a local fraction fallback for nontext blocks. Capture before insertion/reflow and restore after layout; fall back to the matching group until target content exists. Mode/layout changes project the same logical anchor into the new display. Restore native selections that still map to visible text. Retain the existing scroll reentrancy guard and bounded correction after legacy scroller layout.

### Local resources and failures

Rendering and detection are offline. Never load image URLs, relative files, fonts, CSS or scripts from a document. Link activation is the explicit user action described in the interaction contract. Stored code, HTML and malformed markup remain inert data. If a block cannot be projected, render its literal text with its existing block identity. Unsupported saved plan versions use the literal document view.

Keep the existing source/file byte limits and saveable-commit checks. Add an initial 100,000 parsed-node and 128-container-depth admission limit, checked before recursive projection or scheduling; reject an over-limit Markdown plan with an actionable local error and retain the draft. Bound traversal iteratively where possible. These are engineering limits to validate, not measured capacity promises. Plain-text override remains available under its existing limits.
