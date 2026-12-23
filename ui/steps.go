package main

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// Stage metadata is parsed out of the release scripts themselves so the UI can
// never drift from the CLI. Nothing here writes to the scripts.

// Stages in execution order. base-image-update is opt-in and has no step list.
var stageOrder = []string{"config", "build", "image-copy", "production-release"}

var allStages = append(append([]string{}, stageOrder...), "base-image-update")

// Steps that cannot run inside the ROSA cluster because they reach
// gitlab.cee.redhat.com, which has no DNS resolution there.
var localOnlySteps = map[string]string{
	"1.5":  "reads konflux-release-data on gitlab.cee.redhat.com",
	"1.6":  "reads pyxis-repo-configs on gitlab.cee.redhat.com",
	"1.12": "reads the developer-portal file on gitlab.cee.redhat.com",
}

// Step 3.2 only ever writes a copy script; running it needs VPN plus
// registry-proxy.engineering.redhat.com. That is true of the CLI too.
var manualSteps = map[string]string{
	"3.2": "generates a copy script you run locally (needs VPN + quay login)",
}

type Step struct {
	ID        string `json:"id"`
	Title     string `json:"title"`
	LocalOnly string `json:"localOnly,omitempty"`
	Manual    string `json:"manual,omitempty"`
}

type Stage struct {
	Name  string `json:"name"`
	Steps []Step `json:"steps"`
}

var (
	reStageSteps = regexp.MustCompile(`(?m)^STAGE_STEPS=\(([^)]*)\)`)
	reStepTitle  = regexp.MustCompile(`(?m)^\s+([0-9][0-9a-z.]*)\)\s+printf\s+'%s'\s+'([^']*)'`)
)

// loadStages parses STAGE_STEPS and ocr_step_title() from each verify.sh.
func loadStages(repoRoot string) []Stage {
	var out []Stage
	for _, name := range allStages {
		path := filepath.Join(repoRoot, "release-scripts", name, "verify.sh")
		data, err := os.ReadFile(path)
		if err != nil {
			out = append(out, Stage{Name: name})
			continue
		}
		src := string(data)

		titles := map[string]string{}
		for _, m := range reStepTitle.FindAllStringSubmatch(src, -1) {
			titles[m[1]] = m[2]
		}

		var ids []string
		if m := reStageSteps.FindStringSubmatch(src); m != nil {
			ids = strings.Fields(m[1])
		}

		steps := make([]Step, 0, len(ids))
		for _, id := range ids {
			steps = append(steps, Step{
				ID:        id,
				Title:     titles[id],
				LocalOnly: localOnlySteps[id],
				Manual:    manualSteps[id],
			})
		}
		out = append(out, Stage{Name: name, Steps: steps})
	}
	return out
}

// --- report parsing -------------------------------------------------------

type StepStatus struct {
	ID      string `json:"id"`
	Title   string `json:"title"`
	Status  string `json:"status"`
	Details string `json:"details"`
	Links   string `json:"links"`
}

type StageStatus struct {
	Stage      string       `json:"stage"`
	ReportPath string       `json:"reportPath,omitempty"`
	ReportName string       `json:"reportName,omitempty"`
	Steps      []StepStatus `json:"steps"`
}

// minorOf turns 1.24.5 into 1.24.
func minorOf(version string) string {
	parts := strings.Split(version, ".")
	if len(parts) < 2 {
		return version
	}
	return parts[0] + "." + parts[1]
}

// latestReport returns the newest report_*.md for a stage. Report filenames are
// timestamped as report_YYYY-MM-DD_HH-MM-SS_TZ.md, so they sort lexically.
func latestReport(reportRoot, version, stage string) string {
	dir := filepath.Join(reportRoot, minorOf(version), version, stage)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	var names []string
	for _, e := range entries {
		if !e.IsDir() && strings.HasPrefix(e.Name(), "report_") && strings.HasSuffix(e.Name(), ".md") {
			names = append(names, e.Name())
		}
	}
	if len(names) == 0 {
		return ""
	}
	sort.Strings(names)
	return filepath.Join(dir, names[len(names)-1])
}

// parseSummaryTable reads the "| Step | Title | Status | Details | Links |"
// table under "## Summary". Reports also contain tables in later sections
// (component parity, update PRs, version comparison), so the scan is bounded
// to the Summary section or those rows would be read as steps.
func parseSummaryTable(path string) []StepStatus {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	out := []StepStatus{}
	inSummary := false
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)

		if strings.HasPrefix(line, "## ") {
			inSummary = line == "## Summary"
			continue
		}
		if !inSummary {
			continue
		}
		if !strings.HasPrefix(line, "|") {
			continue
		}
		cells := strings.Split(strings.Trim(line, "|"), "|")
		if len(cells) < 5 {
			continue
		}
		for i := range cells {
			cells[i] = strings.TrimSpace(cells[i])
		}
		// Skip the header and the |---|---| separator.
		if cells[0] == "Step" || strings.HasPrefix(cells[0], "---") {
			continue
		}
		out = append(out, StepStatus{
			ID: cells[0], Title: cells[1], Status: cells[2],
			Details: cells[3], Links: cells[4],
		})
	}
	return out
}

func loadStatus(reportRoot, version string) []StageStatus {
	var out []StageStatus
	for _, stage := range allStages {
		st := StageStatus{Stage: stage}
		if p := latestReport(reportRoot, version, stage); p != "" {
			st.ReportPath = p
			st.ReportName = filepath.Base(p)
			st.Steps = parseSummaryTable(p)
		}
		out = append(out, st)
	}
	return out
}

// parseStateFile reads a stage's .state/<stage>.state, which the scripts write
// as KEY='value' lines — BLOCKING_STEP and BLOCKING_DETAILS are the ones worth
// surfacing, since they are what says where a release is stuck.
func parseStateFile(reportRoot, version, stage string) map[string]string {
	path := filepath.Join(reportRoot, minorOf(version), version, ".state", stage+".state")
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	out := map[string]string{}
	for _, line := range strings.Split(string(data), "\n") {
		key, value, found := strings.Cut(strings.TrimSpace(line), "=")
		if !found {
			continue
		}
		out[key] = strings.Trim(value, `'"`)
	}
	return out
}

// knownVersions lists release versions that already have a report directory.
func knownVersions(reportRoot string) []string {
	var out []string
	minors, err := os.ReadDir(reportRoot)
	if err != nil {
		return out
	}
	for _, m := range minors {
		if !m.IsDir() {
			continue
		}
		versions, err := os.ReadDir(filepath.Join(reportRoot, m.Name()))
		if err != nil {
			continue
		}
		for _, v := range versions {
			if v.IsDir() {
				out = append(out, v.Name())
			}
		}
	}
	sort.Sort(sort.Reverse(sort.StringSlice(out)))
	return out
}
