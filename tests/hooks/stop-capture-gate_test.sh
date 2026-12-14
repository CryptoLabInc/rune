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

for t in $(declare -F | awk '{print $3}' | /usr/bin/grep '^test_'); do
  "$t"
done

check_total_exit() { [ "$bad_exit" -eq 0 ]; }
name="all runs"; RC=0; OUT=; ERR=
check "every hook run exited 0 ($bad_exit non-zero)" check_total_exit

echo "passed=$passed failed=$failed"
[ "$failed" -eq 0 ]
