package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Each release branch carries a RELEASE.md: one page that says where the
// release stands and what has been run against it.
//
// Without it, picking a release back up on a new cluster means reading raw
// .state files and a pile of timestamped reports to work out what happened.
// RELEASE.md is regenerated from that same data after every run, so it cannot
// drift from it, and history.tsv accumulates the run log.

const (
	journalFile = "RELEASE.md"
	historyFile = "history.tsv"
)

type RunRecord struct {
	When    time.Time
	Source  string // "cluster" or "laptop"
	Command string
	Exit    int
}

func exitMeaning(code int) string {
	switch code {
	case 0:
		return "ok"
	case 10:
		return "blocked"
	default:
		return fmt.Sprintf("exit %d", code)
	}
}

// appendHistory adds one line to history.tsv. Tab-separated and append-only so
// two writers rebasing onto each other merge cleanly line by line.
func appendHistory(dir string, rec RunRecord) error {
	f, err := os.OpenFile(filepath.Join(dir, historyFile),
		os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()

	_, err = fmt.Fprintf(f, "%s\t%s\t%s\t%d\n",
		rec.When.UTC().Format(time.RFC3339), rec.Source,
		strings.ReplaceAll(rec.Command, "\t", " "), rec.Exit)
	return err
}

func readHistory(dir string) []RunRecord {
	data, err := os.ReadFile(filepath.Join(dir, historyFile))
	if err != nil {
		return nil
	}
	var out []RunRecord
	for _, line := range strings.Split(string(data), "\n") {
		parts := strings.Split(line, "\t")
		if len(parts) < 4 {
			continue
		}
		when, err := time.Parse(time.RFC3339, parts[0])
		if err != nil {
			continue
		}
		exit, _ := strconv.Atoi(parts[3])
		out = append(out, RunRecord{When: when, Source: parts[1], Command: parts[2], Exit: exit})
	}
	return out
}

// writeJournal regenerates RELEASE.md for one release.
func writeJournal(dir, version string) error {
	stages := loadStatus(dir, version)

	var b strings.Builder
	fmt.Fprintf(&b, "# Release %s\n\n", version)
	fmt.Fprintf(&b, "Branch `%s` of the release state repository.\n", branchFor(version))
	fmt.Fprintf(&b, "Regenerated automatically after every run — do not edit by hand.\n\n")
	fmt.Fprintf(&b, "**Last updated:** %s\n\n", time.Now().UTC().Format("2006-01-02 15:04 MST"))

	// --- where things stand ---
	b.WriteString("## Where things stand\n\n")
	b.WriteString("| Stage | Done | Blocked | Skipped | Blocking step | Latest report |\n")
	b.WriteString("|---|---|---|---|---|---|\n")

	anyData := false
	for _, st := range stages {
		if len(st.Steps) == 0 {
			continue
		}
		anyData = true

		var done, blocked, skipped int
		for _, s := range st.Steps {
			switch strings.ToUpper(s.Status) {
			case "DONE", "SUCCEEDED", "OK":
				done++
			case "BLOCKED", "FAILED":
				blocked++
			case "SKIPPED":
				skipped++
			}
		}

		state := parseStateFile(dir, version, st.Stage)
		blocking := state["BLOCKING_STEP"]
		if blocking == "" {
			blocking = "—"
		}
		report := st.ReportName
		if report == "" {
			report = "—"
		}
		fmt.Fprintf(&b, "| %s | %d/%d | %d | %d | %s | %s |\n",
			st.Stage, done, len(st.Steps), blocked, skipped, blocking, report)
	}
	if !anyData {
		b.WriteString("| — | — | — | — | nothing verified yet | — |\n")
	}

	// --- blocking detail, the thing you actually need on returning ---
	var blockers []string
	for _, st := range stages {
		state := parseStateFile(dir, version, st.Stage)
		if step := state["BLOCKING_STEP"]; step != "" {
			detail := state["BLOCKING_DETAILS"]
			if detail == "" {
				detail = "no detail recorded"
			}
			blockers = append(blockers, fmt.Sprintf("- **%s step %s** — %s", st.Stage, step, detail))
		}
	}
	if len(blockers) > 0 {
		b.WriteString("\n## Pick up here\n\n")
		b.WriteString(strings.Join(blockers, "\n"))
		b.WriteString("\n")
	}

	// --- per-stage step detail ---
	for _, st := range stages {
		if len(st.Steps) == 0 {
			continue
		}
		fmt.Fprintf(&b, "\n## %s\n\n", st.Stage)
		b.WriteString("| Step | Title | Status | Details |\n|---|---|---|---|\n")
		for _, s := range st.Steps {
			fmt.Fprintf(&b, "| %s | %s | %s | %s |\n",
				s.ID, s.Title, s.Status, strings.ReplaceAll(s.Details, "|", "\\|"))
		}
	}

	// --- run log, newest first ---
	history := readHistory(dir)
	if len(history) > 0 {
		b.WriteString("\n## Recent runs\n\n")
		b.WriteString("| When (UTC) | Where | Command | Result |\n|---|---|---|---|\n")
		for i := len(history) - 1; i >= 0 && i > len(history)-26; i-- {
			r := history[i]
			fmt.Fprintf(&b, "| %s | %s | `%s` | %s |\n",
				r.When.UTC().Format("2006-01-02 15:04"), r.Source, r.Command, exitMeaning(r.Exit))
		}
	}

	return os.WriteFile(filepath.Join(dir, journalFile), []byte(b.String()), 0o644)
}
