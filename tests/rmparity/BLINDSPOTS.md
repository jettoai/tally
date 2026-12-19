# Blind spots of the Swift/Rust byte parity (tests/run-rmparity-tests.sh)

Measured against Foundation on macOS 27. Where Rust cannot reproduce Foundation it refuses to
write (exit 7 in the probe, `Unsupported` or `Error::Encoding` in the library) instead of guessing.
Re-run the runner after a macOS upgrade; a red line means Foundation changed and the model needs
re-measuring.

## JSONSerialization `.sortedKeys` (styles A and B)

Keys are ordered by CoreFoundation's string comparison (`CFStringCompareWithOptionsAndLocale`
with `en_US` and the flags in `foundation.rs`), the call Foundation's order was matched to. It
agrees with Foundation on the fixtures (ASCII, CJK paths, kana, Hangul, accents, full width, emoji,
NFC and NFD spellings, `a1`/`a01`/`a10`), on 778 random documents with non-ASCII keys and 300 with
ASCII keys, and on all 12 real `.claude.json` files on the development machine (up to 10,890 keys
each, 4 to 7 of them non-ASCII), byte for byte, in both styles. What stays refused:

- Keys for which the comparison is not a total order (a pair that disagrees with the sorted order
  among the 64 keys after each key, or two different keys that compare equal). Foundation's
  comparison is case-insensitive with a forced tie-break, which loops for some mixed keys such as
  `a4～0Ｕ@=`, `aＵ` and `Å\ご`; it then orders them by the dictionary's random enumeration order and
  gives different bytes on different runs (seen in 1 of 15 runs), so there is no single answer to
  match. Hit by every Swift write using A or B: `IntegrationsMCPServer.swift:168` (`.claude.json`),
  `CodexSessionHooks.swift:126,160` (Codex `hooks.json`), `IntegrationsStore.swift:440` (old
  `manifest.json`), `HarnessTypes.swift:176` (B). Real files: none of the 12 hit it. It takes keys
  mixing full-width letters, CJK and symbols in one object; project paths do not.
- A loop wider than 64 sorted positions is not looked for. Same write points; a loop needs keys that
  compare as near-equal, which sit next to each other, so this has not been seen.
- Off macOS the comparison does not exist, so A and B are refused there. No Swift write point runs
  off macOS.
- The flag set is one of eight that agree with Foundation on every corpus tried (Localized,
  DiacriticInsensitive and WidthInsensitive change nothing measurable); only sets with
  CaseInsensitive reproduce the loops above. If a key shape ever tells them apart the runner turns
  red on the next macOS release.
- Keys that are canonically equivalent but spelled differently (`e` plus U+0301 and U+00E9) in one
  JSON object: Rust keeps the last one, Foundation's dictionary keeps one of them, and which one is
  not measured. Write points: the same A and B ones, through the dictionary the file is parsed
  into. Real files: macOS file names are mostly NFC for CJK but Hangul and some Latin names can be
  NFD, so a `projects` map could in theory hold both spellings of one path; none of the 12 does.

## Numbers

Write points for the number items: the A and B ones above for `.claude.json`, Codex `hooks.json`
and `manifest.json` (numbers there are costs, counters and timestamps with at most 17 digits; the 12
real files hold up to 1,382 floats each and all matched), and `HarnessTypes.swift:172` for C.

- Foundation reads text with more than 17 digits (integer part without leading zeros plus the
  fraction) as a decimal and prints it back as written. Rust reproduces that for up to 30 digits and
  a power of ten within 100; wider decimals (Foundation truncates at 38-39 digits) are refused.
  Foundation itself rejects some decimals with a large exponent at parse time (for example
  `0.00000018086026311732965e-151`); Rust parses them, so an original file holding one gets a layout
  in Rust and a fresh rendering in Swift. Write point: `ClaudeJSONFormat.swift` (settings.json);
  numbers with a 100-digit exponent do not occur in Claude Code's files.
- `JSONEncoder` (style C) refuses decimal-class numbers: Foundation's decimal to double conversion
  is not correctly rounded. Write point `HarnessTypes.swift:172` encodes Swift values whose only
  non-integer number is a `Double` (`timeout`, `HarnessTypes.swift:72`), which is never decimal-class.
- A number that parses to infinity (`-1e400`) makes Foundation's writer raise an Objective-C
  exception (the app would crash there); Rust refuses it at parse time. Not in any real file.

## Layout writer

- Nesting deeper than 512 levels is refused by the Rust parser; not checked against Foundation.
  Write point `ClaudeJSONFormat.swift` (settings.json); the 12 real files nest 7 levels at most.
