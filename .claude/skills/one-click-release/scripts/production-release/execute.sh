#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034
set -euo pipefail

STAGE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR=$(cd "${STAGE_DIR}/.." && pwd)
source "${SCRIPTS_DIR}/lib/common.sh"
source "${SCRIPTS_DIR}/lib/report.sh"
source "${SCRIPTS_DIR}/lib/release.sh"
source "${SCRIPTS_DIR}/lib/stage-runner.sh"

STAGE_NAME='production-release'
STAGE_STEPS=(4.1 4.2 4.3 4.4 4.5 4.6 4.7 4.8 4.9 4.10 4.11 4.12 4.13 4.14)
# Steps that need a human at the keyboard (y/n prompt, snapshot entry, or a
# manual merge gate). Run-through mode skips them instead of auto-executing.
STAGE_RUN_THROUGH_MANUAL_STEPS=(4.3 4.4 4.5 4.6 4.8 4.14)

ensure_release_author() {
  if [[ -z "${RELEASE_AUTHOR:-}" ]]; then
    printf 'Enter the release author (release.appstudio.openshift.io/author): ' >&2
    read -r RELEASE_AUTHOR
    [[ -n "${RELEASE_AUTHOR}" ]] || {
      printf 'Release author is required.\n' >&2
      return 2
    }
    export RELEASE_AUTHOR
  fi
}

ocr_describe_action() {
  case "$1" in
    4.1) printf 'Stage releases are prerequisites; repair them in the build stage.\n' ;;
    4.2) printf 'Create the core production Release CR using the succeeded stage core snapshot.\n' ;;
    4.3) printf 'Ask whether a production bundle rebuild is needed; push the bundle placeholder commit only if you answer yes.\n' ;;
    4.4) printf 'Manual gate: record the production CSV PR you merged in openshift-pipelines/operator.\n' ;;
    4.5) printf 'Manual gate: record the bundle-on-push PR you merged after the production CSV PR.\n' ;;
    4.6) printf 'Prompt for the production bundle snapshot and compare its digests against the core snapshot.\n' ;;
    4.7) printf 'Create the bundle production Release CR.\n' ;;
    4.8) printf 'Ask whether a production index rebuild is needed; push the index placeholder commit only if you answer yes.\n' ;;
    4.9) printf 'Wait for devel renders, dispatch the production catalog render, validate and merge its exact generated PR, then check production index snapshots.\n' ;;
    4.10)
      printf 'Prompt for needed OCP versions, then create index production Release CRs.\n'
      printf '\nIndex snapshots to be released:\n'
      local _app _snap
      for _app in "${REPORT_BASE}/.state"/prod-4.9-openshift-pipelines-index-*-snapshot; do
        [[ -f "${_app}" ]] || continue
        _snap=$(<"${_app}")
        _app=$(basename "${_app}" | sed 's/^prod-4\.9-//;s/-snapshot$//')
        printf '  %s  →  %s\n' "${_app}" "${_snap}"
      done
      printf '\n'
      ;;
    4.11) printf 'Create the CDN production Release CR using the succeeded core production snapshot.\n' ;;
    4.12) printf 'Wait for the bundle image to appear on registry.redhat.io after the CDN pipeline completes.\n' ;;
    4.13) printf 'List downstream repos and revisions from the core snapshot for release tagging.\n' ;;
    4.14) printf 'Push v%s tag to each confirmed downstream repo.\n' "${VERSION}" ;;
  esac
}

find_app() {
  local kind=$1
  ocr_oc_get applications.appstudio.redhat.com -o json | jq -r --arg mm "${MM_DASHED}" --arg kind "${kind}" \
    '.items[] | select(.metadata.name | contains($kind) and contains($mm)) | .metadata.name' | head -1
}

find_prod_rp() {
  local app=$1 exclude=${2:-}
  ocr_oc_get releaseplans -o json | jq -r --arg app "${app}" --arg exclude "${exclude}" '
    [.items[] | select(.spec.application==$app and (.metadata.name|contains("prod")))
      | select($exclude=="" or (.metadata.name|contains($exclude)|not))][0].metadata.name // empty'
}

successful_snapshot() {
  local kind=$1 env=$2 exclude=${3:-}
  local data
  data=$(ocr_oc_get releases -o json) || return 1
  ocr_latest_successful_release_snapshot "${data}" "${kind}" "${env}" "${exclude}"
}

