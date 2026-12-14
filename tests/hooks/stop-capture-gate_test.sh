#!/bin/bash
# Tests for hooks/rune-stop-capture-gate.sh. Plain bash, no network, throwaway HOME.
# Usage: bash tests/hooks/stop-capture-gate_test.sh

here=$(cd "$(dirname "$0")" && pwd)
hook="$here/../../hooks/rune-stop-capture-gate.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/rune-stop-gate.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
bad_exit=0
n=0

FILLER='{"type":"user","message":{"content":"work in progress"}}'
CAPTURE='{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_01","name":"mcp__plugin_rune_rune__capture","input":{"insight":"x"}}]}}'

now_ms() {
  if command -v perl >/dev/null 2>&1; then
    perl -MTime::HiRes=time -e 'printf "%d", time()*1000'
  else
    echo $(($(date +%s) * 1000))
  fi
}

# new_env <name>: fresh HOME with an active config and an empty transcript.
new_env() {
  n=$((n + 1))
  name=$1
  H="$work/$n/home"
  T="$work/$n/transcript.jsonl"
  STATE="$H/.rune/hooks/stop/s1"
  mkdir -p "$H/.rune"
  printf '{"state": "active"}' > "$H/.rune/config.json"
  : > "$T"
}

filler() { yes "$FILLER" | head -n "$1" >> "$T"; }

# run_hook <stop_hook_active>: sets OUT, RC and ERR.
run_hook() {
  OUT=$(printf '{"session_id":"s1","transcript_path":"%s","stop_hook_active":%s}' "$T" "$1" \
    | HOME="$H" env -u RUNE_STOP_HOOK_MIN_LINES bash "$hook" 2>"$work/stderr")
  RC=$?
  ERR=$(cat "$work/stderr")
  [ "$RC" -eq 0 ] || bad_exit=$((bad_exit + 1))
}

check() { # check <label> <command...>
  local label=$1
  shift
  if "$@"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name: $label (rc=$RC out=${OUT:0:80} err=${ERR:0:200})"
  fi
}

is_nudge() { [ "$RC" -eq 0 ] && [ -z "$ERR" ] && [[ "$OUT" == *'"decision":"block"'* ]]; }
is_silent() { [ "$RC" -eq 0 ] && [ -z "$ERR" ] && [ -z "$OUT" ]; }

test_a_continuation_pass_advances_mark() {
  new_env "a: provoked capture does not silence the next checkpoint"
  filler 40
  run_hook false; check "first stop nudges" is_nudge
  printf '%s\n' "$CAPTURE" >> "$T"
  filler 2
  run_hook true; check "continuation pass is silent" is_silent
  filler 34
  run_hook false; check "next checkpoint nudges" is_nudge
}

test_b_capture_in_span_suppresses() {
  new_env "b: capture in the new span suppresses the nudge"
  filler 40
  printf '%s\n' "$CAPTURE" >> "$T"
  run_hook false; check "silent" is_silent
}

test_b3_capture_right_after_mark_is_seen() {
  new_env "b3: a capture starting right after the mark is inside the next span"
  filler 40
  run_hook false; check "first stop nudges" is_nudge
  printf '%s\n' "$CAPTURE" >> "$T"
  filler 35
  run_hook false; check "capture in the new span suppresses" is_silent
}

test_b2_mention_does_not_suppress() {
  new_env "b2: a mention of the tool name is not a capture"
  filler 40
  printf '%s\n' '{"type":"user","message":{"content":"call mcp__plugin_rune_rune__capture proactively"}}' >> "$T"
  run_hook false; check "nudges" is_nudge
}

test_c_below_min_lines_never_nudges() {
  new_env "c: fewer than 30 new lines never nudges, and lines accumulate"
  filler 29
  run_hook false; check "29 lines silent" is_silent
  run_hook false; check "29 lines silent again" is_silent
  filler 1
  run_hook false; check "30th line nudges" is_nudge
  run_hook false; check "no repeat nudge on the same span" is_silent
}

test_g_always_exit_zero() {
  new_env "g: fail-open on bad input"
  filler 40
  OUT=$(printf '' | HOME="$H" bash "$hook" 2>&1); RC=$?
  check "empty stdin" test "$RC" -eq 0
  OUT=$(printf 'not json' | HOME="$H" bash "$hook" 2>&1); RC=$?
  check "garbage stdin" test "$RC" -eq 0
  OUT=$(printf '{"session_id":"s1","transcript_path":"%s/missing","stop_hook_active":false}' "$work" | HOME="$H" bash "$hook" 2>&1); RC=$?
  check "missing transcript" test "$RC" -eq 0 -a -z "$OUT"
  printf '{"state": "dormant"}' > "$H/.rune/config.json"
  run_hook false; check "dormant config is silent" is_silent
  rm -f "$H/.rune/config.json"
  run_hook false; check "missing config is silent" is_silent
}

