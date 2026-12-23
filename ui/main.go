package main

import (
	"crypto/subtle"
	"embed"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
)

//go:embed static
var staticFS embed.FS

type Server struct {
	repoRoot   string
	reportRoot string
	token      string
	state      *StateRepo // nil when OCR_STATE_REPO is unset

	mu       sync.Mutex
	sessions map[string]*Session
}

func main() {
	srv := &Server{
		repoRoot:   envOr("OCR_REPO_ROOT", "/app/repo"),
		reportRoot: envOr("OCR_REPORT_ROOT", "/data/reports"),
		token:      strings.TrimSpace(os.Getenv("OCR_API_TOKEN")),
		sessions:   map[string]*Session{},
	}
	if srv.token == "" {
		log.Fatal("OCR_API_TOKEN is not set; refusing to start an unauthenticated release runner")
	}
	if err := os.MkdirAll(srv.reportRoot, 0o755); err != nil {
		log.Fatalf("cannot create report root %s: %v", srv.reportRoot, err)
	}

	// The report root doubles as the state repository checkout when one is
	// configured, so reports and .state are versioned per release.
	if srv.state = newStateRepo(srv.reportRoot); srv.state != nil {
		if err := srv.state.ensure(); err != nil {
			log.Printf("warning: state repo unavailable, running PVC-only: %v", err)
			srv.state = nil
		} else {
			log.Printf("state repo: %s", srv.state.URL)
		}
	} else {
		log.Printf("OCR_STATE_REPO unset — state stays on the PVC and is lost with the cluster")
	}

	sub, err := fs.Sub(staticFS, "static")
	if err != nil {
		log.Fatal(err)
	}

	mux := http.NewServeMux()
	// The shell is public so the login form can render; every API route below
	// is gated, so an unauthenticated visitor can see nothing but the form.
	//
	// no-store because the image is rebuilt in place on the same URL: a cached
	// app.js from a previous deploy would otherwise keep running indefinitely.
	files := http.FileServer(http.FS(sub))
	mux.Handle("/", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store, must-revalidate")
		files.ServeHTTP(w, r)
	}))

	mux.HandleFunc("/api/login", srv.handleLogin)
	mux.HandleFunc("/api/config", srv.auth(srv.handleConfig))
	mux.HandleFunc("/api/versions", srv.auth(srv.handleVersions))
	mux.HandleFunc("/api/status", srv.auth(srv.handleStatus))
	mux.HandleFunc("/api/report", srv.auth(srv.handleReport))
	mux.HandleFunc("/api/run", srv.auth(srv.handleRun))
	mux.HandleFunc("/api/stream", srv.auth(srv.handleStream))
	mux.HandleFunc("/api/input", srv.auth(srv.handleInput))
	mux.HandleFunc("/api/cancel", srv.auth(srv.handleCancel))

	port := envOr("PORT", "8080")
	log.Printf("release UI listening on :%s (repo=%s reports=%s)", port, srv.repoRoot, srv.reportRoot)
	log.Fatal(http.ListenAndServe(":"+port, mux))
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// --- auth -----------------------------------------------------------------

const cookieName = "ocr_session"