- Original files in encodings other than UTF-8 are refused by Rust (no layout); Foundation reads
  UTF-16 and UTF-32 but Swift's scanner then finds no layout either, so both render fresh. Same
  write point; Claude Code writes UTF-8.

## settings.json removals (ops::settings_hooks, status_line, pass_over_files)

Compared against the real static functions of `IntegrationsStore` over whole file trees.

- Base64 in a wrapped status line: Foundation's `Data(base64Encoded:)` decodes some padding shapes
  by no rule (`====` gives one byte, `YQ===` decodes, `YQ=` is nil). Rust decodes the plain forms
  (valid padding, no padding with a length that is a multiple of four, bad characters) and refuses
  the rest with `Unsupported`. Write point: `IntegrationsStore.swift:370`. The token is always written by
  the app itself (`upsertStatusLine`, canonical padding), so odd padding only appears in a file
  edited by hand.
- Prefix and suffix tests (`hasPrefix`, `hasSuffix`) are Character based in Swift; Rust compares
  bytes. They differ only when a combining mark follows the matched text (`...tally statusline`
  plus U+0301). Not in any real file.
- `String(data:encoding:.utf8)` on the decoded wrap: Rust uses strict UTF-8; a leading BOM in the
  user's own command is not measured.
- Keys that are canonically equivalent but spelled differently inside one `hooks` object: same
  dictionary question as the `.claude.json` item above.
- File ownership, extended attributes and timestamps of the rewritten file are not compared (Rust
  writes a temp file and renames, like `Data.write(options: .atomic)`; mode bits are compared).
- Orchestration is not covered here: `removeAgentHooks()`, `removeKnockHooks()`,
  `removeNotificationHook()`, `retireArtifactHook()` and `removeStatusLine()` (the instance methods)
  bind account discovery, the manifest and `UserDefaults`; only the per-file operations and the
  `from:` passes under them are byte-compared. The engine package covers the orchestration.
- How Foundation reads a settings.json (measured on macOS 27, `scan::parse_foundation`): a UTF-8
  byte order mark is skipped, one trailing comma before `]` or `}` is accepted, and of two equal
  keys the FIRST wins (the strict `scan::parse` the layout writer uses keeps the last; the layout
  is only reused when the strict parse succeeds and finds no duplicate). Double commas, comments,
  single quotes, `NaN`, leading zeros, bare fractions and control characters in strings are
  refused by both (`tests/rmparity/fixtures/settings/f3-*`). UTF-16 and UTF-32 files are not
  measured.
## File removals (package 5, fixtures/files)

- `IntegrationsStore.removeShim(_:)` is an instance method over the real `~/.tally`, so the Swift
  oracle's `shim` op restates its three composing lines (script removal, "any shim file left",
  strip block) around the real statics `removeShimScript` and `stripBlock`. The runner greps those
  three lines in `IntegrationsShim.swift` and fails when they change.
- The orchestration around the file operations (receipt union, retry list, `recordManifest`,
  `refresh`) is not compared; the retry semantics are the engine's tests (package 7).
- `String.contains` and `hasPrefix` compare Swift Characters, Rust compares bytes: a marker followed
  directly by a combining mark (`tally-skill v` + U+0301) is a different Character in Swift and a
  match in Rust. No real file has that.
- Swift's atomic write (`String.write(atomically:)`, used by `stripBlock`) replaces a symlinked
  `.zshenv` with a regular file and keeps the old mode bits; Rust copies that, measured with
  fixtures zshenv-symlink-dotfiles and zshenv-mode-0600. Ownership (uid, gid), extended attributes
  and ACLs of the replaced file are not compared.
- Error classes are compared at the plan's 2.5 granularity (`Unreadable`, `HalfOpenBlock`, `Io`),
  not by errno or message.
- Fixture modes (`chmod 000`, `555`) behave as written for a normal user; as root the permission
  fixtures would not fail the way they do here (both sides alike, so parity still holds).
## ops6: `.claude.json` MCP server, Codex hooks, Harness tools (tests/rmparity/ops6)

The Swift side is the real function (`removeMCPServer`, `editClaudeState`, `CodexSessionHooks.remove`,
`HarnessTools.remove`, `HarnessIO.replace`); what is compared is the result tree (path, mode, link
target, size, sha256) and the error class, not the message.

- Duplicate keys: Foundation keeps the FIRST of two equal keys (measured), so the Rust parser now
  does too. Keys that differ only by canonical equivalence (NFC vs NFD) stay a blind spot (see the
  JSONSerialization section above).
