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
	return runStopHookWithConfig(t, `{"state": "active"}`, transcriptLines, stopHookActive)
}

// homeWithConfig returns a fresh HOME; config "" means no ~/.rune/config.json.
func homeWithConfig(t *testing.T, config string) string {
	t.Helper()
	home := t.TempDir()
	if config == "" {
		return home
	}
	if err := os.MkdirAll(filepath.Join(home, ".rune"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".rune", "config.json"), []byte(config), 0o600); err != nil {
		t.Fatal(err)
	}
	return home
}

func runStopHookWithConfig(t *testing.T, config string, transcriptLines []string, stopHookActive bool) string {
	t.Helper()
	home := homeWithConfig(t, config)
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

func stopHookReason(t *testing.T, out string) string {
	t.Helper()
	var decision struct {
		Decision string `json:"decision"`
		Reason   string `json:"reason"`
	}
	if err := json.Unmarshal([]byte(out), &decision); err != nil || decision.Decision != "block" {
		t.Fatalf("hook did not nudge: %q", out)
	}
	return decision.Reason
}

func runHint(t *testing.T, config string) string {
	t.Helper()
	cmd := exec.Command("bash", "hooks/rune-capture-hint.sh")
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "HOME=" + homeWithConfig(t, config)}
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("capture hint: %v", err)
	}
	return string(out)
}

// Both hooks stay silent unless RUNE is configured and active.
func TestHooksSilentWhenDormantOrUnconfigured(t *testing.T) {
	for name, config := range map[string]string{
		"no config": "",
		"dormant":   `{"state": "dormant", "dormant_reason": "user_deactivated"}`,
	} {
		t.Run(name, func(t *testing.T) {
			if out := runStopHookWithConfig(t, config, mentionsOnly, false); out != "" {
				t.Errorf("stop hook nudged: %q", out)
			}
			if out := runHint(t, config); out != "" {
				t.Errorf("capture hint printed: %q", out)
			}
		})
	}
}

// The storage contract is checked in what the hooks emit, not in the scripts'
// comments.
func TestCaptureNudgesSayEveryCaptureIsStoredInTheirOutput(t *testing.T) {
	emitted := map[string]string{
		"stop reason":  stopHookReason(t, runStopHook(t, mentionsOnly, false)),
		"session hint": runHint(t, `{"state": "active"}`),
	}
	for name, text := range emitted {
		text = strings.ToLower(text)
		for _, want := range []string{"separate record", "once", "when it changes"} {
			if !strings.Contains(text, want) {
				t.Errorf("%s lacks %q", name, want)
			}
		}
	}
}

// Every hook command in hooks.json resolves to an executable script under hooks/.
func TestHooksJSONCommandsResolveToExecutableScripts(t *testing.T) {
	var cfg struct {
		Hooks map[string][]struct {
			Hooks []struct {
				Type    string `json:"type"`
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	if err := json.Unmarshal([]byte(readFile(t, "hooks/hooks.json")), &cfg); err != nil {
		t.Fatal(err)
	}
	for _, event := range []string{"SessionStart", "Stop"} {
		if len(cfg.Hooks[event]) == 0 {
			t.Errorf("no %s hook registered", event)
		}
	}
	const root = `"${CLAUDE_PLUGIN_ROOT}"/`
	for event, groups := range cfg.Hooks {
		for _, g := range groups {
			for _, h := range g.Hooks {
				path, ok := strings.CutPrefix(h.Command, root)
				if h.Type != "command" || !ok || !strings.HasPrefix(path, "hooks/") {
					t.Errorf("%s: unexpected hook %+v", event, h)
					continue
				}
				fi, err := os.Stat(path)
				if err != nil || fi.Mode()&0o111 == 0 {
					t.Errorf("%s: %s is not an executable file (%v)", event, path, err)
				}
			}
		}
	}
}

// The shell suite covers the mark and state-file logic across repeated stops.
// Its timing checks are loosened here; run it directly for the 1 s bound.
func TestStopHookShellSuite(t *testing.T) {
	if testing.Short() {
		t.Skip("writes 64 MiB transcripts")
	}
	cmd := exec.Command("bash", "tests/hooks/stop-capture-gate_test.sh")
	cmd.Env = append(os.Environ(), "RUNE_STOP_TEST_LIMIT_MS=10000", "TMPDIR="+t.TempDir())
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("shell suite failed: %v\n%s", err, out)
	}
}