test_d_truncated_transcript_resets_mark() {
  new_env "d: a transcript that shrinks below the mark resets the mark"
  filler 300
  run_hook false; check "first stop nudges" is_nudge
  : > "$T"
  filler 10
  run_hook false; check "shrunk transcript is silent" is_silent
  filler 30
  run_hook false; check "next 30 lines nudge again" is_nudge
}

test_e_bad_state_file_is_tolerated() {
  new_env "e: non-numeric or empty state file counts as 0"
  filler 40
  mkdir -p "$(dirname "$STATE")"
  printf 'garbage' > "$STATE"
  run_hook false; check "non-numeric state nudges" is_nudge
  printf '' > "$STATE"
  filler 40
  run_hook false; check "empty state nudges" is_nudge
  printf '12abc34\n' > "$STATE"
  filler 40
  run_hook false; check "mixed state does not crash" test "$RC" -eq 0 -a -z "$ERR"
}

test_h_unwritable_mark_stays_silent() {
  new_env "h: a mark that cannot be written never re-nudges"
  filler 40
  mkdir -p "$STATE"   # a directory where the mark file should be
  run_hook false; check "silent when the mark cannot be advanced" is_silent
  filler 40
  run_hook false; check "still silent on the next stop" is_silent
}

test_i_old_marks_are_pruned() {
  new_env "i: marks of sessions idle for 30 days are removed"
  mkdir -p "$(dirname "$STATE")"
  old="$(dirname "$STATE")/old-session"
  recent="$(dirname "$STATE")/recent-session"
  printf '1' > "$old"; printf '1' > "$recent"
  touch -t 202001010000 "$old"
  filler 5
  run_hook false
  check "old mark removed" test ! -e "$old"
  check "recent mark kept" test -e "$recent"
}

# big_transcript <bytes>: filler lines up to roughly that size.
big_transcript() { yes "$FILLER" | head -c "$1" > "$T"; printf '\n' >> "$T"; }

LIMIT_MS=${RUNE_STOP_TEST_LIMIT_MS:-1000}

test_f_large_transcript_is_bounded() {
  new_env "f: 64 MiB transcript is scanned in bounded time"
  big_transcript $((64 * 1024 * 1024))
  printf '%s\n' "$CAPTURE" >> "$T"
  filler 40
  local t0 t1
  t0=$(now_ms); run_hook false; t1=$(now_ms)
  echo "  (f) 64 MiB, no state, capture in final window: $((t1 - t0)) ms"
  check "capture inside the final window suppresses" is_silent
  check "completes in under ${LIMIT_MS} ms" test $((t1 - t0)) -lt "$LIMIT_MS"

  new_env "f: 64 MiB transcript with no capture nudges"
  big_transcript $((64 * 1024 * 1024))
  t0=$(now_ms); run_hook false; t1=$(now_ms)
  echo "  (f) 64 MiB, no state, no capture: $((t1 - t0)) ms"
  check "nudges" is_nudge
  check "completes in under ${LIMIT_MS} ms" test $((t1 - t0)) -lt "$LIMIT_MS"

  filler 40
  t0=$(now_ms); run_hook false; t1=$(now_ms)
  echo "  (f) 64 MiB, mark at previous end, 40 new lines: $((t1 - t0)) ms"
  check "second span nudges" is_nudge
  check "completes in under ${LIMIT_MS} ms" test $((t1 - t0)) -lt "$LIMIT_MS"
}

test_f2_scan_window_is_capped() {
  new_env "f2: only the last 16 MiB of an oversized span is scanned"
  printf '%s\n' "$CAPTURE" > "$T"
  yes "$FILLER" | head -c $((20 * 1024 * 1024)) >> "$T"
  printf '\n' >> "$T"
  run_hook false; check "capture older than the window does not suppress" is_nudge
}

for t in $(declare -F | awk '{print $3}' | /usr/bin/grep '^test_'); do
  "$t"
done

check_total_exit() { [ "$bad_exit" -eq 0 ]; }
name="all runs"; RC=0; OUT=; ERR=
check "every hook run exited 0 ($bad_exit non-zero)" check_total_exit

echo "passed=$passed failed=$failed"
[ "$failed" -eq 0 ]
