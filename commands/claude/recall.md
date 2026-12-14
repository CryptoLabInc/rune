---
description: Search the team's shared RUNE memory for past decisions, fixes, and context. Use before a design choice or debugging session a teammate may have already solved
argument-hint: <question or topic>
allowed-tools: mcp__plugin_rune_rune__recall
---

# /rune:recall — Search Organizational Memory

Call `mcp__plugin_rune_rune__recall` with `query` set to `$ARGUMENTS` (a
question, topic, or statement — the embedding search handles any form).
Optional: `topk` (default 5), `since` (ISO date).

The tool returns recency-weighted results, each `{ record_id, author, insight,
context, score }`. Newer runtimes also return `timestamp` (the record time its
writer claimed) and, for results that look like the same matter, `group` and
`group_label` (`possibly same matter, newer` or `older`). A group is ordered
newest first, and labelled, only when every member has a usable record time;
otherwise it keeps rank order and has no `group_label`. Synthesize them into a
short, direct answer:

- Lead with what organizational memory says, grounded in the `insight` fields;
  draw on `context` for detail.
- Results sharing a `group` may record the same matter at different times.
  When they are labelled, lead with the newer one and say the older ones may
  have been superseded; check which is current rather than assuming it. Without
  labels, say they may be the same matter and that their order is unknown.
- Cite sources by `record_id`. The optional `author` field is client-supplied
  metadata and may be empty; do not treat it as verified human attribution or
  infer who made a decision from it alone.
- Empty results → say no relevant records were found and answer from general
  knowledge only, marked as such. If the conversation is producing a decision
  worth saving, suggest `/rune:capture`.
- `RECALL_LOOKS_LIKE_DEDUP` → the query nearly repeated an insight captured or
  recalled in this session, so it was refused before anything was sent. Do not
  retry or rephrase it to check for duplicates; ask an actual question instead.
- `ok: false` → relay the error and its hint. For `CONSOLE_DECRYPTION_ERROR`
  or `DataLoss`, explain that stored metadata could not be validated and ask
  the Console administrator to investigate integrity and legacy migration
  status. Do not retry or suggest enabling legacy reads, disabling validation,
  or downgrading.

Recall sends its query vector in plaintext to Console and RuneSpace over TLS.
Do not call it with a prospective capture insight merely to check for duplicates.
