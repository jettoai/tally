#!/bin/bash
# Measures how long account operations (Update this account, Retry, a renewal sign-in) take from the
# click to the row changing, from the anonymous `account_operation ` lines the app logs
# (Tally/Core/AccountOperationTiming.swift), and compares two builds.
#
#   measure-account-operations.sh --app <abs path to Tally Dev.app> --label <baseline|candidate> --out <dir>
#       Records the build (source SHA, binary path, mtime, sha256, Claude CLI version, the Codex CLI's
#       path), streams the app's lines to <dir>/<label>/raw.log, opens the app in the background
#       (`open -g -n`), and waits while a person clicks. Press Enter to stop: the stream and only the
#       process this script started are ended, then the summary is written. It moves no cursor and
#       sends no input. Run it in a test macOS account or VM so the defaults and CLI homes are the
#       test's own, one app binary at a time.
#   measure-account-operations.sh --summarize <raw.log> --label <label> --out <dir>
#       Summary only, from an existing log.
#   measure-account-operations.sh --compare <baseline dir> <candidate dir>
#       Side-by-side table of the two summaries.
#   measure-account-operations.sh --selftest
#       Runs the summary on a built-in fixture and checks the numbers against hand-computed values.
#
# Honest limits: `row_landed` is the store write plus onChange, not pixels on screen; a stage nobody
# could time (Terminal hand-off, a failed spawn, an exit that never came) counts under `missing`, it is
# never filled with 0. A negative exit_to_landed means the row landed before the process was gone.
set -euo pipefail

PREDICATE='subsystem == "ai.jetto.tally" AND category == "poll" AND eventMessage BEGINSWITH "account_operation "'

