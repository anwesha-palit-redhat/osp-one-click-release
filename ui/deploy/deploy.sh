#!/usr/bin/env bash
# Deploy the release UI into the current OpenShift cluster.
#
# Builds in-cluster from the local working tree, so no external registry and no
# push credentials are needed. Re-run it any time to roll out script changes.
#
#   ./ui/deploy/deploy.sh [namespace]
#
# Requires: oc, logged in. Reads .env from the repository root.
set -euo pipefail

NAMESPACE=${1:-${OCR_UI_NAMESPACE:-osp-release-ui}}
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
DEPLOY_DIR="${REPO_ROOT}/ui/deploy"
APP=release-ui

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

command -v oc >/dev/null || die 'oc is not installed'
oc whoami >/dev/null 2>&1 || die 'not logged in — run oc login first'
[[ -f "${REPO_ROOT}/.env" ]] || die "no .env at ${REPO_ROOT} — copy .env.example and fill it in"

printf 'Cluster:   %s\n' "$(oc whoami --show-server)"
printf 'Namespace: %s\n\n' "${NAMESPACE}"

oc get namespace "${NAMESPACE}" >/dev/null 2>&1 || oc create namespace "${NAMESPACE}" >/dev/null
oc project "${NAMESPACE}" >/dev/null

# --- credentials ------------------------------------------------------------
# The API token is generated once and kept in the Secret, so re-running this
# script does not invalidate the token already pasted into people's browsers.
if existing=$(oc get secret release-env -o jsonpath='{.data.OCR_API_TOKEN}' 2>/dev/null) && [[ -n "${existing}" ]]; then
  API_TOKEN=$(printf '%s' "${existing}" | base64 --decode)
  printf '→ reusing the existing API token\n'
else
  API_TOKEN=$(openssl rand -hex 24)
  printf '→ generated a new API token\n'
fi

# --from-env-file parses KEY=value and ignores comments. The .env file uses
# "export KEY=value", so strip the export prefix and surrounding quotes first.
ENV_TMP=$(mktemp)
trap 'rm -f "${ENV_TMP}"' EXIT
sed -E 's/^[[:space:]]*export[[:space:]]+//; s/^([A-Za-z_][A-Za-z0-9_]*)="(.*)"$/\1=\2/' \
  "${REPO_ROOT}/.env" >"${ENV_TMP}"
# A .env without a trailing newline would otherwise splice the token onto the
# last variable, corrupting it and losing OCR_API_TOKEN. Blank lines are
# ignored by --from-env-file, so adding one unconditionally is safe.
printf '\n' >>"${ENV_TMP}"
printf 'OCR_API_TOKEN=%s\n' "${API_TOKEN}" >>"${ENV_TMP}"

oc create secret generic release-env --from-env-file="${ENV_TMP}" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
printf '→ secret release-env updated\n'

# --- build ------------------------------------------------------------------
if ! oc get buildconfig "${APP}" >/dev/null 2>&1; then
  oc new-build --binary --name="${APP}" --strategy=docker >/dev/null
  oc patch "bc/${APP}" --type=merge \
    -p '{"spec":{"strategy":{"dockerStrategy":{"dockerfilePath":"ui/Dockerfile"}}}}' >/dev/null
  printf '→ buildconfig created\n'
fi

printf '→ building from %s (this takes a few minutes the first time)\n\n' "${REPO_ROOT}"
oc start-build "${APP}" --from-dir="${REPO_ROOT}" --follow

# --- deploy -----------------------------------------------------------------
IMAGE="image-registry.openshift-image-registry.svc:5000/${NAMESPACE}/${APP}:latest"
STATE_REPO=${OCR_STATE_REPO:-https://github.com/anwesha-palit-redhat/osp-release-reports.git}
sed -e "s|IMAGE_PLACEHOLDER|${IMAGE}|" -e "s|STATE_REPO_PLACEHOLDER|${STATE_REPO}|" \
  "${DEPLOY_DIR}/manifests.yaml" | oc apply -f - >/dev/null

oc rollout restart "deployment/${APP}" >/dev/null
oc rollout status "deployment/${APP}" --timeout=180s

ROUTE=$(oc get route "${APP}" -o jsonpath='{.spec.host}')

cat <<EOF

────────────────────────────────────────────────────────────
  URL:   https://${ROUTE}
  Token: ${API_TOKEN}
────────────────────────────────────────────────────────────

Paste the token into the sign-in box once; it is stored as an
HttpOnly cookie. The token is not printed again unless you ask
for it:

  oc -n ${NAMESPACE} get secret release-env \\
    -o jsonpath='{.data.OCR_API_TOKEN}' | base64 --decode

EOF
