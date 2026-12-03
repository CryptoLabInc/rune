package rune_test

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func runStopHook(t *testing.T, transcriptLines []string, stopHookActive bool) string {
	t.Helper()
	home := t.TempDir()
	if err := os.MkdirAll(filepath.Join(home, ".rune"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".rune", "config.json"), []byte(`{"state": "active"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	transcript := filepath.Join(t.TempDir(), "transcript.jsonl")
	if err := os.WriteFile(transcript, []byte(strings.Join(transcriptLines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("bash", "hooks/rune-stop-capture-gate.sh")
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "HOME=" + home, "RUNE_STOP_HOOK_MIN_LINES=3"}
	cmd.Stdin = strings.NewReader(fmt.Sprintf(`{"session_id":"s1","transcript_path":%q,"stop_hook_active":%t}`, transcript, stopHookActive))
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("stop hook: %v", err)
	}
	return string(out)
}

var mentionsOnly = []string{
	`{"type":"attachment","attachment":{"type":"deferred_tools_delta","addedNames":["mcp__plugin_rune_rune__capture","mcp__plugin_rune_rune__recall"]}}`,
	`{"type":"user","message":{"content":"call mcp__plugin_rune_rune__capture proactively"}}`,
	`{"type":"assistant","message":{"content":[{"type":"text","text":"Decided to keep the retry budget at one."}]}}`,
}

func TestStopHookNudgesWhenCaptureToolIsOnlyMentioned(t *testing.T) {
	out := runStopHook(t, mentionsOnly, false)
	var decision struct {
		Decision string `json:"decision"`
		Reason   string `json:"reason"`
	}
	if err := json.Unmarshal([]byte(out), &decision); err != nil {
		t.Fatalf("hook did not nudge: %q", out)
	}
	if decision.Decision != "block" || !strings.Contains(decision.Reason, "separate record") {
		t.Fatalf("unexpected nudge: %+v", decision)
	}
}

func TestStopHookSilentAfterCaptureCall(t *testing.T) {
	lines := append(append([]string{}, mentionsOnly...),
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_01","name":"mcp__plugin_rune_rune__capture","input":{"insight":"x"}}]}}`)
	if out := runStopHook(t, lines, false); out != "" {
		t.Fatalf("hook nudged after a capture call: %q", out)
	}
}

func TestStopHookSilentWhenAlreadyContinuing(t *testing.T) {
	if out := runStopHook(t, mentionsOnly, true); out != "" {
		t.Fatalf("hook nudged twice in one turn: %q", out)
	}
}