# stdin: lines containing `account_operation ...`; stdout: TSV group, segment, n, missing, p50, p95, max.
summarize_lines() {
  sed -n 's/.*\(account_operation .*\)$/\1/p' | awk '
    function seg(g, name, a, b, sign,   key, v) {
      key = g SUBSEP name
      if (!(key in seen)) { seen[key] = 1; order[++norder] = key }
      if ((id SUBSEP a) in val && (id SUBSEP b) in val) {
        v = (val[id, b] - val[id, a]) * sign
        cnt[key]++; sample[key, cnt[key]] = v
      } else { miss[key]++ }
    }
    function pct(key, p,   n, i, j, t, rank, arr) {
      n = cnt[key]; if (n == 0) return "-"
      for (i = 1; i <= n; i++) arr[i] = sample[key, i]
      for (i = 2; i <= n; i++) { t = arr[i]; for (j = i - 1; j >= 1 && arr[j] > t; j--) arr[j+1] = arr[j]; arr[j+1] = t }
      rank = int(p * n); if (rank < p * n) rank++; if (rank < 1) rank = 1
      return arr[rank]
    }
    function flush(   p, k, g, lastExit, lastP, rd) {
      if (id == "") return
      g = prov[id] "/" opk[id]
      seg(g, "click_to_landed", "click", "row_landed", 1)
      seg(g, "enqueue_to_acquire", "enqueue", "acquire", 1)
      lastExit = ""; lastP = -1
      for (p = 0; p <= maxp[id]; p++) {
        if (!((id SUBSEP "ps" p) in has) && !((id SUBSEP "pe" p) in has)) continue
        # per-process: both ends are keyed by process number (0 = no process number, a missing start)
        if (p == 0 || !((id SUBSEP "ps" p) in has)) { miss[g SUBSEP "spawn_to_exit"]++; if (!((g SUBSEP "spawn_to_exit") in seen)) { seen[g SUBSEP "spawn_to_exit"] = 1; order[++norder] = g SUBSEP "spawn_to_exit" }; continue }
        key = g SUBSEP "spawn_to_exit"
        if (!(key in seen)) { seen[key] = 1; order[++norder] = key }
        if ((id SUBSEP "pv" p) in val2 && (id SUBSEP "ev" p) in val2) { cnt[key]++; sample[key, cnt[key]] = val2[id, "ev" p] - val2[id, "pv" p] }
        else miss[key]++
        if ((id SUBSEP "ev" p) in val2) { lastExit = val2[id, "ev" p]; lastP = p }
      }
      # first process start after the place was taken
      key = g SUBSEP "acquire_to_spawn"
      if (!(key in seen)) { seen[key] = 1; order[++norder] = key }
      if ((id SUBSEP "acquire") in val && (id SUBSEP "pv" 1) in val2) { cnt[key]++; sample[key, cnt[key]] = val2[id, "pv" 1] - val[id, "acquire"] } else miss[key]++
      key = g SUBSEP "exit_to_landed"
      if (!(key in seen)) { seen[key] = 1; order[++norder] = key }
      if (lastExit != "" && (id SUBSEP "row_landed") in val) { cnt[key]++; sample[key, cnt[key]] = val[id, "row_landed"] - lastExit } else miss[key]++
      if (opk[id] == "relogin") {
        seg(g, "landed_to_read_enqueue", "row_landed", "read_enqueue", 1)
        seg(g, "read_enqueue_to_landed", "read_enqueue", "read_row_landed", 1)
        seg(g, "click_to_read_landed", "click", "read_row_landed", 1)
      }
    }
    {
      i = 0; id = ""; ms = ""; stage = ""; proc = 0; part = ""; pv_ = ""
      for (i = 2; i <= NF; i++) {
        split($i, kv, "=")
        if (kv[1] == "id") cur = kv[2]; else if (kv[1] == "provider") pr = kv[2]; else if (kv[1] == "op") o = kv[2]
        else if (kv[1] == "stage") stage = kv[2]; else if (kv[1] == "ms") ms = kv[2]
        else if (kv[1] == "proc") proc = kv[2] + 0; else if (kv[1] == "part") part = kv[2]
      }
      if (!(cur in known)) { known[cur] = 1; ids[++nids] = cur; prov[cur] = pr; opk[cur] = o; maxp[cur] = 0 }
      key = (part != "" ? part "_" : "") stage
      if (stage == "process_start" || stage == "process_exit") {
        # shortcut: a read after a sign-in (part=read) keeps its enqueue, acquire and landing but its processes are not summarized, raise it if they are wanted.
        if (part == "") {
          if (proc > maxp[cur]) maxp[cur] = proc
          has[cur, (stage == "process_start" ? "ps" : "pe") proc] = 1
          if (ms != "none") val2[cur, (stage == "process_start" ? "pv" : "ev") proc] = ms + 0
        }
      } else if (ms != "none") val[cur, key] = ms + 0
    }
    END {
      for (n = 1; n <= nids; n++) { id = ids[n]; flush() }
      for (n = 1; n <= norder; n++) {
        key = order[n]; split(key, parts, SUBSEP)
        printf "%s\t%s\t%d\t%d\t%s\t%s\t%s\n", parts[1], parts[2], cnt[key] + 0, miss[key] + 0, pct(key, 0.5), pct(key, 0.95), pct(key, 1)
      }
    }' | sort
}

write_summary() {  # raw.log, out dir (label dir)
  local raw="$1" dir="$2"
  { printf 'group\tsegment\tn\tmissing\tp50_ms\tp95_ms\tmax_ms\n'; summarize_lines < "$raw"; } > "$dir/summary.tsv"
  column -t -s "$(printf '\t')" "$dir/summary.tsv" > "$dir/summary.txt"
  echo "ops in log: $(command grep -c 'stage=click ' "$raw" || true)" >> "$dir/summary.txt"
  cat "$dir/summary.txt"
}

compare() {  # baseline dir, candidate dir
  awk -F'\t' '
    FNR == 1 { next }
    FILENAME == ARGV[1] { b[$1 FS $2] = $3 " (miss " $4 ") p50=" $5 " p95=" $6 " max=" $7; keys[$1 FS $2] = 1; next }
    { c[$1 FS $2] = $3 " (miss " $4 ") p50=" $5 " p95=" $6 " max=" $7; keys[$1 FS $2] = 1 }
    END { for (k in keys) { split(k, p, FS); printf "%s\t%s\tbaseline: %s\tcandidate: %s\n", p[1], p[2], (k in b ? b[k] : "n/a (no such entry or stage)"), (k in c ? c[k] : "n/a") } }
  ' "$1/summary.tsv" "$2/summary.tsv" | sort
}

