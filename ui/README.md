# Release UI

A click-driven front end for `release-scripts/one-click-release.sh`, served from
an OpenShift cluster.

**The release scripts are not modified and are not reimplemented.** The UI runs
the same `one-click-release.sh` you would run in a terminal and streams its
output back. Anything the CLI can do, it does here for the same reason and with
the same safeguards.

## How it works

```
browser ──https──▶ Route ──▶ pod
                             ├── release-ui (Go)  static UI + JSON/SSE API
                             └── one-click-release.sh under a PTY
                                   credentials from the release-env Secret
```

Credentials never reach the browser. The browser only names a command — *verify
1.24.5 build* — and the pod, which holds the tokens, runs it.

### Why a PTY

`production-release/execute.sh` reads approval input from `/dev/tty` directly
(lines 81, 264, 294), not from stdin, and returns 2 when that open fails. A
runner using ordinary pipes cannot drive the production steps at all. Running
the script under a pseudo-terminal makes both the `/dev/tty` reads and the
plain stdin reads in `ocr_confirm_action` work, with the scripts untouched.

### Where the step list comes from

`ui/steps.go` parses `STAGE_STEPS` and `ocr_step_title()` out of each stage's
`verify.sh` at runtime, and reads status from the newest `report_*.md` for the
release. Add or rename a step in the scripts and the UI follows automatically —
there is no second copy of the step list to keep in sync.

## Deploying

```bash
oc login <cluster>
./start-release                  # alias for ui/deploy/deploy.sh
./start-release my-namespace     # defaults to osp-release-ui
```

New here? [GETTING-STARTED.md](GETTING-STARTED.md) walks through a full release
cycle instead.

It builds in-cluster from your working tree (no external registry), creates the
`release-env` Secret from your `.env`, and prints the URL and a generated API
token. Paste the token into the sign-in box once.

When the cluster's 8-hour tokens expire, update `.env` and run:

```bash
./ui/deploy/refresh-env.sh
```

That re-reads `.env` and restarts the pod. Your sign-in token is preserved, so
nobody has to sign in again.

### `.env` requirements

Everything in `.env.example`, plus **`GH_TOKEN`**. On a laptop `gh` authenticates
through the OS keyring, which does not exist in a container — without `GH_TOKEN`
every `gh` call in the scripts fails.

## What cannot run in the cluster

The target ROSA cluster has no route to Red Hat's internal network — the
hostnames do not even resolve in DNS, so there is no proxy workaround.

| Steps | Needs | Status in UI |
|---|---|---|
| 1.5, 1.6, 1.12 | `gitlab.cee.redhat.com` | greyed out, marked **local only** — run from your laptop |
| 3.2 (the copy itself) | `registry-proxy.engineering.redhat.com` + VPN | marked **manual** |

Step 3.2 is not a new limitation: `write_copy_script()` only ever *generates*
`copy-index-images-<version>-stage.sh` for you to run. The CLI behaves the same
way.

Everything else runs in the pod: all of build, all of production-release, all of
base-image-update, and 10 of 13 config steps.

## Where release state lives

Reports and `.state/` are kept in a **private** repository, one branch per
release — `release/1.24.5` in
<https://github.com/anwesha-palit-redhat/osp-release-reports>.

This is not cosmetic. `.state/stage-core-snapshot` and the `user-prod-*-snapshot`
files are written during build and read by `production-release/verify.sh` to
confirm what you actually released. The cluster is ephemeral, so a PVC alone
would lose them mid-release; and the steps that must run on a laptop need the
same state the pod has.

The PVC is still used — as the working checkout.

| When | What happens |
|---|---|
| before any run | pod checks out `release/<version>`, taking anything a laptop pushed |
| after any run | pod commits and pushes the reports and state it produced |
| local step | `ocr-local.sh` pulls, runs, then commits and pushes |

Conflicts are never auto-resolved. On a rebase conflict both the pod and
`ocr-local.sh` stop and tell you, because last-writer-wins on a pinned
production snapshot is exactly the failure to avoid. In practice collisions
are unlikely: the local-only steps write `step-1-12-*` and `product-listing`,
which nothing else touches.

Point it somewhere else with `OCR_STATE_REPO`. Leave it unset and the UI falls
back to PVC-only, which it logs loudly at startup.

### Running a local step

```bash
./ui/deploy/ocr-local.sh verify  1.24.5 --stage config --step 1.5
./ui/deploy/ocr-local.sh execute 1.24.5 --stage config --step 1.6
```

Same arguments you would pass to `one-click-release.sh`. The wrapper handles
the pull and push; the release script itself is unchanged and unaware.

## Approvals

Approval prompts are not bypassed. The UI recognises each prompt the scripts
emit and offers buttons instead of typing, but every one still needs a human
click:

| Prompt | UI |
|---|---|
| `Type exactly: execute <version> <stage> <step>` | **Approve** |
| `⚠ Production release gate` | **Approve production release**, then a second confirming click |
| `Type "s" to skip this step…` | **Skip this step** / **Stop** |
| `Proceed …? (yes/no)` | **Yes** / **No** |
| `Enter the <kind> snapshot to use [latest]` | **Use `<latest>`**, or type an alternative |
| `Enter release date (YYYY-MM-DD)` | date picker |

The production gate takes two clicks on purpose. A four-step production release
should not be one mis-click away.

## Security

- The pod refuses to start without `OCR_API_TOKEN`; there is no unauthenticated mode.
- Every API route is gated on that token, held in an HttpOnly, SameSite=Strict cookie.
- Command arguments are validated against the scripts' own stage and step lists
  and passed as separate argv entries. No shell is involved, so nothing in a
  request can be injected into a command line.
- `/api/report` is confined to the report root and cannot read other files.
- `.dockerignore` keeps `.env` out of the image. Credentials exist only in the
  Secret.

Note the shared token gives everyone who has it the same identity, so the audit
log shows *what* ran but not *who* ran it. If you later want per-user
attribution on production releases, swap the `auth` function in `main.go` for a
GitHub OAuth device-flow check — it is the only place that decision lives.

## Development

```bash
cd ui
go vet ./... && go build -o /tmp/release-ui .

OCR_API_TOKEN=dev \
OCR_REPO_ROOT=$(git rev-parse --show-toplevel) \
OCR_REPORT_ROOT=$(git rev-parse --show-toplevel)/reports \
PORT=8099 /tmp/release-ui
```

Then open <http://localhost:8099>. The cookie is marked `Secure` only when the
request arrives over TLS, so plain-http local testing works.
