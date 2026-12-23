package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fixtureDir builds a report tree shaped exactly like the one the scripts
// produce: a stage report with the Summary table they emit, plus the
// .state/<stage>.state file that records where the stage is stuck.
func fixtureDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	base := filepath.Join(dir, "1.24", "1.24.5")

	mustWrite := func(path, body string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	mustWrite(filepath.Join(base, "config", "report_2026-12-23_09-02-23_IST.md"), `# Config Stage Report — 1.24.5

## Summary

| Step | Title | Status | Details | Links |
|------|-------|--------|---------|-------|
| 1.1 | Create new patch version | DONE | release-tag: 1.24.5 | — |
| 1.2 | Merge release-manager PR | DONE | merged | — |
| 1.3 | Konflux config PR merged | BLOCKED | PR not found | — |
| 1.5 | RPA in konflux-release-data | SKIPPED | skipped by user | — |

## Component Update PRs

| PR | URL | Status |
|----|-----|--------|
| #623 | https://example.invalid/1 | READY |
`)

	mustWrite(filepath.Join(base, ".state", "config.state"),
		"VERSION=1.24.5\nSTAGE=config\nBLOCKING_STEP='1.3'\nBLOCKING_DETAILS='Konflux config PR not found'\n")

	return dir
}

func TestWriteJournal(t *testing.T) {
	dir := fixtureDir(t)

	if err := appendHistory(dir, RunRecord{
		When: time.Date(2026, 12, 23, 9, 2, 0, 0, time.UTC),
		Source: "cluster", Command: "verify 1.24.5 --stage config", Exit: 10,
	}); err != nil {
		t.Fatal(err)
	}
	if err := appendHistory(dir, RunRecord{
		When: time.Date(2026, 12, 23, 10, 15, 0, 0, time.UTC),
		Source: "laptop", Command: "verify 1.24.5 --stage config --step 1.5", Exit: 0,
	}); err != nil {
		t.Fatal(err)
	}

	if err := writeJournal(dir, "1.24.5"); err != nil {
		t.Fatal(err)
	}

	body, err := os.ReadFile(filepath.Join(dir, journalFile))
	if err != nil {
		t.Fatal(err)
	}
	got := string(body)

	for _, want := range []string{
		"# Release 1.24.5",
		"## Where things stand",
		// 2 of 4 DONE, 1 blocked, 1 skipped — counted from the Summary table
		// only, not the Component Update PRs table below it.
		"| config | 2/4 | 1 | 1 | 1.3 |",
		"## Pick up here",
		"**config step 1.3** — Konflux config PR not found",
		"## Recent runs",
		"| cluster | `verify 1.24.5 --stage config` | blocked |",
		"| laptop | `verify 1.24.5 --stage config --step 1.5` | ok |",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("RELEASE.md is missing %q\n\n--- got ---\n%s", want, got)
		}
	}

	// Newest run first.
	if strings.Index(got, "laptop") > strings.Index(got, "| cluster |") {
		t.Error("run log should be newest first")
	}

	t.Logf("\n%s", got)
}

func TestReadHistoryIgnoresJunk(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, historyFile),
		[]byte("not-a-date\tcluster\tx\t0\nshort\n\n2026-12-23T09:02:00Z\tcluster\tverify\t0\n"),
		0o644); err != nil {
		t.Fatal(err)
	}
	if got := readHistory(dir); len(got) != 1 {
		t.Fatalf("expected 1 usable record, got %d", len(got))
	}
}