- `HarnessTools.remove(_:expected:)`: the `expected:` configuration check is not ported (uninstall
  has no configuration to pin). A receipt that does not match is not detected on that path.
- `installations(in:)` decoding: `HarnessManifest` is decoded with serde. Swift's `Int` accepts a
  JSON `1.0`, serde does not; a harness manifest written that way would count as invalid in Rust and
  valid in Swift (its skill file would then be treated as shared in Swift only). Tally never writes it.
- `HarnessIO.data` on a symlink or a directory is an error in both; the `.limit` of 4 MiB is the
  same constant. A file that changes size between the metadata read and the read is not simulated.
- Atomic writes: Foundation's `Data.write(.atomic)` replaces a symlink at the target with a regular
  file (measured: `codex-path-is-symlink`); the Rust port copies that. Which temporary name or
  flags Foundation uses is not observable and not compared. `editClaudeState` resolves the link first,
  so `.claude.json` links survive (`mcp-symlinked-state`).
- Races: the fingerprint retry is exercised by appending to the file from inside the edit (`perturb`
  cases); a real second writer between the last stat and the rename is not reproducible.
- `flock` blocking behaviour of `CodexSessionHooks.remove` (it waits) and the busy error of
  `HarnessIO.locked` are not driven by a second process; only the lock file they create is compared.
- Fixture folders must not start with `.claude` (`tally run` drops them); `run.sh` fails if one does.

## Alignment with ac16814 and bbb4309 (receipt decided by `owes`, shim header on line two)

Compared against the real Swift: the shim header rule (`shimScriptIsOurs`, fixtures `shim-header-*`,
`shim-crlf-*`), `shimScriptMayRemain` (`shim-other-is-looping-link-keeps-block`), `removeSkillFiles`
trying every target (`skill-files-*`), `editSettings` and `editClaudeState` reading through
`receiptFileData` (`f5-from-pass-looping-link`, `mcp-looping-link`), and the receipt passes of
completion, skill and prompt command (`*-pass-*`, oracle `pass-*` ops in tests/rmparity/files).

- A folder the process may not search (EACCES on `stat`) is stood in for by a symlink that loops
  (ELOOP): both leave `stat` failing with something other than ENOENT/ENOTDIR, and a `chmod 000`
  folder would break the runner's own tree dumps. The EACCES errno itself is not driven.
- "Thrown but no longer owed" and "owed but nothing thrown" (the two ways `owes` differs from the old
  thrown-only receipt) cannot be built with the real removers, which fail and keep the file together.
  The second one (the generic "Removal is incomplete" failure) is asserted by the Rust unit test
  `a_path_that_stays_owed_without_a_failure_is_kept_and_reported`, not by byte parity.
- Not ported, so not compared: the MCP server pass and the hook passes of `removePromptCommands`
  (`mcpServerPathOutstanding`, `promptHookPathOutstanding`), the install side (`receiptText` in
  `upsertSkill`/`upsertPromptCommand`, `shimNeedsUpdate`) and the launch-time deferral
  (`knockHookAutoFollowStatus`, `AutoFollowCandidate.status` nil). The Swift tests under
  tests/integrations cover them (S-C1, S-C2, S-I3 of receiptretrychecks.swift).
- The oracle's `pass-skill` and `pass-command` restate the call composed inside an instance method;
  the runner pins those lines (`pin_in`), as it does for `shim`.
- The header test is `hasPrefix` on Characters in Swift and on bytes in Rust: a header followed by a
  combining mark (`v` + U+0301) is "ours" in Rust and not in Swift. Tally never writes it.

## Foundation reading (`json::scan::parse_foundation`: encodings and number texts)

Compared against the real `JSONSerialization` on 1365 inputs (`fixtures/foundation_read/native.tsv`,
probe `foundation_read_probe.swift`, pinned by `tests/foundation_input.rs`), plus the settings cases
`f3-utf16le-bom`, `f3-utf16be-bom`, `f3-utf32be-bom`, `f3-utf32le-prefix-unreadable`. The reader never
reads what Foundation refuses; it refuses these shapes that Foundation reads (each row of the fixture
that does carries the rule in its last column):

- UTF-16 and UTF-32 text without a byte order mark. Foundation detects them; the reader does not, so
  a settings file written that way is unreadable here (hook kept, reported) instead of edited.
- Numbers with more than 128 fraction digits behind a long mantissa, a 39-digit mantissa that fits
  128 bits, and exponents of -129 and below on a long mantissa. Foundation reads some of them; the
  reader takes the narrower rule written in `foundation::decimal_readable`.
- Measured on one macOS (27.2.1). A later Foundation may move a limit; `foundation_read_check.sh`
  fails when it does.
