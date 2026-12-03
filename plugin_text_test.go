package rune_test

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// Every capture is stored as its own record; no agent-facing text may say otherwise.
var serverDedupClaim = regexp.MustCompile(`(?i)` +
	`(dropped|deduplicated|deduped|filtered|removed|suppressed|skipped)\s+server[- ]side` +
	`|server[- ]side\s+(dedup|filter|drop)` +
	`|server\s+(drops|dedupes|deduplicates|filters|suppresses|skips)\b` +
	`|drops\s+near[- ]duplicates?` +
	`|(near[- ])?duplicates?(\s+(captures?|records?|insights?))?\s+(are|is|get|will\s+be)\s+(dropped|filtered|suppressed|removed|skipped|rejected|merged|discarded|ignored)` +
	`|costs\s+nothing` +
	`|novelty\s+gate` +
	`|novelty\.related` +
	`|near[- ]duplicate\s+of`)

func agentFacingFiles(t *testing.T) []string {
	t.Helper()
	var files []string
	for _, pattern := range []string{"hooks/*", "commands/claude/*.md", ".claude-plugin/*.json", "README.md"} {
		matches, err := filepath.Glob(pattern)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, matches...)
	}
	if len(files) == 0 {
		t.Fatal("no agent-facing files found")
	}
	return files
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(body)
}

func TestAgentFacingTextMakesNoServerDedupClaim(t *testing.T) {
	for _, path := range agentFacingFiles(t) {
		if m := serverDedupClaim.FindString(readFile(t, path)); m != "" {
			t.Errorf("%s claims server-side deduplication: %q", path, m)
		}
	}
}

func TestCaptureNudgesSayEveryCaptureIsStored(t *testing.T) {
	for _, path := range []string{"hooks/rune-capture-hint.sh", "hooks/rune-stop-capture-gate.sh"} {
		text := strings.ToLower(readFile(t, path))
		for _, want := range []string{"separate record", "once", "when it changes"} {
			if !strings.Contains(text, want) {
				t.Errorf("%s lacks %q", path, want)
			}
		}
	}
}
