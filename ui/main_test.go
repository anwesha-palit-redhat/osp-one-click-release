package main

import (
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// repoRoot locates the checkout so buildArgs can validate steps against the
// real scripts rather than a fixture that could drift from them.
func repoRoot(t *testing.T) string {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate test file")
	}
	return filepath.Dir(filepath.Dir(file))
}

func TestBuildArgs(t *testing.T) {
	s := &Server{repoRoot: repoRoot(t)}

	cases := []struct {
		name string
		req  runRequest
		want string // expected argv, or "" when an error is expected
	}{
		// base-image-update acts on a release branch, so a bare X.Y is
		// accepted and padded for the script, which still wants X.Y.Z.
		{"base-image-update execute, minor only",
			runRequest{Command: "execute", Version: "1.23", Stage: "base-image-update"},
			"execute 1.23.0 --stage base-image-update"},
		{"base-image-update verify, minor only",
			runRequest{Command: "verify", Version: "1.23", Stage: "base-image-update"},
			"verify 1.23.0 --stage base-image-update"},
		{"base-image-update with a full version is unchanged",
			runRequest{Command: "verify", Version: "1.23.4", Stage: "base-image-update"},
			"verify 1.23.4 --stage base-image-update"},

		// Padding must not leak into any other stage.
		{"build rejects a minor-only version",
			runRequest{Command: "execute", Version: "1.23", Stage: "build"}, ""},
		{"config rejects a minor-only version",
			runRequest{Command: "verify", Version: "1.23", Stage: "config"}, ""},

		// Existing guarantees.
		{"verify all stages",
			runRequest{Command: "verify", Version: "1.24.5"}, "verify 1.24.5"},
		{"step requires a stage",
			runRequest{Command: "verify", Version: "1.24.5", Step: "2.10"}, ""},
		{"known step is accepted",
			runRequest{Command: "verify", Version: "1.24.5", Stage: "build", Step: "2.10"},
			"verify 1.24.5 --stage build --step 2.10"},
		{"unknown step is rejected",
			runRequest{Command: "verify", Version: "1.24.5", Stage: "build", Step: "9.9"}, ""},
		{"execute requires a stage",
			runRequest{Command: "execute", Version: "1.24.5"}, ""},
		{"run refuses production-release",
			runRequest{Command: "run", Version: "1.24.5", Through: "production-release"}, ""},
		{"injection in the version is rejected",
			runRequest{Command: "verify", Version: "1.24.5; rm -rf /"}, ""},
		{"unfreeze takes major.minor",
			runRequest{Command: "unfreeze", Version: "1.23"}, "unfreeze 1.23"},
		{"unfreeze rejects a full version",
			runRequest{Command: "unfreeze", Version: "1.23.4"}, ""},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			args, err := s.buildArgs(tc.req)
			if tc.want == "" {
				if err == nil {
					t.Fatalf("expected an error, got args %q", strings.Join(args, " "))
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got := strings.Join(args, " "); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}

func TestMinorOf(t *testing.T) {
	for in, want := range map[string]string{"1.24.5": "1.24", "1.23.10": "1.23", "1.24": "1.24"} {
		if got := minorOf(in); got != want {
			t.Errorf("minorOf(%q) = %q, want %q", in, got, want)
		}
	}
}
