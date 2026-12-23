#!/usr/bin/env bash
# Run a release step locally against the shared release state.
#
# Use this for the steps the cluster cannot run — config 1.5, 1.6 and 1.12,
# which need gitlab.cee.redhat.com, and the step 3.2 image copy, which needs
# the internal registry over VPN.
#
# It pulls the release's state branch, runs one-click-release.sh against it
# with exactly the arguments you pass, then commits and pushes the result, so
# the pod and your laptop stay on one source of truth.
#
#   ./ui/deploy/ocr-local.sh verify 1.24.5 --stage config --step 1.5
#   ./ui/deploy/ocr-local.sh execute 1.24.5 --stage config --step 1.6
#
# Requires: git, gh (or GH_TOKEN), and .env sourced for the release scripts.
set -euo pipefail

STATE_REPO=${OCR_STATE_REPO:-https://github.com/anwesha-palit-redhat/osp-release-reports.git}
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK_DIR=${OCR_STATE_DIR:-${REPO_ROOT}/.release-state}

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

[[ $# -ge 2 ]] || die "usage: $(basename "$0") <verify|execute> <version> [options...]"

COMMAND=$1
VERSION=$2
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "expected a version like 1.24.5, got ${VERSION}"
BRANCH="release/${VERSION}"

# --- credentials ------------------------------------------------------------
if [[ -z "${GH_TOKEN:-}" ]]; then
  if [[ -f "${REPO_ROOT}/.env" ]]; then
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/.env"
  fi
fi
[[ -n "${GH_TOKEN:-}" ]] || die 'GH_TOKEN is not set — add it to .env'
export GH_TOKEN

git_state() {
  # SC2016: ${GH_TOKEN} must stay unexpanded — git runs the helper itself and
  # expands it then, which keeps the token out of the process arguments.
  # shellcheck disable=SC2016
  git -C "${WORK_DIR}" \
    -c credential.helper= \
    -c 'credential.helper=!f(){ echo username=x-access-token; echo "password=${GH_TOKEN}"; };f' \
    -c "user.name=${GITHUB_USER:-one-click-release-bot}" \
    -c "user.email=${GITHUB_EMAIL:-one-click-release-bot@redhat.com}" \
    "$@"
}

# --- pull -------------------------------------------------------------------
if [[ ! -d "${WORK_DIR}/.git" ]]; then
  printf '→ cloning release state into %s\n' "${WORK_DIR}"
  mkdir -p "${WORK_DIR}"
  git -C "${WORK_DIR}" init -q
  git -C "${WORK_DIR}" remote add origin "${STATE_REPO}"
fi

printf '→ pulling %s\n' "${BRANCH}"
if git_state fetch --depth=50 origin "${BRANCH}" 2>/dev/null; then
  git_state checkout -q -B "${BRANCH}" FETCH_HEAD
else
  printf '  (no %s on the remote yet — starting it)\n' "${BRANCH}"
  git_state checkout -q -B "${BRANCH}"
fi

# --- run --------------------------------------------------------------------
printf '→ running: one-click-release.sh %s\n\n' "$*"
set +e
OCR_REPORT_ROOT="${WORK_DIR}" "${REPO_ROOT}/release-scripts/one-click-release.sh" "$@"
RC=$?
set -e
printf '\n→ script exited %d\n' "${RC}"

# --- record the run ---------------------------------------------------------
# Same append-only history the pod writes, so RELEASE.md shows laptop and
# cluster runs in one timeline. Tab-separated and append-only, so a rebase
# merges the two sides line by line.
printf '%s\tlaptop\t%s\t%d\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(printf '%s' "$*" | tr '\t' ' ')" "${RC}" \
  >>"${WORK_DIR}/history.tsv"

# --- push -------------------------------------------------------------------
git_state add -A
if git_state diff --cached --quiet; then
  printf '→ no state changes to push\n'
  exit "${RC}"
fi

git_state commit -q -m "${VERSION}: local ${COMMAND} $* ($(date -u +%Y-%m-%dT%H:%M:%SZ))"

if ! git_state push origin "${BRANCH}" 2>/dev/null; then
  printf '→ remote moved; rebasing\n'
  git_state fetch origin "${BRANCH}"
  if ! git_state rebase FETCH_HEAD; then
    git_state rebase --abort || true
    die "state branch ${BRANCH} has conflicting changes.
Resolve by hand in ${WORK_DIR} — .state files decide what is released."
  fi
  git_state push origin "${BRANCH}"
fi

printf '→ pushed to %s\n' "${BRANCH}"
exit "${RC}"
