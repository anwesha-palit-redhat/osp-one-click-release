# Getting started with the release UI

A walkthrough of a full release cycle, from an empty ROSA cluster to a
production release. For how the thing is built and why, see
[README.md](README.md).

The release scripts are not modified. The UI runs
`release-scripts/one-click-release.sh` and streams its output back, so anything
you read here maps one-to-one onto a command you could type yourself.

---

## 0. One-time setup on your laptop

```bash
cp .env.example .env
```

Fill in every value, including **`GH_TOKEN`** — on a laptop `gh` authenticates
through the OS keyring, which does not exist in a container, so the pod needs
the token explicitly. A classic PAT with the `repo` scope is enough.

Make sure `.env` ends with a newline. Without one, the last variable and the
generated API token get spliced together.

You also need `oc` and `git`.

---

## 1. Each time you get a fresh cluster

```bash
oc login https://api.<your-cluster>:443 --username cluster-admin --password <pw>
./start-release
```

A few minutes on the first run, faster afterwards. It builds the image inside
the cluster — no external registry — creates the `release-env` Secret from your
`.env`, and finishes with:

```
────────────────────────────────────────────────────────────
  URL:   https://release-ui-osp-release-ui.apps.rosa.<cluster>...
  Token: <48 hex characters>
────────────────────────────────────────────────────────────
```

Open the URL and paste the token once. It is stored as an HttpOnly cookie.