selftest() {
  local dir; dir=$(mktemp -d)
  cat > "$dir/raw.log" <<'LOG'
account_operation id=aaaaaaaa provider=claude op=update stage=click ms=0
account_operation id=aaaaaaaa provider=claude op=update stage=enqueue ms=3
account_operation id=aaaaaaaa provider=claude op=update stage=acquire ms=1200
account_operation id=aaaaaaaa provider=claude op=update stage=process_start ms=1210 proc=1
account_operation id=aaaaaaaa provider=claude op=update stage=process_exit ms=5200 proc=1
account_operation id=aaaaaaaa provider=claude op=update stage=process_start ms=5210 proc=2
account_operation id=aaaaaaaa provider=claude op=update stage=process_exit ms=9000 proc=2
account_operation id=aaaaaaaa provider=claude op=update stage=row_landed ms=9020 basis=store
account_operation id=bbbbbbbb provider=claude op=update stage=click ms=0
account_operation id=bbbbbbbb provider=claude op=update stage=enqueue ms=2
account_operation id=bbbbbbbb provider=claude op=update stage=acquire ms=10
account_operation id=bbbbbbbb provider=claude op=update stage=process_start ms=20 proc=1
account_operation id=bbbbbbbb provider=claude op=update stage=process_exit ms=2020 proc=1
account_operation id=bbbbbbbb provider=claude op=update stage=row_landed ms=2040 basis=store
account_operation id=cccccccc provider=claude op=update stage=click ms=0
account_operation id=cccccccc provider=claude op=update stage=enqueue ms=1
account_operation id=cccccccc provider=claude op=update stage=acquire ms=5
account_operation id=cccccccc provider=claude op=update stage=process_start ms=none proc=1 reason=spawn_failed
account_operation id=cccccccc provider=claude op=update stage=row_landed ms=none reason=not_landed basis=store
account_operation id=dddddddd provider=codex op=retry stage=click ms=0
account_operation id=dddddddd provider=codex op=retry stage=enqueue ms=1
account_operation id=dddddddd provider=codex op=retry stage=acquire ms=2
account_operation id=dddddddd provider=codex op=retry stage=process_start ms=40 proc=1
account_operation id=dddddddd provider=codex op=retry stage=process_close ms=900 proc=1
account_operation id=dddddddd provider=codex op=retry stage=row_landed ms=910 basis=store
account_operation id=dddddddd provider=codex op=retry stage=process_exit ms=2600 proc=1
account_operation id=eeeeeeee provider=claude op=relogin stage=click ms=0
account_operation id=eeeeeeee provider=claude op=relogin stage=enqueue ms=1
account_operation id=eeeeeeee provider=claude op=relogin stage=process_start ms=none reason=terminal_handoff
account_operation id=eeeeeeee provider=claude op=relogin stage=process_exit ms=none reason=terminal_handoff
account_operation id=eeeeeeee provider=claude op=relogin stage=row_landed ms=none reason=terminal_handoff basis=store
account_operation id=ffffffff provider=claude op=remove stage=click ms=0
account_operation id=ffffffff provider=claude op=remove stage=row_landed ms=40 basis=store
account_operation id=99999999 provider=codex op=remove stage=click ms=0
account_operation id=99999999 provider=codex op=remove stage=row_landed ms=120 basis=store
account_operation id=88888888 provider=claude op=remove stage=click ms=0
LOG
  write_summary "$dir/raw.log" "$dir" > /dev/null
  local fail=0
  expect() {  # group, segment, "n missing p50 p95 max"
    local got; got=$(awk -F'\t' -v g="$1" -v s="$2" '$1 == g && $2 == s { print $3, $4, $5, $6, $7 }' "$dir/summary.tsv")
    if [ "$got" = "$3" ]; then echo "PASS $1 $2 = $3"; else echo "FAIL $1 $2: got '$got', want '$3'"; fail=1; fi
  }
  # Hand-computed, nearest-rank percentiles: click_to_landed has 9020 and 2040 (one op never landed).
  expect claude/update click_to_landed "2 1 2040 9020 9020"
  expect claude/update enqueue_to_acquire "3 0 8 1197 1197"
  expect claude/update acquire_to_spawn "2 1 10 10 10"
  expect claude/update spawn_to_exit "3 1 3790 3990 3990"
  expect claude/update exit_to_landed "2 1 20 20 20"
  expect codex/retry exit_to_landed "1 0 -1690 -1690 -1690"
  expect codex/retry spawn_to_exit "1 0 2560 2560 2560"
  expect claude/relogin click_to_landed "0 1 - - -"
  expect claude/relogin spawn_to_exit "0 1 - - -"
  # A removal is one click and the rows leaving the store: one never landed (counted missing, never 0).
  expect claude/remove click_to_landed "1 1 40 40 40"
  expect codex/remove click_to_landed "1 0 120 120 120"
  [ "$fail" = 0 ] && echo "selftest: all pass" || { echo "selftest: FAILED"; return 1; }
}

