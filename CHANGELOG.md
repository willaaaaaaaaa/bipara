# Changelog

All notable user-visible changes to Bipara are documented here. Releases follow Semantic Versioning 2.0.0; active engineering contracts live in `AGENTS.md` and `docs/`.

## Unreleased

## 0.3.0 (2026-12-21)

### Added

- Add a native Preferences and About toolbar in Settings and route **About Bipara** to the About page showing app version, build number, source revision, repository links, MIT license, manual GitHub Releases update checks, an opt-in automatic update check toggle, and a copyable Homebrew upgrade command.
- Add Homebrew Cask distribution support (`willaaaaaaaaa/tap/bipara`) and a deterministic Cask generator (`script/render_homebrew_cask.py`).

### Changed

- Refresh the English and Simplified Chinese READMEs with Homebrew and GitHub Releases install steps, first-launch trust guidance, workflow summaries, security disclosures, and platform verification status.

### Fixed

- Quitting or closing the main window reviews documents opened while another document's save prompt is visible.
- Resuming a paused translation waits for its cancelled requests to finish in the worker. Other tabs can keep translating.
- If the worker stops, tabs waiting to send their requests pause and keep completed translations. Tabs that lose an in-flight request show Retry.
- Settings can save a valid model selected in the toolbar after an earlier toolbar selection was removed from the Settings draft.
- Saving Settings restores the previous credentials and keeps the draft editable if the preferences write fails.
- Concurrent Save As actions protect destinations with different letter casing on case-insensitive volumes.
- Plain-text planning reports whitespace that would split a composed character before saving. Document validation also detects CRLF inside single-line fields and paragraph content.
- A closed worker input pipe no longer terminates the app. An oversized worker response fails only the affected request. GLM automatic retries stop when their admission deadline expires.
- A translation saved before the first result now reopens with its original model and direction, including after cancellation or failure.
- Requests waiting for the worker use the current credential when admitted. Deleting or redirecting their configuration stops them locally.
- New Markdown plans preserve combining marks at the start of translated passages. Saved plans retain their recorded units on Open and Resume.
- Markdown translations accept bold and italic changes and keep literal punctuation readable in previews and exports. Valid passages survive a damaged or missing result in the same batch.

## 0.2.0 (2026-11-22)

### Added

- Open or paste Markdown, read the original and translation with their formatting, and export the translated Markdown. Code, commands, and link destinations stay intact.
- Switch a tab to Translation Reader for a translation-only view. Return to a paired layout at the same reading position, or copy the completed translation from the reader.
- Choose a reading theme in Settings and apply it across open documents.

### Changed

- New installations start with an empty model list. Add your own connection to start translating. Upgrades retain saved connections and the active model.
- The installer checks the candidate before replacing Bipara in Applications and refuses to overwrite a running app or install an older build.

### Fixed

- Translation accepts reordered response rows by matching their unit IDs. If a batch has missing or repeated IDs, Bipara retries the affected units within a bounded request budget and keeps completed work.
