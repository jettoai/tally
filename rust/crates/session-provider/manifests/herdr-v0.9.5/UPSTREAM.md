# Upstream: herdr agent detection manifests

These 22 TOML files are copied byte for byte from herdr and are not modified.

| Field | Value |
|---|---|
| Project | herdr, <https://github.com/herdrdev/herdr> |
| License | Apache License 2.0 (`LICENSE` in this directory is the upstream file, unmodified) |
| Tag | `v0.9.5` |
| Commit | `2ecf19a92fc3a7fff75b6ce3655ef04f4625ec01` |
| Source path | `src/detect/manifests/*.toml` |
| Files | 22 manifests, 1,798 lines in total |
| NOTICE file | none in the upstream tree at this commit (`NOTICE`, `NOTICE.md`, `NOTICE.txt` are all absent) |

Behavior ported from `src/detect/manifest.rs` at the same commit: the TOML schema and its limits,
region selection, `contains` / `regex` / `line_regex` matching, the nested `all` / `any` / `not`
gates, and priority ordering (first match wins, equal priority keeps file order). Deliberate
difference: a screen that matches no rule is `unknown`; herdr falls back to `idle` for a known agent.

Notes:

- `codex.toml` contains one U+2014 inside a regex (line 117). It is kept as published, because
  it is part of the pattern.
- The manifests for `claude` and `codex` are loaded and validated but never consulted for state:
  both agents report state natively.
- The checksum block below is machine-read by the `vendored_manifest_set_matches_upstream` test and
  also works with `shasum -a 256 -c` run inside this directory.

```text
b5806b0dd21e2f5e752d0eac7f084d5ce2e3f275638cfd1234c42cc88152dc8c  amp.toml
c25fc6bae935b7582d707120915287b52d39bf81b5ab3f368cd688739c6e0325  antigravity.toml
e8b816a70edc1b5f91479acc9977f1f132a55b0c93845682611e91bdf8aa1920  claude.toml
75fe33ec735c59638da8d62e16bddd257d9959e692edb83b1f11b7f28057866a  cline.toml
d25cfddb5434259303fb0ac27b5b0e6d0558408e6901ee112bcd53de02bcda13  codex.toml
753b1f7f632d42fa21139c2767ecbb5e1078748aba2e59407ac4932d3ce36ad7  cursor.toml
250c9cea1d60bdb965dc6056f3066b785e941d60242756fbaca73b57ca6b0f85  devin.toml
d37e7c464177c0e8f3edce8d4fabc4bcc7a1874edf2c4c87a2f927888cf69ce9  droid.toml
d7013b5e772852ecc595febf964f00b4f9edcbc6047a2a5421613a154d92520d  gemini.toml
b70c652584326a1a98475a5fcef16207dee9f23b65f8e78300f4fc2bb578cb11  github-copilot.toml
8db7a8de4cd782fce26600859d78db7167399feb4c76f303104bc1bb83ab602b  grok.toml
533d21b65dea3a0c60c25d0475c9c900d28a5712b6392669a7788f75de2b6e85  hermes.toml
70f0ba4e58bc141fe69d7024013f973cd16e8616393079318914d70afeefef3b  kilo.toml
ede08c0d2d5024f7606dc0a1b2f7a9c6a0ebb99f3b6c58ca6757049856d06e05  kimi.toml
c8990f3c9d4810995be97e8df29836411e37d90f6ac9d9303f505787b504806b  kiro.toml
205b8c135584c86f9f529aa2d061109b5129085cc5c3124c6dbfe0e78fcdba43  letta.toml
3b392170ee3082051266509f575a4640bde8d693b2f37ecf52157a641bc75b28  maki.toml
b69c4d87fa9c19e3e6453b706fbe39c98a8b33ffbaa48e8cd5ae6751e9615074  muse.toml
faa82aed2d76ad856528caae04232894594b74cc903aed3e522b3e725c5f2c95  opencode.toml
949f5f3bcfeb6db1261432697dd94a9ed625a733d70c00e6fc0910372fad7c66  pi.toml
2089f70fc78c6576fd7128a00f4e7eedb85be81bde9ed73301b3b88000048961  qodercli.toml
b27aa456af228e8a4ceac74f0dd431c33b21473b69314fc672a7fba474e2a7fe  qwen.toml
c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4  LICENSE
```
