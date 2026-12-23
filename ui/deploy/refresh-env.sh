#!/usr/bin/env bash
# Refresh the cluster credentials from .env without rebuilding the image.
#
# The target clusters live about 8 hours, so KONFLUX_TOKEN and friends expire
# on that cadence. Update .env, then run this:
#
#   ./ui/deploy/refresh-env.sh [namespace]
set -euo pipefail

NAMESPACE=${1:-${OCR_UI_NAMESPACE:-osp-release-ui}}
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

command -v oc >/dev/null || die 'oc is not installed'
oc whoami >/dev/null 2>&1 || die 'not logged in — run oc login first'
[[ -f "${REPO_ROOT}/.env" ]] || die "no .env at ${REPO_ROOT}"

# Keep the existing API token so browsers already signed in stay signed in.
API_TOKEN=$(oc -n "${NAMESPACE}" get secret release-env \
  -o jsonpath='{.data.OCR_API_TOKEN}' 2>/dev/null | base64 --decode) \
  || die "no release-env secret in ${NAMESPACE} — run deploy.sh first"
[[ -n "${API_TOKEN}" ]] || die 'existing secret has no OCR_API_TOKEN — run deploy.sh first'

ENV_TMP=$(mktemp)
trap 'rm -f "${ENV_TMP}"' EXIT
sed -E 's/^[[:space:]]*export[[:space:]]+//; s/^([A-Za-z_][A-Za-z0-9_]*)="(.*)"$/\1=\2/' \
  "${REPO_ROOT}/.env" >"${ENV_TMP}"
# See deploy.sh: guard against a .env with no trailing newline.
printf '\n' >>"${ENV_TMP}"
printf 'OCR_API_TOKEN=%s\n' "${API_TOKEN}" >>"${ENV_TMP}"

oc -n "${NAMESPACE}" create secret generic release-env --from-env-file="${ENV_TMP}" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null

oc -n "${NAMESPACE}" rollout restart deployment/release-ui >/dev/null
oc -n "${NAMESPACE}" rollout status deployment/release-ui --timeout=180s

printf '\nCredentials refreshed. Your sign-in token is unchanged.\n'