existing_release_for_snapshot() {
  local rp=$1 snapshot=$2
  ocr_oc_get releases -o json | jq -r --arg rp "${rp}" --arg snapshot "${snapshot}" '
    [.items[] | select(.spec.releasePlan==$rp and .spec.snapshot==$snapshot)
      | {name:.metadata.name,status:([.status.conditions[]? | select(.type=="Released")][0].status // "Unknown"),
         reason:([.status.conditions[]? | select(.type=="Released")][0].reason // "Unknown"),
         created:(.metadata.creationTimestamp // "")}]
      | sort_by(.created) | .[-1]
      | if . == null then empty else "\(.name)|\(.status)|\(.reason)" end'
}

push_operator_placeholder() {
  local path=$1 message=$2 temp
  temp=$(mktemp -d)
  git clone --depth 1 -b "${RELEASE_BRANCH}" https://github.com/openshift-pipelines/operator.git "${temp}/operator"
  (
    cd "${temp}/operator"
    mkdir -p "$(dirname "${path}")"
    printf 'Forced production rebuild at %s\n' "$(date +"${TZ_FMT}")" >"${path}"
    git config user.name "${GITHUB_USER:-One Click Release Bot}"
    git config user.email "${GITHUB_EMAIL:-one-click-release-bot@redhat.com}"
    git add "${path}"
    git commit -m "${message}"
    git push origin "${RELEASE_BRANCH}"
  )
  rm -rf "${temp}"
}

# --- optional rebuild gates (steps 4.3 and 4.8) -----------------------------

rebuild_choice_file() { printf '%s/.state/prod-%s-rebuild' "${REPORT_BASE}" "$1"; }

optional_rebuild() {
  local kind=$1 placeholder=$2 message=$3 file answer
  file=$(rebuild_choice_file "${kind}")
  if [[ -s "${file}" ]]; then
    printf 'A %s rebuild decision is already recorded: %s\n' "${kind}" "$(<"${file}")" >&2
    printf 'Delete %s only if you deliberately want to decide again.\n' "${file}" >&2
    return 0
  fi
  printf 'Is a production %s rebuild needed? [y/N]: ' "${kind}" >&2
  read -r answer </dev/tty 2>/dev/null || answer=''
  if [[ "${answer}" == [yY] || "${answer}" == [yY][eE][sS] ]]; then
    push_operator_placeholder "${placeholder}" "${message}"
    printf 'pushed\t%s\n' "$(date +"${TZ_FMT}")" >"${file}"
    printf 'Production %s rebuild triggered; wait for the on-push build in Konflux.\n' "${kind}"
  else
    printf 'skipped\t%s\n' "$(date +"${TZ_FMT}")" >"${file}"
    printf 'Skipped the production %s rebuild.\n' "${kind}"
  fi
}

# --- manual merge gates (steps 4.4 and 4.5) ---------------------------------

# Reads a PR reference (number or URL) from the operator in a manual gate,
# verifies it is merged, and records "number|mergeSha|mergedAt".
record_merged_pr() {
  local state_file=$1 label=$2 head_filter=${3:-} input number pr merged_at merge_sha url repo='openshift-pipelines/operator'
  if [[ -n "${head_filter}" ]]; then
    printf 'Recent %s candidates:\n' "${label}" >&2
    gh pr list --repo "${repo}" --head "${head_filter}" --state all --limit 5 \
      --json number,state,mergedAt,url \
      --jq '.[] | "  #\(.number)  \(.state)  \(.mergedAt // "-")  \(.url)"' >&2 || true
  fi
  printf 'Enter the merged %s number or URL (Enter to abort): ' "${label}" >&2
  read -r input </dev/tty 2>/dev/null || input=''
  [[ -n "${input}" ]] || {
    printf 'No PR provided; %s gate not satisfied.\n' "${label}" >&2
    return 2
  }
  if [[ "${input}" =~ ^https://github\.com/([^/]+/[^/]+)/pull/([0-9]+) ]]; then
    repo="${BASH_REMATCH[1]}"
    number="${BASH_REMATCH[2]}"
  elif [[ "${input}" =~ ^#?([0-9]+)$ ]]; then
    number="${BASH_REMATCH[1]}"
  else
    printf 'Unrecognised PR reference: %s\n' "${input}" >&2
    return 2
  fi
  pr=$(gh pr view --repo "${repo}" "${number}" --json state,url,mergedAt,mergeCommit) || return 2
  merged_at=$(jq -r '.mergedAt // empty' <<<"${pr}")
  merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${pr}")
  url=$(jq -r '.url // empty' <<<"${pr}")
  [[ "$(jq -r '.state // empty' <<<"${pr}")" == MERGED && -n "${merged_at}" ]] || {
    printf '%s %s is not merged yet; merge it first, then re-run this step.\n' "${label}" "${url:-#${number}}" >&2
    return 2
  }
  printf '%s|%s|%s|%s\n' "${repo}" "${number}" "${merge_sha}" "${merged_at}" >"${state_file}"
  printf 'Recorded merged %s: %s (merged %s)\n' "${label}" "${url}" "$(ocr_abs_time "${merged_at}")"
}

create_prod_release() {
  local kind=$1 snapshot=${2:-} app rp path existing existing_name existing_status existing_reason
  ensure_release_author || return 2
  app=$(find_app "${kind}")
  [[ -n "${app}" ]] || {
    printf '%s app not found.\n' "${kind}" >&2
    return 2
  }
  [[ -n "${snapshot}" ]] || snapshot=$(ocr_latest_snapshot "${app}")
  [[ -n "${snapshot}" ]] || {
    printf 'No snapshot for %s.\n' "${app}" >&2
    return 2
  }
  rp=$(find_prod_rp "${app}" cdn)
  [[ -n "${rp}" ]] || {
    printf 'No production release plan for %s.\n' "${app}" >&2
    return 2
  }
  # Check for any existing release for this snapshot (exact release plan match)
  existing=$(existing_release_for_snapshot "${rp}" "${snapshot}")
  # Also check for releases with the same snapshot under any prod plan for this kind
  # (catches releases created with a slightly different plan name)
  if [[ -z "${existing}" ]]; then
    existing=$(ocr_oc_get releases -o json 2>/dev/null | jq -r --arg mm "${MM_DASHED}" --arg kind "${kind}" --arg snapshot "${snapshot}" '
      [.items[] | select(.spec.snapshot==$snapshot and (.spec.releasePlan | contains($mm) and contains($kind) and contains("prod")))
        | {name:.metadata.name,status:([.status.conditions[]? | select(.type=="Released")][0].status // "Unknown"),
           reason:([.status.conditions[]? | select(.type=="Released")][0].reason // "Unknown"),
           created:(.metadata.creationTimestamp // "")}]
        | sort_by(.created) | .[-1]
        | if . == null then empty else "\(.name)|\(.status)|\(.reason)" end')
  fi
  if [[ -n "${existing}" ]]; then
    existing_name=${existing%%|*}
    existing_status=${existing#*|}
    existing_status=${existing_status%%|*}
    existing_reason=${existing##*|}
    printf 'Release %s already exists for this snapshot (Released=%s, Reason=%s).\n' "${existing_name}" "${existing_status}" "${existing_reason}" >&2
    [[ "${existing_status}" == True ]] && return 0
    if [[ "${existing_status}" == False ]]; then
      if [[ "${existing_reason}" == Failed ]]; then
        printf 'The latest attempt failed; creating the supported retry Release CR.\n' >&2
      else
        printf 'Release %s is still in progress (Reason=%s); skipping duplicate creation.\n' "${existing_name}" "${existing_reason}" >&2
        return 2
      fi
    else
      return 2
    fi
  fi
  path="${REPORT_BASE}/manifest/prod/release-${VERSION}-${kind}-prod.yaml"
  ocr_write_release_manifest "${path}" "${app}" "${rp}" "${snapshot}"
  ocr_create_release_manifest "${path}" || return 2
}

execute_4_1() {
  printf 'No automatic mutation is defined for stage-release prerequisites. Return to build steps 2.3, 2.7, and 2.8.\n' >&2
  return 2
}

execute_4_2() {
  ocr_require_konflux || return 2
  local snapshot app user_snapshot
  # Read pinned snapshot from stage-vars.env (written by build step 2.10)
  snapshot=''
  if [[ -f "${REPORT_BASE}/stage-vars.env" ]]; then
    snapshot=$(grep -m1 '^STAGE_CORE_SNAPSHOT=' "${REPORT_BASE}/stage-vars.env" | cut -d= -f2-) || snapshot=''
  fi
  # Fall back to .state/stage-core-snapshot
  if [[ -z "${snapshot}" && -f "${REPORT_BASE}/.state/stage-core-snapshot" ]]; then
    snapshot=$(<"${REPORT_BASE}/.state/stage-core-snapshot")
  fi
  # Fall back to latest snapshot
  if [[ -z "${snapshot}" ]]; then
    snapshot=$(ocr_latest_snapshot "$(find_app core)")
  fi
  [[ -n "${snapshot}" ]] || {
    printf 'No succeeded core stage snapshot found.\n' >&2
    return 2
  }
  if [[ -n "${1:-}" ]]; then
    user_snapshot=$1
  else
    printf 'Stored stage core snapshot: %s\n' "${snapshot}" >&2
    printf 'Please enter the stage-core-snapshot to proceed with production release: ' >&2
    read -r user_snapshot </dev/tty
  fi
  [[ "${user_snapshot}" == "${snapshot}" ]] || {
    printf 'Snapshot mismatch: user provided '\''%s'\'' but stored stage core snapshot is '\''%s'\''\n' "${user_snapshot}" "${snapshot}" >&2
    return 2
  }
  [[ "$(successful_snapshot core stage cdn)" == "${snapshot}" ]] || {
    printf 'Pinned core snapshot no longer has a successful stage release.\n' >&2
    return 2
  }
  create_prod_release core "${snapshot}"
}

# 4.3 — optional bundle rebuild (y/n prompt)
execute_4_3() {
  optional_rebuild bundle .konflux/olm-catalog/bundle/.placeholder \
    'One Click Release: rebuild bundle for production'
}

# 4.4 — manual gate: the production CSV PR must be merged by a human
execute_4_4() {
  printf 'The production CSV PR (operator-update-images, environment=production) must be\n'
  printf 'reviewed and merged manually in openshift-pipelines/operator.\n\n'
  record_merged_pr "${REPORT_BASE}/.state/production-csv-pr-record" 'production CSV PR' \
    "actions/update/operator-update-images-${RELEASE_BRANCH}" || return 2
  # Keep the legacy state files other steps read.
  local repo number merge_sha merged_at
  IFS='|' read -r repo number merge_sha merged_at <"${REPORT_BASE}/.state/production-csv-pr-record"
  printf '%s\n' "${number}" >"${REPORT_BASE}/.state/production-csv-pr"
  printf '%s\n' "${merge_sha}" >"${REPORT_BASE}/.state/production-csv-merge-sha"
}

# 4.5 — manual gate: the bundle-on-push PR must be merged by a human
execute_4_5() {
  printf 'The bundle-on-push PR produced after the production CSV merge must be reviewed\n'
  printf 'and merged manually before the production bundle snapshot can be trusted.\n\n'
  record_merged_pr "${REPORT_BASE}/.state/bundle-on-push-pr-record" 'bundle-on-push PR' || return 2
}

dispatch_or_resume() {
  local key=$1 workflow=$2 environment=$3 branch=$4 pending before dispatched ids run count id created i
  shift 4
  if ocr_workflow_provenance_matches "${key}" "${workflow}" "${environment}" "${branch}"; then return 0; fi
  pending="${REPORT_BASE}/.state/workflow-${key}.pending"
  if [[ ! -f "${pending}" ]]; then
    before=$(gh run list --repo openshift-pipelines/operator --workflow="${workflow}" --limit 30 --json databaseId) || return 2
    ids=$(jq -r 'map(.databaseId|tostring)|join(",")' <<<"${before}")
    dispatched=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    {
      printf 'BASELINE_IDS=%q\n' "${ids}"
      printf 'DISPATCHED_AT=%q\n' "${dispatched}"
    } >"${pending}"
    if ! gh workflow run "${workflow}" --repo openshift-pipelines/operator "$@"; then
      printf 'Workflow dispatch returned an error; retaining the pre-dispatch baseline so retry can recover without redispatching.\n' >&2
      return 2
    fi
  fi
  BASELINE_IDS='' DISPATCHED_AT=''
  # shellcheck disable=SC1090
  source "${pending}"
  for i in {1..10}; do
    run=$(gh run list --repo openshift-pipelines/operator --workflow="${workflow}" --limit 30 \
      --json databaseId,event,headBranch,createdAt,url) || return 2
    run=$(jq --arg baseline ",${BASELINE_IDS}," --arg branch "${branch}" --arg at "${DISPATCHED_AT}" '
      [.[] | select(.event=="workflow_dispatch" and .headBranch==$branch and .createdAt >= $at)
       | select(($baseline|contains(","+(.databaseId|tostring)+","))|not)]' <<<"${run}")
    count=$(jq length <<<"${run}")
    if ((count == 1)); then break; fi
    if ((count > 1)); then
      printf 'Multiple new %s runs make dispatch provenance ambiguous; refusing to guess.\n' "${workflow}" >&2
      return 2
    fi
    sleep 1
  done
  ((count == 1)) || {
    printf 'No unambiguous %s run is visible after the retained dispatch baseline; retry will not redispatch. If GitHub confirms the request was rejected and no post-baseline run exists, remove %s only after explicit approval.\n' "${workflow}" "${pending}" >&2
    return 2
  }
  id=$(jq -r '.[0].databaseId' <<<"${run}")
  created=$(jq -r '.[0].createdAt' <<<"${run}")
  ocr_record_workflow_run "${key}" "${workflow}" "${environment}" "${branch}" "${id}" "${created}"
  rm -f "${pending}"
  ocr_load_workflow_run "${key}"
}

pr_ready() {
  local data
  data=$(gh pr view "$1" --json mergeable,mergeStateStatus,statusCheckRollup)
  jq -e '.mergeable!="CONFLICTING" and .mergeStateStatus!="DIRTY" and
    ([.statusCheckRollup[]? | select((.status//"")!="COMPLETED")] | length)==0 and
    ([.statusCheckRollup[]? | select((.conclusion//"")!="" and ((.conclusion|IN("SUCCESS","NEUTRAL","SKIPPED"))|not))] | length)==0' \
    <<<"${data}" >/dev/null
}

# 4.6 — provide the production bundle snapshot (mandatory)
execute_4_6() {
  ocr_require_konflux || return 2
  local bundle_snapshot bundle_app
  bundle_app=$(find_app bundle)
  printf 'Enter the production bundle snapshot name to verify against the core snapshot:\n'
  printf '(e.g. openshift-pipelines-bundle-%s-YYYYMMDD-HHMMSS-000)\n' "${MM_DASHED}"
  printf 'Latest bundle snapshot in Konflux: %s\n' "$(ocr_latest_snapshot "${bundle_app}" || printf 'unknown')"
  read -r bundle_snapshot </dev/tty 2>/dev/null || bundle_snapshot=''
  [[ -n "${bundle_snapshot}" ]] || {
    printf 'A production bundle snapshot is required for this step.\n' >&2
    return 2
  }
  ocr_oc_get snapshot "${bundle_snapshot}" -o jsonpath='{.metadata.name}' >/dev/null 2>&1 || {
    printf 'Snapshot %s not found in Konflux.\n' "${bundle_snapshot}" >&2
    return 2
  }
  printf '%s\n' "${bundle_snapshot}" >"${REPORT_BASE}/.state/user-prod-bundle-snapshot"
  printf '%s\n' "${bundle_snapshot}" >"${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot"
  printf 'Production bundle snapshot pinned: %s\n' "${bundle_snapshot}"
  printf 'Re-run verify for step 4.6 to confirm the bundle/core image comparison.\n'
}

# 4.7 — bundle production release
execute_4_7() {
  ocr_require_konflux || return 2
  local core bundle_snapshot bundle_app
  core=$(successful_snapshot core prod cdn)
  [[ -n "${core}" ]] || {
    printf 'Core production release has not succeeded.\n' >&2
    return 2
  }
  bundle_app=$(find_app bundle)
  # Use the pinned production bundle snapshot (from step 4.6)
  if [[ -f "${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot" ]]; then
    bundle_snapshot=$(<"${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot")
  elif [[ -f "${REPORT_BASE}/.state/user-prod-bundle-snapshot" ]]; then
    bundle_snapshot=$(<"${REPORT_BASE}/.state/user-prod-bundle-snapshot")
  else
    printf 'No production bundle snapshot pinned; run step 4.6 first.\n' >&2
    return 2
  fi
  create_prod_release bundle "${bundle_snapshot}"
}

# 4.8 — optional index rebuild (y/n prompt)
execute_4_8() {
  optional_rebuild index .konflux/olm-catalog/index/.placeholder \
    'One Click Release: rebuild index images for production'
}

wait_in_progress() {
  local id ids
  ids=$(gh run list --repo openshift-pipelines/operator --workflow=render-olm-catalog.yaml --limit 5 \
    --json databaseId,status --jq '.[] | select(.status=="in_progress" or .status=="queued") | .databaseId') || return 2
  while IFS= read -r id; do [[ -n "${id}" ]] && gh run watch --repo openshift-pipelines/operator "${id}"; done <<<"${ids}"
}

index_snapshots_current() {
  # Returns 0 when every selected index app has a production snapshot that is a
  # descendant of ${1} (merge sha) and newer than ${2} (merge timestamp).
  local merge_sha=$1 merged_at=$2 apps app snapshot rev snapshot_created ancestry release_stage stale=false found=0
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  while IFS= read -r app; do
    ocr_index_app_selected "${app}" || continue
    snapshot=$(ocr_latest_snapshot "${app}")
    [[ -n "${snapshot}" ]] || {
      stale=true
      continue
    }
    ((found += 1))
    rev=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components[0].source.git.revision}')
    snapshot_created=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.metadata.creationTimestamp}')
    ancestry=$(gh api "repos/openshift-pipelines/operator/compare/${merge_sha}...${rev}" --jq '.status' 2>/dev/null) || ancestry=unknown
    if ocr_operator_release_stage_at "${rev}"; then release_stage=production; else release_stage=unknown; fi
    [[ ("${ancestry}" == ahead || "${ancestry}" == identical) && "${release_stage}" == production && "${snapshot_created}" > "${merged_at}" ]] || stale=true
  done < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("index") and contains($mm)) | .metadata.name' <<<"${apps}")
  ((found > 0)) && [[ "${stale}" == false ]]
}

index_stale_message() {
  printf 'Index snapshots have not caught up with the merged production catalog yet.\n' >&2
  if [[ -s "$(rebuild_choice_file index)" ]]; then
    printf 'Index rebuild decision on record: %s\n' "$(<"$(rebuild_choice_file index)")" >&2
    printf 'Wait for the on-push index builds to finish in Konflux, then re-run this step.\n' >&2
  else
    printf 'If the on-push index builds are not coming, run step 4.8 to trigger an index rebuild.\n' >&2
  fi
}

# 4.9 — production OLM catalog render + index snapshots
execute_4_9() {
  ocr_require_konflux || return 2
  local run status conclusion
  local state_file number recorded_head recorded_commit_at pr url diff pr_state head_oid merged_at merge_sha commit apps idx_app idx_snap idx_created user_confirm
  state_file="${REPORT_BASE}/.state/production-catalog-pr"

  # If an index rebuild was already pushed at step 4.8 and the catalog PR is
  # merged, skip the render/PR workflow and just wait for index snapshots.
  if [[ -s "$(rebuild_choice_file index)" ]] && grep -q '^pushed' "$(rebuild_choice_file index)" && [[ -s "${state_file}" ]]; then
    IFS='|' read -r number recorded_head recorded_commit_at <"${state_file}"
    pr=$(gh pr view --repo openshift-pipelines/operator "${number}" \
      --json state,mergedAt,mergeCommit) || return 2
    merged_at=$(jq -r '.mergedAt // empty' <<<"${pr}")
    merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${pr}")
    if [[ -n "${merged_at}" && -n "${merge_sha}" ]]; then
      index_snapshots_current "${merge_sha}" "${merged_at}" && return 0
      index_stale_message
      return 2
    fi
  fi

  if ! ocr_workflow_provenance_matches production-render render-olm-catalog.yaml production "${RELEASE_BRANCH}"; then
    rm -f "${state_file}"
  fi
  wait_in_progress || return 2
  dispatch_or_resume production-render render-olm-catalog.yaml production "${RELEASE_BRANCH}" \
    --ref "${RELEASE_BRANCH}" -f "branch=${RELEASE_BRANCH}" -f environment=production || return 2
  run=$(gh run view --repo openshift-pipelines/operator "${RUN_ID}" --json status,conclusion) || return 2
  status=$(jq -r '.status' <<<"${run}")
  conclusion=$(jq -r '.conclusion // ""' <<<"${run}")
  if [[ "${status}" != completed ]]; then
    gh run watch --repo openshift-pipelines/operator "${RUN_ID}" || return 2
    run=$(gh run view --repo openshift-pipelines/operator "${RUN_ID}" --json status,conclusion) || return 2
    conclusion=$(jq -r '.conclusion // ""' <<<"${run}")
  fi
  if ! ocr_workflow_succeeded "${conclusion}"; then
    rm -f "$(ocr_workflow_state_file production-render)"
    rm -f "${state_file}"
    printf 'Production render workflow did not succeed (conclusion=%s); provenance cleared for an explicit retry.\n' "${conclusion:-missing}" >&2
    return 2
  fi
  if [[ -s "${state_file}" ]]; then
    IFS='|' read -r number recorded_head recorded_commit_at <"${state_file}"
  else
    pr=$(gh pr list --repo openshift-pipelines/operator \
      --head "actions/update/operator-update-catalog-${RELEASE_BRANCH}" --state all --limit 5 \
      --json number,url,state,headRefOid,updatedAt) || return 2
    pr=$(jq 'sort_by(.updatedAt) | last // empty' <<<"${pr}")
    number=$(jq -r '.number // empty' <<<"${pr}")
    recorded_head=$(jq -r '.headRefOid // empty' <<<"${pr}")
    if [[ -z "${number}" || -z "${recorded_head}" ]]; then
      # Render workflow succeeded but produced no catalog PR (no changes needed).
      # The catalog was likely already rendered by a prior step.
      printf '\nRender workflow completed with no changes (no catalog PR created).\n' >&2
      printf 'This typically means the catalog was already rendered by a prior merge.\n\n' >&2
      printf 'Current latest push index snapshots:\n' >&2
      apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
      while IFS= read -r idx_app; do
        ocr_index_app_selected "${idx_app}" || continue
        idx_snap=$(ocr_latest_snapshot "${idx_app}")
        if [[ -n "${idx_snap}" ]]; then
          idx_created=$(ocr_oc_get snapshot "${idx_snap}" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
          printf '  %s  →  %s  (%s)\n' "${idx_app}" "${idx_snap}" "$(ocr_abs_time "${idx_created}")" >&2
        else
          printf '  %s  →  (no push snapshot found)\n' "${idx_app}" >&2
        fi
      done < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort)
      printf '\nAre the on-push index builds ready? Type "yes" to proceed to snapshot check: ' >&2
      read -r user_confirm </dev/tty 2>/dev/null || user_confirm=''
      if [[ "${user_confirm}" != "yes" ]]; then
        printf 'Aborting; re-run when index builds are complete.\n' >&2
        return 2
      fi
      # Use the production CSV merge SHA as the reference point for snapshot checks
      merge_sha=''
      if [[ -f "${REPORT_BASE}/.state/production-csv-merge-sha" ]]; then
        merge_sha=$(<"${REPORT_BASE}/.state/production-csv-merge-sha")
        merged_at=$(gh api "repos/openshift-pipelines/operator/commits/${merge_sha}" --jq '.commit.committer.date' 2>/dev/null) || merged_at=''
      fi
      [[ -n "${merge_sha}" && -n "${merged_at:-}" ]] || {
        printf 'Cannot determine production CSV merge provenance for snapshot validation.\n' >&2
        return 2
      }
      index_snapshots_current "${merge_sha}" "${merged_at}" && return 0
      index_stale_message
      return 2
    fi
    commit=$(gh api "repos/openshift-pipelines/operator/commits/${recorded_head}" 2>/dev/null) || return 2
    recorded_commit_at=$(jq -r '.commit.committer.date // empty' <<<"${commit}")
    jq -e '.author.login=="openshift-pipelines-bot" or .author.login=="github-actions[bot]" or .author.login=="red-hat-konflux[bot]"' <<<"${commit}" >/dev/null || return 2
    [[ "${number}" =~ ^[0-9]+$ && "${recorded_head}" =~ ^[0-9a-f]{40}$ && ("${recorded_commit_at}" == "${CREATED_AT}" || "${recorded_commit_at}" > "${CREATED_AT}") ]] || {
      printf 'Production catalog PR was not found after the recorded workflow run.\n' >&2
      return 2
    }
    printf '%s|%s|%s\n' "${number}" "${recorded_head}" "${recorded_commit_at}" >"${state_file}"
  fi
  pr=$(gh pr view --repo openshift-pipelines/operator "${number}" \
    --json state,url,headRefOid,mergedAt,mergeCommit) || return 2
  url=$(jq -r '.url // empty' <<<"${pr}")
  pr_state=$(jq -r '.state // empty' <<<"${pr}")
  head_oid=$(jq -r '.headRefOid // empty' <<<"${pr}")
  [[ "${head_oid}" == "${recorded_head}" ]] || {
    printf 'Production catalog PR head changed after provenance was recorded; refusing to guess.\n' >&2
    return 2
  }
  commit=$(gh api "repos/openshift-pipelines/operator/commits/${recorded_head}" 2>/dev/null) || return 2
  jq -e --arg date "${recorded_commit_at}" '(.author.login=="openshift-pipelines-bot" or .author.login=="github-actions[bot]" or .author.login=="red-hat-konflux[bot]") and .commit.committer.date==$date' <<<"${commit}" >/dev/null || {
    printf 'Recorded catalog head lacks matching post-run bot provenance.\n' >&2
    return 2
  }
  diff=$(gh pr diff --repo openshift-pipelines/operator "${number}") || return 2
  ocr_diff_has_only_production_images "${diff}" || {
    printf 'Catalog PR lacks exact production-registry evidence or contains another registry.\n' >&2
    return 2
  }
  if [[ "${pr_state}" != MERGED ]]; then
    [[ "${pr_state}" == OPEN ]] || {
      printf 'Recorded production catalog PR is neither open nor merged.\n' >&2
      return 2
    }
    pr_ready "${url}" || {
      printf 'Production catalog PR is not green and mergeable.\n' >&2
      return 2
    }
    gh pr edit "${url}" --add-label lgtm,approved,one-click-release
    gh pr review --approve "${url}"
    gh pr merge "${url}" -d -r --auto
    printf 'Production catalog PR merge requested; re-run after it merges and index snapshots propagate.\n' >&2
    return 2
  fi
  merged_at=$(jq -r '.mergedAt // empty' <<<"${pr}")
  merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${pr}")
  [[ -n "${merged_at}" && "${merged_at}" > "${CREATED_AT}" && "${merge_sha}" =~ ^[0-9a-f]{40}$ ]] || {
    printf 'Merged catalog PR does not follow the recorded production workflow.\n' >&2
    return 2
  }
  index_snapshots_current "${merge_sha}" "${merged_at}" && return 0
  index_stale_message
  return 2
}

create_index_prod_release() {
  local app=$1 snapshot rp ocp path existing existing_name existing_status existing_reason
  if [[ -f "${REPORT_BASE}/.state/prod-4.9-${app}-snapshot" ]]; then
    snapshot=$(<"${REPORT_BASE}/.state/prod-4.9-${app}-snapshot")
  else
    snapshot=$(ocr_latest_snapshot "${app}")
  fi
  [[ -n "${snapshot}" ]] || { printf 'No snapshot for %s; skipping.\n' "${app}"; return 0; }
  rp=$(find_prod_rp "${app}")
  [[ -n "${rp}" ]] || {
    printf 'No production release plan for %s.\n' "${app}" >&2
    return 2
  }
  existing=$(existing_release_for_snapshot "${rp}" "${snapshot}")
  if [[ -n "${existing}" ]]; then
    existing_name=${existing%%|*}
    existing_status=${existing#*|}
    existing_status=${existing_status%%|*}
    existing_reason=${existing##*|}
    printf 'Release %s already exists for %s (Released=%s, Reason=%s).\n' "${existing_name}" "${app}" "${existing_status}" "${existing_reason}"
    if [[ "${existing_status}" == True ]]; then return 0; fi
    if [[ "${existing_status}" == False ]]; then
      if [[ "${existing_reason}" == Failed ]]; then
        printf 'The latest attempt for %s failed; creating a retry Release CR.\n' "${app}" >&2
      else
        printf 'Release %s for %s is still in progress (Reason=%s); skipping.\n' "${existing_name}" "${app}" "${existing_reason}"
        return 0
      fi
    else
      printf 'Existing release %s is in an unknown state; refusing a duplicate.\n' "${existing_name}" >&2
      return 2
    fi
  fi
  ocp=${app#openshift-pipelines-index-}
  ocp=${ocp%-"${MM_DASHED}"}
  ocp=${ocp/-/.}
  path="${REPORT_BASE}/manifest/prod/release-${VERSION}-index-${ocp}-prod.yaml"
  ocr_write_release_manifest "${path}" "${app}" "${rp}" "${snapshot}"
  ocr_create_release_manifest "${path}" || return 2
}

# 4.10 — index production releases
execute_4_10() {
  ocr_require_konflux || return 2
  local bundle apps app pids=() apps_list=()
  bundle=$(successful_snapshot bundle prod)
  [[ -n "${bundle}" ]] || {
    printf 'Bundle production release has not succeeded.\n' >&2
    return 2
  }
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  local index_apps
  mapfile -t index_apps < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort)
  ((${#index_apps[@]} > 0)) || {
    printf 'No index applications found.\n' >&2
    return 2
  }
  printf '\nIndex snapshots to be released:\n' >&2
  local snap_display selected
  for app in "${index_apps[@]}"; do
    [[ -n "${app}" ]] || continue
    if [[ -f "${REPORT_BASE}/.state/prod-4.9-${app}-snapshot" ]]; then
      snap_display=$(<"${REPORT_BASE}/.state/prod-4.9-${app}-snapshot")
    else
      snap_display=$(ocr_latest_snapshot "${app}")
    fi
    printf '  %s  →  %s\n' "${app}" "${snap_display:-MISSING}" >&2
  done
  printf '\n' >&2
  selected=$(ocr_prompt_index_ocp_selection "${index_apps[@]}") || return 2
  mapfile -t index_apps <<<"${selected}"
  ensure_release_author || return 2
  for app in "${index_apps[@]}"; do
    [[ -n "${app}" ]] || continue
    apps_list+=("${app}")
    create_index_prod_release "${app}" &
    pids+=($!)
  done
  local i failed=0
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      printf 'Index production release done for %s.\n' "${apps_list[$i]}"
    else
      printf 'Index production release failed for %s.\n' "${apps_list[$i]}" >&2
      failed=1
    fi
  done
  ((failed == 0)) || return 2
}

# 4.11 — CDN production release
execute_4_11() {
  ocr_require_konflux || return 2
  ensure_release_author || return 2
  local snapshot path rp app release_name existing existing_name existing_status existing_reason
  snapshot=$(successful_snapshot core prod cdn)
  [[ -n "${snapshot}" ]] || {
    printf 'No succeeded core production snapshot found.\n' >&2
    return 2
  }
  app="openshift-pipelines-core-${MM_DASHED}"
  rp="openshift-pipelines-${MM_DASHED}-core-cdn-prod-rp"
  existing=$(existing_release_for_snapshot "${rp}" "${snapshot}")
  if [[ -n "${existing}" ]]; then
    existing_name=${existing%%|*}
    existing_status=${existing#*|}
    existing_status=${existing_status%%|*}
    existing_reason=${existing##*|}
    printf 'CDN release %s already exists for this snapshot (Released=%s, Reason=%s).\n' "${existing_name}" "${existing_status}" "${existing_reason}" >&2
    [[ "${existing_status}" == True ]] && return 0
    if [[ "${existing_status}" == False ]]; then
      if [[ "${existing_reason}" == Failed ]]; then
        printf 'The latest CDN attempt failed; creating a retry Release CR.\n' >&2
      else
        printf 'Release %s is still in progress (Reason=%s); skipping duplicate creation.\n' "${existing_name}" "${existing_reason}" >&2
        return 2
      fi
    else
      return 2
    fi
  fi
  path="${REPORT_BASE}/manifest/prod/release-${VERSION}-cdn-prod.yaml"
  {
    printf 'apiVersion: appstudio.redhat.com/v1alpha1\nkind: Release\nmetadata:\n'
    printf '  labels:\n    appstudio.openshift.io/application: %s\n' "${app}"
    printf '    release.appstudio.openshift.io/author: %s\n' "${RELEASE_AUTHOR}"
    printf '  generateName: %s-release-\n  namespace: %s\n' "${rp}" "${KONFLUX_NS}"
    printf 'spec:\n  data:\n  gracePeriodDays: 10\n  releasePlan: %s\n  snapshot: %s\n' "${rp}" "${snapshot}"
  } >"${path}"
  release_name=$(ocr_oc_create -f "${path}" -o jsonpath='{.metadata.name}')
  printf 'Created release: %s\n' "${release_name}"
  ocr_oc_wait_release "${release_name}" >/dev/null
  ocr_release_condition "${release_name}"
  printf '\nAfter success, update the product version YAML via GitLab MR to set invisible: false.\n'
}

# 4.12 — verify image published
execute_4_12() {
  printf 'Image publication to registry.redhat.io is handled by the CDN pipeline after step 4.11.\n'
  printf 'Re-verify once the CDN release completes (typically 10–30 minutes after CDN release succeeds).\n'
  return 2
}

release_tag_repos_tsv() {
  local snapshot=$1 components
  components=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components}' 2>/dev/null) || return 1
  python3 -c '
import json, sys
repos = {}
for c in json.load(sys.stdin):
    src = c.get("source", {}).get("git", {})
    url = src.get("url", "").removesuffix(".git")
    repo = url.replace("https://github.com/", "")
    rev = src.get("revision", "")
    if not repo or not rev:
        continue
    repos.setdefault(repo, rev)
for repo, rev in sorted(repos.items()):
    print(f"{repo}\t{rev}")
' <<<"${components}"
}

# 4.13 — list repos for release tag (verify-only)
execute_4_13() {
  printf 'Step 4.13 is verify-only. Run verify to list repos for tagging.\n' >&2
  return 2
}

# Push a lightweight tag via SSH (shallow fetch of the exact revision).
# Preferred over `gh api .../git/refs`: org token policies make the REST ref
# creation return 404 even for admins, while SSH push works.
ocr_push_tag_ssh() {
  local repo=$1 rev=$2 tag=$3 workdir
  workdir=$(mktemp -d) || return 1
  (
    git init -q "${workdir}" &&
      cd "${workdir}" &&
      git remote add origin "git@github.com:${repo}.git" &&
      git fetch -q --depth 1 origin "${rev}" &&
      git tag "${tag}" FETCH_HEAD &&
      git push -q origin "${tag}"
  )
  local rc=$?
  rm -rf "${workdir}"
  return "${rc}"
}

# 4.14 — push release tags
execute_4_14() {
  local state_file="${REPORT_BASE}/.state/release-tag-repos.tsv"
  [[ -s "${state_file}" ]] || {
    printf 'No confirmed repo list found. Run verify for step 4.13 first.\n' >&2
    return 2
  }
  local repo rev tag_exists failed=0 total=0 tagged=0
  while IFS=$'\t' read -r repo rev tag_exists; do
    [[ -n "${repo}" ]] || continue
    ((total += 1))
    if [[ "${tag_exists}" == "yes" ]]; then
      printf 'Tag %s already exists on %s; skipping.\n' "${RELEASE_TAG}" "${repo}"
      ((tagged += 1))
      continue
    fi
    printf 'Pushing tag %s to %s at %s...\n' "${RELEASE_TAG}" "${repo}" "${rev:0:12}"
    if ocr_push_tag_ssh "${repo}" "${rev}" "${RELEASE_TAG}" ||
      gh api "repos/${repo}/git/refs" -f "ref=refs/tags/${RELEASE_TAG}" -f "sha=${rev}" --silent; then
      printf 'Tagged %s\n' "${repo}"
      ((tagged += 1))
    else
      printf 'Failed to tag %s\n' "${repo}" >&2
      ((failed += 1))
    fi
  done <"${state_file}"
  printf '%d/%d repos tagged.\n' "${tagged}" "${total}"
  ((failed == 0)) || return 2
}

ocr_execute_step() {
  case "$1" in
    4.1) execute_4_1 ;; 4.2) execute_4_2 ;; 4.3) execute_4_3 ;; 4.4) execute_4_4 ;;
    4.5) execute_4_5 ;; 4.6) execute_4_6 ;; 4.7) execute_4_7 ;; 4.8) execute_4_8 ;;
    4.9) execute_4_9 ;; 4.10) execute_4_10 ;; 4.11) execute_4_11 ;; 4.12) execute_4_12 ;;
    4.13) execute_4_13 ;; 4.14) execute_4_14 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ocr_execute_stage "${1:-}" "${2:-}"
fi
