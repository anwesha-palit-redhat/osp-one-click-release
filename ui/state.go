package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// Release state (reports/ and .state/) is kept in a private git repository,
// one branch per release. Two reasons:
//
//   - the cluster is ephemeral, so a PVC alone would lose mid-release state
//     such as the pinned production snapshots in .state/stage-core-snapshot;
//   - steps that cannot run in the cluster (1.5, 1.6, 1.12 and the step 3.2
//     copy) run on a laptop and must read and write the same state.
//
// The PVC is still used, as the working checkout.

type StateRepo struct {
	URL    string // https://github.com/<owner>/<repo>.git
	Dir    string // working checkout, on the PVC
	Author string
	Email  string
	Token  string
}

func newStateRepo(dir string) *StateRepo {
	url := strings.TrimSpace(os.Getenv("OCR_STATE_REPO"))
	if url == "" {
		return nil
	}
	return &StateRepo{
		URL:    url,
		Dir:    dir,
		Author: envOr("GITHUB_USER", "one-click-release-bot"),
		Email:  envOr("GITHUB_EMAIL", "one-click-release-bot@redhat.com"),
		Token:  strings.TrimSpace(envOr("GH_TOKEN", os.Getenv("GITHUB_TOKEN"))),
	}
}

func branchFor(version string) string { return "release/" + version }

// git runs a git command in the checkout. Credentials are supplied through a
// one-shot credential helper so the token is never written into .git/config.
func (s *StateRepo) git(args ...string) (string, error) {
	full := []string{
		// OpenShift runs the pod under a random UID that does not own the PVC
		// directory, which git rejects as "dubious ownership".
		"-c", "safe.directory=" + s.Dir,
		"-c", "credential.helper=",
		"-c", `credential.helper=!f(){ echo username=x-access-token; echo "password=${GH_TOKEN}"; };f`,
		"-c", "user.name=" + s.Author,
		"-c", "user.email=" + s.Email,
	}
	full = append(full, args...)

	cmd := exec.Command("git", full...)
	cmd.Dir = s.Dir
	cmd.Env = append(os.Environ(), "GH_TOKEN="+s.Token, "GIT_TERMINAL_PROMPT=0")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return string(out), fmt.Errorf("git %s: %w\n%s", strings.Join(args, " "), err, out)
	}
	return string(out), nil
}

// ensure makes sure the checkout exists. A brand-new repository has no
// branches at all, so clone is allowed to produce an empty working tree.
func (s *StateRepo) ensure() error {
	if err := os.MkdirAll(s.Dir, 0o755); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(s.Dir, ".git")); err != nil {
		if _, err := s.git("init", "-q"); err != nil {
			return err
		}
	}
	// Always (re)assert the remote rather than only on first init. A checkout
	// left behind by an earlier pod can have .git but no origin, which fails
	// later at push time with a confusing "does not appear to be a git
	// repository".
	if _, err := s.git("remote", "set-url", "origin", s.URL); err != nil {
		if out, err := s.git("remote", "add", "origin", s.URL); err != nil {
			return fmt.Errorf("could not set origin: %w\n%s", err, out)
		}
	}
	return nil
}

// checkout puts the working tree on this release's branch, taking whatever is
// already on the remote. Called before a run so the pod picks up anything that
// was pushed from a laptop.
func (s *StateRepo) checkout(version string) error {
	if err := s.ensure(); err != nil {
		return err
	}
	branch := branchFor(version)

	if _, err := s.git("fetch", "--depth=50", "origin", branch); err == nil {
		if _, err := s.git("checkout", "-B", branch, "FETCH_HEAD"); err != nil {
			return err
		}
		return nil
	}
	// No such branch yet: start an empty one for this release.
	_, err := s.git("checkout", "-B", branch)
	return err
}

// publish commits and pushes whatever the run produced. A rebase is attempted
// first so a laptop push that landed meanwhile is not clobbered.
//
// Conflicts are NOT auto-resolved. Files like .state/stage-core-snapshot and
// .state/user-prod-*-snapshot decide what gets released to production, and a
// silent last-writer-wins there is precisely the failure to avoid.
func (s *StateRepo) publish(version, summary string, exit int) (string, error) {
	branch := branchFor(version)

	// The journal is written before staging so it lands in the same commit as
	// the reports it describes.
	rec := RunRecord{When: time.Now(), Source: "cluster", Command: summary, Exit: exit}
	if err := appendHistory(s.Dir, rec); err != nil {
		return "", fmt.Errorf("could not record run history: %w", err)
	}
	if err := writeJournal(s.Dir, version); err != nil {
		return "", fmt.Errorf("could not write %s: %w", journalFile, err)
	}

	if out, err := s.git("add", "-A"); err != nil {
		return out, err
	}
	if out, err := s.git("diff", "--cached", "--quiet"); err == nil {
		_ = out
		return "no state changes to publish", nil
	}

	msg := fmt.Sprintf("%s: %s\n\n%s", version, summary, time.Now().Format(time.RFC3339))
	if out, err := s.git("commit", "-q", "-m", msg); err != nil {
		return out, err
	}

	if _, err := s.git("push", "origin", branch); err == nil {
		return "pushed to " + branch, nil
	}

	// Someone else pushed first. Rebase onto them and retry once.
	if _, err := s.git("fetch", "origin", branch); err != nil {
		return "", err
	}
	if out, err := s.git("rebase", "FETCH_HEAD"); err != nil {
		_, _ = s.git("rebase", "--abort")
		return out, fmt.Errorf(
			"state branch %s has conflicting changes that were not merged automatically.\n"+
				"Resolve by hand — .state files decide what is released:\n%s", branch, out)
	}
	if out, err := s.git("push", "origin", branch); err != nil {
		return out, err
	}
	return "pushed to " + branch + " (after rebase)", nil
}