**Nothing is lost between clusters.** Reports and `.state` live in a private
git repository, one branch per release, so a new cluster picks up exactly where
the dead one left off. That is the whole reason for the git branch — see
[README.md](README.md#where-release-state-lives).

Lost the token?

```bash
oc -n osp-release-ui get secret release-env \
  -o jsonpath='{.data.OCR_API_TOKEN}' | base64 --decode
```

---

## 2. Driving a release

Type the release version (`1.24.5`) and pick a stage tab. You get the stage's
steps with live status from the most recent report.

| Button | Equivalent command |
|---|---|
| **Verify stage** | `verify 1.24.5 --stage build` |
| **Verify config + build + image-copy** | `verify 1.24.5` |
| **Execute next blocked step** | `execute 1.24.5 --stage build` |
| **Verify** / **Execute** on a row | the same with `--step 2.10` |
| **Run through this stage** | `run 1.24.5 --through build` |

Verify is read-only. Run it as often as you like.

Output streams live into the console on the right. **Cancel** signals the whole
process group.

### Prompts become buttons

Approvals are not bypassed — every one still needs a human click. When the
script prompts, the console grows a panel:

| What the script asks | What you click |
|---|---|
| `Type exactly: execute 1.24.5 build 2.10` | **Approve** |
| `⚠ Production release gate` | **Approve production release**, then a confirming click |
| `Type "s" to skip this step…` | **Skip this step** / **Stop** |
| `Proceed …? (yes/no)` | **Yes** / **No** |
| `Enter the stage-core-snapshot [snap-abc]` | **Use snap-abc**, or type another |
| `Enter release date (YYYY-MM-DD)` | date picker |

The production gate takes two clicks on purpose. A four-step production release
should not be one mis-click away.

### After every run

The pod commits and pushes what the run produced. You will see this as the last
line in the console:

```
[state] pushed to release/1.24.5
```

If it says `publish FAILED`, the run itself still happened — only the push
did not. Fix the cause and the next run will carry the state forward.

---

## 3. The steps the cluster cannot run

Config **1.5**, **1.6** and **1.12** are greyed out and marked *local only*.
They read `gitlab.cee.redhat.com`, which this cluster cannot resolve — not a
firewall, the DNS name does not exist there, so there is no proxy workaround.

Run them from your laptop with exactly the arguments you would have used:

```bash
./ui/deploy/ocr-local.sh verify  1.24.5 --stage config --step 1.5
./ui/deploy/ocr-local.sh execute 1.24.5 --stage config --step 1.6
```

The wrapper pulls the release's state branch, runs the unmodified script
against it, then commits and pushes. The pod sees your work on its next run,
and you see the pod's.

### The image copy

Step 3.2 does not copy anything — it never did, in the CLI either. It writes
`copy-index-images-1.24.5-stage.sh` into the report tree, which the pod then
pushes to the state branch. So:

```bash
# pull the branch (ocr-local.sh does this for you, or clone it directly)
./ui/deploy/ocr-local.sh verify 1.24.5 --stage image-copy --step 3.2

# then, on VPN with quay.io login active:
./.release-state/1.24/1.24.5/image-copy/copy-index-images-1.24.5-stage.sh
```

Afterwards click **Verify** on 3.2 in the UI. That check reads quay.io, which
the pod *can* reach, so it confirms the digests landed.

---

## 4. Coming back after the cluster dies

You lose nothing. The cluster is disposable; the branch is the memory.

```bash
oc login https://api.<the-new-cluster>:443 --username cluster-admin --password <pw>
./start-release
```

The first run for a release clones `release/<version>` onto the fresh PVC, so
the pod resumes with the same reports and the same `.state` — including the
pinned snapshots that decide what gets released.

### RELEASE.md — where you left off

Every release branch carries a `RELEASE.md`, regenerated after each run from
the reports and `.state` files, so it cannot drift from them. Read it first:

```bash
git clone -b release/1.24.5 \
  https://github.com/anwesha-palit-redhat/osp-release-reports.git
```

It contains:

- **Where things stand** — per stage: done, blocked and skipped counts, the
  blocking step, and the latest report
- **Pick up here** — the blocking step of each stage with its recorded reason;
  usually the only part you need
- **Per-stage tables** — every step with its status and detail
- **Recent runs** — the last 25 runs, newest first, each marked `cluster` or
  `laptop`, with the command and whether it passed, blocked, or failed

The run log lives in `history.tsv` beside it: append-only and tab-separated,
so a laptop run and a cluster run that race merge line by line on rebase
rather than conflicting.

Do not edit `RELEASE.md` — the next run overwrites it.

## 5. Switching between the laptop and the UI

You can move between the two at any point, mid-release, in either direction.
They are not separate workflows — both run the same script against the same
state branch.

```
             push                              push
  laptop  ─────────▶  release/1.24.5  ◀─────────  pod
  ocr-local.sh           (private repo)        the UI
             pull                              pull
```

The pod pulls the branch before every run and pushes after it. `ocr-local.sh`
does the same around a local invocation. So whichever side you use next picks
up what the other did.

**UI → laptop.** Just run the command. The wrapper pulls first:

```bash
./ui/deploy/ocr-local.sh verify 1.24.5 --stage config --step 1.5
```

**Laptop → UI.** Nothing to do. Click **Refresh** in the UI, or just start the
next run — the pod pulls the branch before it begins.

**Reading the state directly**, without running anything:

```bash
git clone https://github.com/anwesha-palit-redhat/osp-release-reports.git
cd osp-release-reports && git checkout release/1.24.5
```

### Which side should run what

| | Where |
|---|---|
| config 1.5, 1.6, 1.12 | **laptop** — need `gitlab.cee.redhat.com` |
| the step 3.2 copy script | **laptop** — needs VPN and the internal registry |
| everything else | **either**, and the UI is easier |

### The one rule

Do not run the same release on both sides at once. Both push to the same
branch, and a conflict in `.state` is not auto-resolved — by design, because
`.state/stage-core-snapshot` and the `user-prod-*-snapshot` files decide what
gets released to production. If you do hit a conflict, both sides stop and
tell you rather than guessing.

In practice this is hard to trip: the local-only steps write `step-1-12-*` and
`product-listing`, which nothing else touches.

## 6. Every ~8 hours

Cluster tokens expire with the cluster. Update `.env`, then:

```bash
./ui/deploy/refresh-env.sh
```

Re-reads `.env` and restarts the pod. No rebuild, and your sign-in token is
preserved, so nobody has to sign in again.

---

## Troubleshooting

**"Invalid token" even though the token is right.** Hard-reload once
(`Cmd+Shift+R`). The image is rebuilt at the same URL, so a browser can hold a
stale `app.js`. Assets are served `no-store` to prevent this, but a copy cached
before that change persists until one forced reload.

**Pod will not start, `OCR_API_TOKEN is not set`.** Your `.env` has no trailing
newline, so the token was spliced onto the last variable. Add the newline,
delete the secret, and re-run `./start-release`.

**`[state] publish FAILED: … dubious ownership`.** The PVC is not owned by the
pod's random UID. Current builds pass `safe.directory`; if you see this, the
pod is running an older image — re-run `./start-release`.

**A step shows UNKNOWN.** No report exists yet for that version and stage. Run
**Verify stage** once.

**Check what the pod is actually doing:**

```bash
oc -n osp-release-ui logs -l app=release-ui --tail=50
oc -n osp-release-ui get pods
```
