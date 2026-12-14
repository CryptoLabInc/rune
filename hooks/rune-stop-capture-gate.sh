#!/bin/bash
# Stop hook: at the end of a turn, ask the agent once whether the work just
# done produced something the team should remember, and if so to call
# mcp__plugin_rune_rune__capture before finishing.
#
# Why a Stop hook: insights are produced at the END of work, but the only
# other nudge (SessionStart hint) sits at the top of the context and is buried
# by the time a decision is made. This fires at the moment the insight exists.
#
# Gating (all must hold, otherwise silent exit 0 so the turn ends normally):
#   1. RUNE is configured and active (fail-closed like the SessionStart hint).
#   2. stop_hook_active is not true — we already nudged this turn; never loop.
#      That pass only moves the mark to the end of the transcript.
#   3. The transcript grew by at least RUNE_STOP_HOOK_MIN_LINES (default 30)
#      lines since the last nudge in this session, i.e. real work happened.
#      Only the last 16 MiB of the new span is examined.
#   4. No capture tool call appears in that new span — the agent already
#      captured on its own.
#
# When it fires it prints {"decision":"block","reason":...}: Claude Code then
# continues the turn with the reason as instruction. The reason tells the
# agent to capture only if warranted and to otherwise stop, so the cost of a
# false positive is one short model turn.
#
# Dependencies: bash, grep, sed, wc, dd, head, tr, mkdir, find. No jq/python.

cfg="$HOME/.rune/config.json"
[ -f "$cfg" ] || exit 0
grep -q '"state"[[:space:]]*:[[:space:]]*"active"' "$cfg" || exit 0

input=$(cat)
[ -n "$input" ] || exit 0

# Minimal JSON field extraction; the hook payload is flat and machine-written.
field() { printf '%s' "$input" | grep -oE "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed -E 's/^"[^"]*"[[:space:]]*:[[:space:]]*"//; s/"$//'; }

active=0
printf '%s' "$input" | grep -qE '"stop_hook_active"[[:space:]]*:[[:space:]]*true' && active=1

transcript=$(field transcript_path)
[ -n "$transcript" ] && [ -f "$transcript" ] || exit 0

session=$(field session_id)
[ -n "$session" ] || session=$(printf '%s' "$transcript" | cksum | cut -d' ' -f1)

state_dir="$HOME/.rune/hooks/stop"
mkdir -p "$state_dir" 2>/dev/null || exit 0
state="$state_dir/$session"
# One mark file per session; drop marks of sessions idle for 30 days.
find "$state_dir" -type f -mtime +30 -delete 2>/dev/null

# The mark is a byte offset into the transcript, so reading a span is a seek
# plus O(span) work no matter how large the transcript has grown.
last=0
[ -f "$state" ] && last=$(head -c 20 "$state" 2>/dev/null)
case "$last" in '' | *[!0-9]* | ????????????????*) last=0 ;; esac

cur=$(wc -c < "$transcript" 2>/dev/null | tr -dc '0-9')
[ -n "$cur" ] || exit 0

set_mark() { { printf '%s' "$1" > "$state"; } 2>/dev/null; }

# Continuation after a nudge: move the mark past it (and past any capture it
# provoked) so that capture is not mistaken for work done in the next span.
# A transcript that shrank below the mark was rotated or truncated: restart.
if [ "$active" = 1 ] || [ "$cur" -lt "$last" ]; then
  set_mark "$cur"
  exit 0
fi

# Scan at most the last 16 MiB of the new span.
max_scan=16777216
start=$last
[ $((cur - start)) -le "$max_scan" ] || start=$((cur - max_scan))

# Read exactly [start, cur). dd with a large block size is much faster than
# tail -c on BSD, so copy the sub-block lead-in bytewise and the rest blockwise.
span() {
  local bs=4096 r
  r=$(((bs - start % bs) % bs))
  {
    [ "$r" -eq 0 ] || dd if="$transcript" bs=1 skip="$start" count="$r" 2>/dev/null
    dd if="$transcript" bs="$bs" skip=$(((start + r) / bs)) 2>/dev/null
  } | head -c $((cur - start))
}

[ "$cur" -gt "$start" ] || exit 0
min=${RUNE_STOP_HOOK_MIN_LINES:-30}
case "$min" in '' | *[!0-9]*) min=30 ;; esac
new=$(span | wc -l | tr -dc '0-9')
[ "${new:-0}" -ge "$min" ] || exit 0

# Always advance the mark first so a crash below can never re-nudge the same span.
set_mark "$cur" || exit 0

# Match a tool_use record, not a mention of the tool name in hook text or tool lists.
if span | grep -qE '"type":"tool_use","id":"[^"]*","name":"mcp__plugin_rune_rune__capture"'; then
  exit 0
fi

cat <<'EOF'
{"decision":"block","reason":"RUNE checkpoint before you finish: review the work in this turn. If it produced a decision and its rationale, a root cause and fix, a rejected alternative, or context a teammate would search for later, call mcp__plugin_rune_rune__capture now with a self-contained insight (and context). Every capture is stored as a separate record, so capture each decision once, and again only when it changes. If nothing in this turn is worth the team remembering, or it is already captured and unchanged, do not explain — just stop."}
EOF
exit 0
