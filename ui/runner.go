package main

import (
	"crypto/rand"
	"encoding/hex"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
)

// A Session is one invocation of one-click-release.sh running under a PTY.
//
// The PTY matters: production-release/execute.sh reads from /dev/tty directly
// (not stdin) and returns 2 when that open fails, so a pipe-based runner cannot
// drive the production steps at all. Under a PTY both the /dev/tty reads and
// the plain stdin reads in ocr_confirm_action work, with the scripts unchanged.

type Event struct {
	Type string `json:"type"` // "out" | "exit"
	Data string `json:"data,omitempty"`
	Code int    `json:"code,omitempty"`
}

type Session struct {
	ID      string    `json:"id"`
	Args    []string  `json:"args"`
	Started time.Time `json:"started"`

	cmd *exec.Cmd
	tty *os.File

	onExit func(*Session)

	mu       sync.Mutex
	buf      []Event
	subs     map[chan Event]struct{}
	done     bool
	exitCode int
}

func newID() string {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		return hex.EncodeToString([]byte(time.Now().Format(time.RFC3339Nano)))
	}
	return hex.EncodeToString(b)
}

// start launches one-click-release.sh under a PTY and pumps its output into
// the session buffer and any subscribers.
func startSession(repoRoot, reportRoot string, args []string, extraEnv []string, onExit func(*Session)) (*Session, error) {
	script := repoRoot + "/release-scripts/one-click-release.sh"
	cmd := exec.Command(script, args...)
	cmd.Dir = repoRoot

	env := append(os.Environ(),
		"OCR_REPORT_ROOT="+reportRoot,
		// Force colour off: the UI renders plain text and ANSI codes only add noise.
		"TERM=dumb",
		"NO_COLOR=1",
	)
	cmd.Env = append(env, extraEnv...)

	// pty.Start sets Setsid and Setctty itself, which also gives the script its
	// own process group — cancel() relies on that to signal the whole tree.
	tty, err := pty.Start(cmd)
	if err != nil {
		return nil, err
	}

	s := &Session{
		ID:      newID(),
		Args:    args,
		Started: time.Now(),
		cmd:     cmd,
		tty:     tty,
		subs:    map[chan Event]struct{}{},
		onExit:  onExit,
	}

	go s.pump()
	return s, nil
}

func (s *Session) pump() {
	buf := make([]byte, 4096)
	for {
		n, err := s.tty.Read(buf)
		if n > 0 {
			s.emit(Event{Type: "out", Data: string(buf[:n])})
		}
		if err != nil {
			break
		}
	}

	code := 0
	if err := s.cmd.Wait(); err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			code = ee.ExitCode()
		} else {
			code = -1
		}
	}
	_ = s.tty.Close()

	// Record the code before the hook runs: publishing writes it into the
	// release journal. done stays false until afterwards so the hook can
	// still emit into the same console.
	s.mu.Lock()
	s.exitCode = code
	s.mu.Unlock()

	if s.onExit != nil {
		s.onExit(s)
	}

	s.mu.Lock()
	s.done = true
	s.mu.Unlock()

	s.emit(Event{Type: "exit", Code: code})

	// Close every subscriber channel so their SSE handlers return.
	s.mu.Lock()
	for ch := range s.subs {
		close(ch)
		delete(s.subs, ch)
	}
	s.mu.Unlock()
}

func (s *Session) emit(ev Event) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.buf = append(s.buf, ev)
	for ch := range s.subs {
		select {
		case ch <- ev:
		default: // slow consumer: it will catch up from the replay buffer
		}
	}
}

// subscribe returns the output so far plus a channel of subsequent events.
// The channel is nil when the session has already finished.
func (s *Session) subscribe() ([]Event, chan Event) {
	s.mu.Lock()
	defer s.mu.Unlock()

	replay := make([]Event, len(s.buf))
	copy(replay, s.buf)

	if s.done {
		return replay, nil
	}
	ch := make(chan Event, 256)
	s.subs[ch] = struct{}{}
	return replay, ch
}

func (s *Session) unsubscribe(ch chan Event) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.subs[ch]; ok {
		delete(s.subs, ch)
		close(ch)
	}
}

// write answers an interactive prompt. The caller supplies the exact text the
// script expects; a bare newline accepts a prompt's default.
func (s *Session) write(text string) error {
	s.mu.Lock()
	done := s.done
	s.mu.Unlock()
	if done {
		return os.ErrClosed
	}
	_, err := s.tty.Write([]byte(text + "\n"))
	return err
}

func (s *Session) cancel() {
	s.mu.Lock()
	done, pid := s.done, 0
	if s.cmd != nil && s.cmd.Process != nil {
		pid = s.cmd.Process.Pid
	}
	s.mu.Unlock()
	if done || pid == 0 {
		return
	}
	// Negative pid signals the whole process group created by Setsid.
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	go func() {
		time.Sleep(5 * time.Second)
		s.mu.Lock()
		stillRunning := !s.done
		s.mu.Unlock()
		if stillRunning {
			_ = syscall.Kill(-pid, syscall.SIGKILL)
		}
	}()
}

func (s *Session) status() (bool, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.done, s.exitCode
}