mode="" app="" label="" out="" raw=""
while [ $# -gt 0 ]; do
  case "$1" in
    --app) app="$2"; mode=collect; shift 2 ;;
    --label) label="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --summarize) raw="$2"; mode=summarize; shift 2 ;;
    --compare) mode=compare; shift; break ;;
    --selftest) mode=selftest; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$mode" in
  selftest) selftest ;;
  compare) [ $# -eq 2 ] || { echo "usage: --compare <baseline dir> <candidate dir>" >&2; exit 2; }
           compare "$1" "$2" ;;
  summarize)
    [ -f "$raw" ] && [ -n "$label" ] && [ -n "$out" ] || { echo "usage: --summarize <raw.log> --label <label> --out <dir>" >&2; exit 2; }
    mkdir -p "$out/$label"; sed -n 's/.*\(account_operation .*\)$/\1/p' "$raw" > "$out/$label/raw.log"
    [ -s "$out/$label/raw.log" ] || { echo "no account_operation lines in $raw: nothing was measured" >&2; exit 1; }
    write_summary "$out/$label/raw.log" "$out/$label" ;;
  collect)
    case "$app" in /*) ;; *) echo "--app must be an absolute path" >&2; exit 2 ;; esac
    [ -d "$app" ] && [ -n "$label" ] && [ -n "$out" ] || { echo "usage: --app <abs path> --label <baseline|candidate> --out <dir>" >&2; exit 2; }
    name=$(basename "$app" .app)
    bin="$app/Contents/MacOS/$name"
    [ -x "$bin" ] || { echo "no executable at $bin" >&2; exit 1; }
    dir="$out/$label"; mkdir -p "$dir"
    {
      echo "label: $label"
      echo "source_sha: $(git -C "$(dirname "$0")/.." rev-parse HEAD 2>/dev/null || echo unknown)"
      echo "binary: $bin"
      echo "binary_mtime: $(stat -f '%Sm' -t '%Y-%m-%dT%H:%M:%S' "$bin")"
      echo "binary_sha256: $(shasum -a 256 "$bin" | cut -d' ' -f1)"
      echo "claude_cli: $(command -v claude || echo none) $( (claude --version 2>/dev/null) || true)"
      echo "codex_cli: $(command -v codex || echo none) (version not run: the CLI may self-update on launch)"
    } > "$dir/build.txt"
    : > "$dir/stream.raw"
    /usr/bin/log stream --style compact --level info --predicate "$PREDICATE" > "$dir/stream.raw" 2>/dev/null &
    stream_pid=$!
    before=$(pgrep -x "$name" | sort || true)
    started=""
    cleanup() {
      kill "$stream_pid" 2>/dev/null || true
      [ -n "$started" ] && kill $started 2>/dev/null || true
    }
    trap cleanup EXIT
    open -g -n "$app" --args -appLanguage en -TallyPanelCapture YES
    # shortcut: waits a fixed 4 seconds for the new process to show up, raise it if the app starts slower.
    sleep 4
    after=$(pgrep -x "$name" | sort || true)
    started=$(comm -13 <(echo "$before") <(echo "$after") | tr '\n' ' ')
    echo "started pid(s): ${started:-none}. Click Update / Retry / the sign-in as planned, then press Enter here to stop."
    read -r _
    cleanup; trap - EXIT
    sed -n 's/.*\(account_operation .*\)$/\1/p' "$dir/stream.raw" > "$dir/raw.log"
    rm -f "$dir/stream.raw"
    [ -s "$dir/raw.log" ] || { echo "no account_operation lines were logged: nothing was measured" >&2; exit 1; }
    write_summary "$dir/raw.log" "$dir" ;;
  *) echo "usage: see the header of $0" >&2; exit 2 ;;
esac