// auth gates a handler on the shared token, supplied as a cookie. A cookie
// rather than a header because EventSource cannot set headers on /api/stream.
func (s *Server) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		c, err := r.Cookie(cookieName)
		if err != nil || subtle.ConstantTimeCompare([]byte(c.Value), []byte(s.token)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Token string `json:"token"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	// Tokens are copied out of a terminal, so a stray newline or space is the
	// most likely reason a correct token looks wrong.
	submitted := strings.TrimSpace(body.Token)
	if subtle.ConstantTimeCompare([]byte(submitted), []byte(s.token)) != 1 {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	// Secure only over TLS: the Route terminates TLS and forwards the scheme,
	// but a plain-http port-forward for local testing would drop the cookie.
	secure := r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https"
	http.SetCookie(w, &http.Cookie{
		Name:     cookieName,
		Value:    submitted,
		Path:     "/",
		HttpOnly: true,
		Secure:   secure,
		SameSite: http.SameSiteStrictMode,
		MaxAge:   12 * 3600,
	})
	writeJSON(w, map[string]bool{"ok": true})
}

// --- validation -----------------------------------------------------------

var (
	reVersion = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)
	reMinor   = regexp.MustCompile(`^[0-9]+\.[0-9]+$`)
	reSkip    = regexp.MustCompile(`^[0-9a-z.,-]+$`)
)

func validStage(stage string) bool {
	for _, s := range allStages {
		if s == stage {
			return true
		}
	}
	return false
}

func (s *Server) validStep(stage, step string) bool {
	for _, st := range loadStages(s.repoRoot) {
		if st.Name != stage {
			continue
		}
		for _, x := range st.Steps {
			if x.ID == step {
				return true
			}
		}
	}
	return false
}

// --- handlers -------------------------------------------------------------

func (s *Server) handleConfig(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, map[string]any{
		"stages":     loadStages(s.repoRoot),
		"stageOrder": stageOrder,
	})
}

func (s *Server) handleVersions(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, knownVersions(s.reportRoot))
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	version := r.URL.Query().Get("version")
	if !reVersion.MatchString(version) {
		http.Error(w, "invalid version", http.StatusBadRequest)
		return
	}
	writeJSON(w, loadStatus(s.reportRoot, version))
}

// handleReport serves a report markdown file. The path is confined to the
// report root so a crafted query cannot read arbitrary files from the pod.
func (s *Server) handleReport(w http.ResponseWriter, r *http.Request) {
	raw := r.URL.Query().Get("path")
	clean := filepath.Clean(raw)
	root := filepath.Clean(s.reportRoot)
	if !strings.HasPrefix(clean, root+string(os.PathSeparator)) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	data, err := os.ReadFile(clean)
	if err != nil {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = w.Write(data)
}

type runRequest struct {
	Command string `json:"command"` // verify | execute | run | unfreeze
	Version string `json:"version"`
	Stage   string `json:"stage"`
	Step    string `json:"step"`
	Skip    string `json:"skip"`
	Through string `json:"through"`
	Force   bool   `json:"force"`
	// Advisory type for config step 1.1: RHEA, RHSA or RHBA. Passed to the
	// script as OCR_ADVISORY_TYPE rather than as a flag, so the CLI keeps its
	// existing argument surface.
	AdvisoryType string `json:"advisoryType"`
}

var advisoryTypes = map[string]bool{"RHEA": true, "RHSA": true, "RHBA": true}

// buildArgs turns a request into argv for one-click-release.sh. Every value is
// validated against the script's own vocabulary and passed as a separate
// argument — there is no shell in the path, so nothing here can be injected.
func (s *Server) buildArgs(req runRequest) ([]string, error) {
	switch req.Command {
	case "verify", "execute", "run":
		// base-image-update acts on a release branch, so the patch number is
		// irrelevant and 1.23 is the natural thing to type. The script still
		// insists on X.Y.Z, so pad it here rather than changing the script.
		if req.Stage == "base-image-update" && reMinor.MatchString(req.Version) {
			req.Version += ".0"
		}
		if !reVersion.MatchString(req.Version) {
			return nil, fmt.Errorf("invalid version")
		}
	case "unfreeze":
		if !reMinor.MatchString(req.Version) {
			return nil, fmt.Errorf("unfreeze needs MAJOR.MINOR, e.g. 1.24")
		}
		return []string{"unfreeze", req.Version}, nil
	default:
		return nil, fmt.Errorf("unknown command")
	}

	args := []string{req.Command, req.Version}

	if req.Stage != "" {
		if !validStage(req.Stage) {
			return nil, fmt.Errorf("invalid stage")
		}
		args = append(args, "--stage", req.Stage)
	}
	if req.Step != "" {
		if req.Stage == "" {
			return nil, fmt.Errorf("--step requires a stage")
		}
		if !s.validStep(req.Stage, req.Step) {
			return nil, fmt.Errorf("invalid step for stage")
		}
		args = append(args, "--step", req.Step)
	}
	if req.Skip != "" {
		if !reSkip.MatchString(req.Skip) {
			return nil, fmt.Errorf("invalid skip list")
		}
		args = append(args, "--skip", req.Skip)
	}

	switch req.Command {
	case "execute":
		if req.Stage == "" {
			return nil, fmt.Errorf("execute requires a stage")
		}
		if req.Force {
			args = append(args, "--force")
		}
	case "run":
		if !validStage(req.Through) || req.Through == "production-release" || req.Through == "base-image-update" {
			return nil, fmt.Errorf("run needs --through config, build or image-copy")
		}
		args = append(args, "--through", req.Through)
	}
	return args, nil
}

func (s *Server) handleRun(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req runRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	args, err := s.buildArgs(req)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Pull anything a laptop pushed for this release before running, so the
	// pod never works from stale state.
	var onExit func(*Session)
	if s.state != nil && req.Command != "unfreeze" {
		if err := s.state.checkout(req.Version); err != nil {
			http.Error(w, "could not sync release state: "+err.Error(), http.StatusBadGateway)
			return
		}
		version, summary := req.Version, strings.Join(args, " ")
		onExit = func(sess *Session) {
			_, code := sess.status()
			out, err := s.state.publish(version, summary, code)
			if err != nil {
				sess.emit(Event{Type: "out", Data: "\n\n[state] publish FAILED: " + err.Error() + "\n"})
				log.Printf("session %s: state publish failed: %v", sess.ID, err)
				return
			}
			sess.emit(Event{Type: "out", Data: "\n\n[state] " + out + "\n"})
		}
	}

	var extraEnv []string
	if req.AdvisoryType != "" {
		if !advisoryTypes[req.AdvisoryType] {
			http.Error(w, "invalid advisory type", http.StatusBadRequest)
			return
		}
		extraEnv = append(extraEnv, "OCR_ADVISORY_TYPE="+req.AdvisoryType)
	}

	sess, err := startSession(s.repoRoot, s.reportRoot, args, extraEnv, onExit)
	if err != nil {
		http.Error(w, "failed to start: "+err.Error(), http.StatusInternalServerError)
		return
	}

	s.mu.Lock()
	s.sessions[sess.ID] = sess
	s.mu.Unlock()

	log.Printf("session %s started: %s", sess.ID, strings.Join(args, " "))
	writeJSON(w, map[string]any{"id": sess.ID, "args": args})
}

func (s *Server) session(r *http.Request) *Session {
	id := r.URL.Query().Get("id")
	if id == "" {
		var body struct {
			ID string `json:"id"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		id = body.ID
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.sessions[id]
}

