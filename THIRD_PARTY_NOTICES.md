# Third-Party Notices

Tally vendors one third-party data set, the herdr agent detection manifests listed first below.
Several techniques and patterns were also adapted from open-source projects we studied, credited
here both because their licenses ask for it where code was adapted, and because they earned it.

## herdr: Apache License 2.0

<https://github.com/herdrdev/herdr>, tag `v0.9.5`, commit `2ecf19a92fc3a7fff75b6ce3655ef04f4625ec01`.

Vendored without modification: the 22 agent detection manifests (`src/detect/manifests/*.toml`),
kept in `rust/crates/session-provider/manifests/herdr-v0.9.5/`. The manifest schema, region
selection and rule matching in `rust/crates/session-provider/` are a Rust port of herdr's
`src/detect/manifest.rs` at the same commit, with one change: a screen that matches no rule is
reported as unknown instead of idle. The full license text, the file list with SHA-256 digests and
the provenance notes are in `LICENSE` and `UPSTREAM.md` in that directory; both also ship in the
app under `Contents/Resources`. The upstream tree carries no separate NOTICE file at this commit.

## OpenUsage — MIT License, Copyright (c) 2026 Robin Ebers

<https://github.com/robinebers/openusage>

Patterns adapted (reimplemented in Tally's own Swift, closely modeled on theirs):

- **In-view drag-to-reorder** (`Tally/Views/CardReorder.swift`): plain `DragGesture` + frame
  preferences + floating lift preview instead of the pasteboard-backed `.draggable` APIs, including
  the crossing-threshold feel and trackpad-haptic discipline. OpenUsage's reorder index math in turn
  credits **crafcat7/Peakmon** (Apache-2.0).
- **Behind-window glass with a rounded mask** (`Tally/MenuBar/PinnedPanelController.swift`):
  `NSVisualEffectView` + stretchable rounded `maskImage` for the pinned panel's translucent base.

## headroom — MIT License, Copyright (c) 2026 Paul Domanski

<https://github.com/domanski-ai/headroom>

Concepts adapted (no code ported; Tally's implementation is independent Swift):

- **Config-home launching** (`tally claude` → `CLAUDE_CONFIG_DIR`/`CODEX_HOME` + exec), including
  the Keychain-namespacing gotcha that the DEFAULT home must launch with the variable unset.
- **Proven-headroom account selection** (only fresh, identity-bound readings are eligible) and the
  **auto-handoff architecture** (resident supervisor → clean terminate → additive transcript copy →
  fork-resume on the next account → rolling-window loop guard).

Where Tally deliberately differs: the app is the single usage poller (the CLI reads a published
snapshot and never calls a provider API), launching fails open instead of closed, and cap-hit
detection tails the session transcript rather than installing hooks.