func (s *Server) handleStream(w http.ResponseWriter, r *http.Request) {
	sess := s.session(r)
	if sess == nil {
		http.Error(w, "no such session", http.StatusNotFound)
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	send := func(ev Event) {
		b, _ := json.Marshal(ev)
		fmt.Fprintf(w, "data: %s\n\n", b)
		flusher.Flush()
	}

	replay, ch := sess.subscribe()
	for _, ev := range replay {
		send(ev)
	}
	if ch == nil { // already finished; replay included the exit event
		return
	}
	defer sess.unsubscribe(ch)

	for {
		select {
		case ev, open := <-ch:
			if !open {
				return
			}
			send(ev)
		case <-r.Context().Done():
			return
		}
	}
}

func (s *Server) handleInput(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		ID   string `json:"id"`
		Text string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	sess := s.sessions[body.ID]
	s.mu.Unlock()
	if sess == nil {
		http.Error(w, "no such session", http.StatusNotFound)
		return
	}
	if err := sess.write(body.Text); err != nil {
		http.Error(w, "session closed", http.StatusConflict)
		return
	}
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleCancel(w http.ResponseWriter, r *http.Request) {
	sess := s.session(r)
	if sess == nil {
		http.Error(w, "no such session", http.StatusNotFound)
		return
	}
	sess.cancel()
	writeJSON(w, map[string]bool{"ok": true})
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}
