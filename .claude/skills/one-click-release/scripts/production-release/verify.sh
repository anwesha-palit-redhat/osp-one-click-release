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
STAGE_REPORT_TITLE='Production Release Stage Report'
STAGE_REPORT_DIR=release
STAGE_STEPS=(4.1 4.2 4.3 4.4 4.5 4.6 4.7 4.8 4.9 4.10 4.11 4.12 4.13 4.14)

ocr_step_title() {
  case "$1" in
    4.1) printf '%s' 'Verify stage releases' ;;
    4.2) printf '%s' 'Core production release' ;;
    4.3) printf '%s' 'Optional bundle rebuild' ;;
    4.4) printf '%s' 'Confirm production CSV PR merged' ;;
    4.5) printf '%s' 'Confirm bundle-on-push PR merged' ;;
    4.6) printf '%s' 'Provide production bundle snapshot' ;;
    4.7) printf '%s' 'Bundle production release' ;;
    4.8) printf '%s' 'Optional index rebuild' ;;
    4.9) printf '%s' 'OLM catalog render + index snapshots' ;;
    4.10) printf '%s' 'Index production releases' ;;
    4.11) printf '%s' 'CDN production release' ;;
    4.12) printf '%s' 'Verify image published' ;;
    4.13) printf '%s' 'List repos for release tag' ;;
    4.14) printf '%s' 'Push release tags' ;;
  esac
}

releases_json() { ocr_oc_get releases -o json 2>/dev/null; }

rebuild_choice_file() { printf '%s/.state/prod-%s-rebuild' "${REPORT_BASE}" "$1"; }

# Resolves the pinned stage core snapshot (stage-vars.env, then per-app state).
resolve_core_snapshot() {
  local snapshot='' core_app
  if [[ -f "${REPORT_BASE}/stage-vars.env" ]]; then
    snapshot=$(grep -m1 '^STAGE_CORE_SNAPSHOT=' "${REPORT_BASE}/stage-vars.env" | cut -d= -f2-) || snapshot=''
  fi
  if [[ -z "${snapshot}" ]]; then
    core_app=$(ocr_oc_get applications.appstudio.redhat.com -o json 2>/dev/null | jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("core") and contains($mm)) | .metadata.name' | head -1)
    if [[ -n "${core_app}" && -f "${REPORT_BASE}/.state/stage-${core_app}-snapshot" ]]; then
      snapshot=$(<"${REPORT_BASE}/.state/stage-${core_app}-snapshot")
    fi
  fi
  [[ -n "${snapshot}" ]] || return 1
  printf '%s\n' "${snapshot}"
}

verify_4_1() {
  ocr_require_konflux || return $?
  local data apps core_app bundle_app app snapshot rp status total=0 succeeded=0
  data=$(releases_json) || return "${OCR_RC_BLOCKED}"
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json) || return "${OCR_RC_BLOCKED}"
  core_app=$(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("core") and contains($mm)) | .metadata.name' <<<"${apps}" | head -1)
  bundle_app=$(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("bundle") and contains($mm)) | .metadata.name' <<<"${apps}" | head -1)
  : >"${REPORT_BASE}/.state/stage-release-prerequisites.tsv"
  while IFS= read -r app; do
    [[ -n "${app}" ]] || continue
    if [[ "${app}" != "${core_app}" && "${app}" != "${bundle_app}" ]]; then
      ocr_index_app_selected "${app}" || continue
    fi
    ((total += 1))
    # Prefer STAGE_CORE_SNAPSHOT from stage-vars.env for the core app so
    # stray snapshots that overwrite the per-app state file cannot break it.
    snapshot=''
    if [[ "${app}" == "${core_app}" && -f "${REPORT_BASE}/stage-vars.env" ]]; then
      snapshot=$(grep -m1 '^STAGE_CORE_SNAPSHOT=' "${REPORT_BASE}/stage-vars.env" | cut -d= -f2-) || snapshot=''
    fi
    if [[ -z "${snapshot}" && -f "${REPORT_BASE}/.state/stage-${app}-snapshot" ]]; then
      snapshot=$(<"${REPORT_BASE}/.state/stage-${app}-snapshot")
    fi
    if [[ -z "${snapshot}" ]]; then
      snapshot=$(ocr_latest_snapshot "${app}")
    fi
    rp=$(jq -r --arg app "${app}" --arg snap "${snapshot}" '
      [.items[] | select(.metadata.labels["appstudio.openshift.io/application"]==$app or (.spec.releasePlan|contains($app|sub("^openshift-pipelines-"; ""))))
       | select(.spec.snapshot==$snap and (.spec.releasePlan|contains("stage")) and ((.spec.releasePlan|contains("cdn"))|not))
       | select(any(.status.conditions[]?; .type=="Released" and .status=="True"))
       | .spec.releasePlan] | sort | last // empty' <<<"${data}")
    status=missing
    if [[ -n "${snapshot}" && -n "${rp}" ]]; then
      status=True
      ((succeeded += 1))
    fi
    printf '%s\t%s\t%s\t%s\n' "${app}" "${rp}" "${snapshot}" "${status}" >>"${REPORT_BASE}/.state/stage-release-prerequisites.tsv"
  done < <(
    printf '%s\n%s\n' "${core_app}" "${bundle_app}"
    jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort
  )
  STEP_DETAILS="${succeeded}/${total} current core, bundle, and index snapshots have successful stage releases"
  ((total >= 3 && succeeded == total)) || return "${OCR_RC_BLOCKED}"
}

verify_release() {
  local kind=$1 exclude=${2:-} expected_snapshot=${3:-} data count name
  data=$(releases_json) || return "${OCR_RC_BLOCKED}"
  count=$(jq --arg mm "${MM_DASHED}" --arg kind "${kind}" --arg exclude "${exclude}" --arg snapshot "${expected_snapshot}" '
    [.items[] | select(.spec.releasePlan | contains($mm) and contains($kind) and contains("prod"))
      | select($exclude=="" or (.spec.releasePlan | contains($exclude) | not))
      | select($snapshot=="" or .spec.snapshot==$snapshot)
      | select(any(.status.conditions[]?; .type=="Released" and .status=="True"))] | length' <<<"${data}")
  name=$(jq -er --arg mm "${MM_DASHED}" --arg kind "${kind}" --arg exclude "${exclude}" --arg snapshot "${expected_snapshot}" '
    [.items[] | select(.spec.releasePlan | contains($mm) and contains($kind) and contains("prod"))
      | select($exclude=="" or (.spec.releasePlan | contains($exclude) | not))
      | select($snapshot=="" or .spec.snapshot==$snapshot)]
      | sort_by(.metadata.creationTimestamp // "") | .[-1].metadata.name // ""' <<<"${data}") || {
    STEP_DETAILS="unable to select exact ${kind} production release evidence"
    return "${OCR_RC_BLOCKED}"
  }
  STEP_DETAILS="${kind} production release: ${name:-not found}; expected snapshot=${expected_snapshot:-any}; succeeded=${count}"
  ((count > 0)) || return "${OCR_RC_BLOCKED}"
}

verify_4_2() {
  ocr_require_konflux || return $?
  local stage_snapshot
  stage_snapshot=$(resolve_core_snapshot) || {
    STEP_DETAILS='succeeded core stage snapshot not found'
    return "${OCR_RC_BLOCKED}"
  }
  STEP_DETAILS="stage core snapshot: ${stage_snapshot}"
  verify_release core cdn "${stage_snapshot}"
}

# 4.3 — optional bundle rebuild: DONE once the operator has answered the prompt.
verify_4_3() {
  local file
  file=$(rebuild_choice_file bundle)
  [[ -s "${file}" ]] || {
    STEP_DETAILS='no bundle rebuild decision recorded; run execute 4.3 to answer the rebuild prompt'
    return "${OCR_RC_BLOCKED}"
  }
  local choice at
  IFS=$'\t' read -r choice at <"${file}"
  STEP_DETAILS="bundle rebuild ${choice} at ${at}"
}

# Reads a recorded merged-PR gate file ("repo|number|mergeSha|mergedAt") and
# re-checks live that the PR is still merged. Echoes "number|mergeSha|mergedAt".
check_pr_gate() {
  local state_file=$1 repo number merge_sha merged_at pr live_state
  [[ -s "${state_file}" ]] || return 1
  IFS='|' read -r repo number merge_sha merged_at <"${state_file}"
  [[ "${number}" =~ ^[0-9]+$ ]] || return 1
  pr=$(gh pr view --repo "${repo}" "${number}" --json state,url,mergedAt,mergeCommit 2>/dev/null) || return 2
  live_state=$(jq -r '.state // empty' <<<"${pr}")
  [[ "${live_state}" == MERGED ]] || return 3
  merged_at=$(jq -r '.mergedAt // empty' <<<"${pr}")
  merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${pr}")
  printf '%s|%s|%s|%s|%s\n' "${repo}" "${number}" "${merge_sha}" "${merged_at}" "$(jq -r '.url // empty' <<<"${pr}")"
}

# 4.4 — manual gate: production CSV PR merged.
verify_4_4() {
  local record="${REPORT_BASE}/.state/production-csv-pr-record" gate rc=0
  local repo number merge_sha merged_at url diff prs
  gate=$(check_pr_gate "${record}") || rc=$?
  if ((rc != 0)); then
    # Fall back to auto-detecting a merged CSV PR on the generated head branch.
    prs=$(gh pr list --repo openshift-pipelines/operator \
      --head "actions/update/operator-update-images-${RELEASE_BRANCH}" --state merged --limit 5 \
      --json number,url,mergedAt,mergeCommit 2>/dev/null) || prs='[]'
    prs=$(jq 'sort_by(.mergedAt) | last // empty' <<<"${prs}")
    number=$(jq -r '.number // empty' <<<"${prs}")
    if [[ -z "${number}" ]]; then
      STEP_DETAILS='production CSV PR is not merged; merge it, then run execute 4.4 to record it'
      return "${OCR_RC_BLOCKED}"
    fi
    merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${prs}")
    merged_at=$(jq -r '.mergedAt // empty' <<<"${prs}")
    url=$(jq -r '.url // empty' <<<"${prs}")
    repo=openshift-pipelines/operator
    printf '%s|%s|%s|%s\n' "${repo}" "${number}" "${merge_sha}" "${merged_at}" >"${record}"
  else
    IFS='|' read -r repo number merge_sha merged_at url <<<"${gate}"
  fi
  diff=$(gh pr diff --repo "${repo}" "${number}" 2>"${REPORT_BASE}/.state/gh-error") || {
    ocr_fail_with_error 'unable to inspect production CSV PR diff' "$(<"${REPORT_BASE}/.state/gh-error")"
    return $?
  }
  ocr_diff_has_only_production_images "${diff}" || {
    STEP_DETAILS="merged CSV PR #${number} lacks exact production-registry evidence or contains another registry"
    return "${OCR_RC_BLOCKED}"
  }
  printf '%s\n' "${number}" >"${REPORT_BASE}/.state/production-csv-pr"
  printf '%s\n' "${merge_sha}" >"${REPORT_BASE}/.state/production-csv-merge-sha"
  STEP_DETAILS="production CSV PR #${number} merged $(ocr_abs_time "${merged_at}"); production images only"
  STEP_LINKS="operator [#${number}](${url:-https://github.com/${repo}/pull/${number}})"
}

# 4.5 — manual gate: bundle-on-push PR merged after the CSV PR.
verify_4_5() {
  local record="${REPORT_BASE}/.state/bundle-on-push-pr-record" gate rc=0
  local repo number merge_sha merged_at url csv_merged_at csv_sha
  gate=$(check_pr_gate "${record}") || rc=$?
  case ${rc} in
    0) ;;
    1)
      STEP_DETAILS='bundle-on-push PR not recorded; merge it, then run execute 4.5 to record it'
      return "${OCR_RC_BLOCKED}"
      ;;
    3)
      STEP_DETAILS='recorded bundle-on-push PR is no longer merged'
      return "${OCR_RC_BLOCKED}"
      ;;
    *)
      STEP_DETAILS='unable to verify the recorded bundle-on-push PR'
      return "${OCR_RC_BLOCKED}"
      ;;
  esac
  IFS='|' read -r repo number merge_sha merged_at url <<<"${gate}"
  # It must land after the production CSV merge, otherwise it rebuilt the old CSV.
  if [[ -f "${REPORT_BASE}/.state/production-csv-merge-sha" ]]; then
    csv_sha=$(<"${REPORT_BASE}/.state/production-csv-merge-sha")
    csv_merged_at=$(gh api "repos/openshift-pipelines/operator/commits/${csv_sha}" --jq '.commit.committer.date' 2>/dev/null) || csv_merged_at=''
    if [[ -n "${csv_merged_at}" && ! "${merged_at}" > "${csv_merged_at}" ]]; then
      STEP_DETAILS="bundle-on-push PR #${number} merged before the production CSV PR; a newer bundle build is required"
      return "${OCR_RC_BLOCKED}"
    fi
  fi
  printf '%s\n' "${merge_sha}" >"${REPORT_BASE}/.state/bundle-on-push-merge-sha"
  STEP_DETAILS="bundle-on-push PR #${number} merged $(ocr_abs_time "${merged_at}")"
  STEP_LINKS="[#${number}](${url:-https://github.com/${repo}/pull/${number}})"
}

# 4.6 — production bundle snapshot provided; bundle/core image comparison is mandatory.
verify_4_6() {
  ocr_require_konflux || return $?
  local apps bundle_app core_app snapshot rev head created merge_sha ancestry
  local snap_file="${REPORT_BASE}/.state/user-prod-bundle-snapshot"

  [[ -s "${snap_file}" ]] || {
    STEP_DETAILS='production bundle snapshot not provided — run execute 4.6 to set it'
    return "${OCR_RC_BLOCKED}"
  }
  snapshot=$(<"${snap_file}")
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  bundle_app=$(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name | contains("bundle") and contains($mm)) | .metadata.name' <<<"${apps}" | head -1)
  core_app=$(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name | contains("core") and contains($mm)) | .metadata.name' <<<"${apps}" | head -1)

  ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.metadata.name}' >/dev/null 2>&1 || {
    STEP_DETAILS="provided bundle snapshot ${snapshot} no longer exists in Konflux"
    return "${OCR_RC_BLOCKED}"
  }
  rev=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components[0].source.git.revision}')
  created=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.metadata.creationTimestamp}')
  head=$(git ls-remote https://github.com/openshift-pipelines/operator.git "refs/heads/${RELEASE_BRANCH}" | awk '{print $1}')
  STEP_DETAILS="bundle snapshot ${snapshot} ($(ocr_abs_time "${created}")); revision ${rev:0:12}"

  if [[ -f "${REPORT_BASE}/.state/production-csv-merge-sha" ]]; then merge_sha=$(<"${REPORT_BASE}/.state/production-csv-merge-sha"); else merge_sha=''; fi
  [[ -n "${merge_sha}" ]] || {
    STEP_DETAILS+='; production CSV merge provenance missing (step 4.4)'
    return "${OCR_RC_BLOCKED}"
  }
  ancestry=$(gh api "repos/openshift-pipelines/operator/compare/${merge_sha}...${rev}" --jq '.status' 2>/dev/null) || return "${OCR_RC_BLOCKED}"
  [[ "${ancestry}" == ahead || "${ancestry}" == identical ]] || {
    STEP_DETAILS+='; snapshot predates the production CSV merge'
    return "${OCR_RC_BLOCKED}"
  }
  ocr_operator_revision_is_generated "${rev}" "${head}" || return "${OCR_RC_BLOCKED}"

  # Mandatory core/bundle image comparison — blocks on mismatch or missing core.
  local core_snapshot core_image compare_out
  core_snapshot=$(resolve_core_snapshot) || {
    STEP_DETAILS+='; core snapshot not found — cannot compare bundle against core'
    return "${OCR_RC_BLOCKED}"
  }
  core_image=$(ocr_snapshot_component_image "${core_snapshot}" 2>/dev/null) || core_image=''
  [[ -n "${core_image}" ]] || {
    STEP_DETAILS+="; unable to resolve the core image from ${core_snapshot}"
    return "${OCR_RC_BLOCKED}"
  }
  ocr_verify_fbc_references_core_image "${rev}" "${core_image}" "bundle" || {
    STEP_DETAILS+='; ⚠ bundle FBC does not reference the core image digest'
    return "${OCR_RC_BLOCKED}"
  }
  printf 'Comparing prod bundle snapshot %s against core snapshot %s\n' "${snapshot}" "${core_snapshot}"
  compare_out=$(compare_bundle_core_digests "${snapshot}" "${core_snapshot}" 2>&1) || {
    STEP_DETAILS+="; prod bundle-core digest mismatch; ${compare_out}"
    return "${OCR_RC_BLOCKED}"
  }
  STEP_DETAILS+="; prod bundle-core digests verified (${compare_out})"
  printf '%s\n' "${snapshot}" >"${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot"
}

# 4.7 — bundle production release against the snapshot pinned at 4.6.
verify_4_7() {
  ocr_require_konflux || return $?
  local apps bundle_app snapshot
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  bundle_app=$(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name|contains("bundle") and contains($mm)) | .metadata.name' <<<"${apps}" | head -1)
  if [[ -f "${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot" ]]; then
    snapshot=$(<"${REPORT_BASE}/.state/prod-4.6-${bundle_app}-snapshot")
  elif [[ -s "${REPORT_BASE}/.state/user-prod-bundle-snapshot" ]]; then
    snapshot=$(<"${REPORT_BASE}/.state/user-prod-bundle-snapshot")
  else
    STEP_DETAILS='no production bundle snapshot pinned; complete step 4.6 first'
    return "${OCR_RC_BLOCKED}"
  fi
  verify_release bundle '' "${snapshot}"
}

# 4.8 — optional index rebuild: DONE once the operator has answered the prompt.
verify_4_8() {
  local file
  file=$(rebuild_choice_file index)
  [[ -s "${file}" ]] || {
    STEP_DETAILS='no index rebuild decision recorded; run execute 4.8 to answer the rebuild prompt'
    return "${OCR_RC_BLOCKED}"
  }
  local choice at
  IFS=$'\t' read -r choice at <"${file}"
  STEP_DETAILS="index rebuild ${choice} at ${at}"
}

# 4.9 — production OLM catalog render + index snapshots.
verify_4_9() {
  ocr_require_konflux || return $?
  local run run_url apps app snapshot rev created checked=0 stale=0 old=0 error releases bundle_release_created
  local state_file number recorded_head recorded_commit_at pr pr_url pr_state head_oid merged_at merge_sha diff ancestry release_stage commit
  if ! ocr_workflow_provenance_matches production-render render-olm-catalog.yaml production "${RELEASE_BRANCH}"; then
    # No recorded render dispatch. Look for a recent successful push-event
    # render-olm-catalog run on the release branch, then check whether
    # current index snapshots post-date it.
    local recent_runs='' render_created=''
    recent_runs=$(gh run list --repo openshift-pipelines/operator --workflow=render-olm-catalog.yaml --limit 10 \
      --json databaseId,status,conclusion,createdAt,headBranch,event 2>/dev/null) || recent_runs='[]'
    local today
    today=$(date -u +'%Y-%m-%d')
    render_created=$(jq -r --arg b "${RELEASE_BRANCH}" --arg today "${today}" '
      [.[] | select(.headBranch==$b and .status=="completed" and .conclusion=="success"
        and (.createdAt | startswith($today)))]
      | sort_by(.createdAt) | last | .createdAt // empty' <<<"${recent_runs}")
    if [[ -n "${render_created}" ]]; then
      # Found a successful push render on the release branch — check if
      # all index snapshots are current and post-date that render.
      local skip_checked=0 skip_stale=0
      apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
      while IFS= read -r app; do
        ocr_index_app_selected "${app}" || continue
        snapshot=$(ocr_latest_snapshot "${app}")
        [[ -n "${snapshot}" ]] || continue
        ((skip_checked += 1))
        rev=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components[0].source.git.revision}')
        created=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.metadata.creationTimestamp}')
        if ocr_operator_release_stage_at "${rev}"; then release_stage=production; else release_stage=unknown; fi
        if [[ "${release_stage}" == production && "${created}" > "${render_created}" ]]; then
          printf '%s\n' "${snapshot}" >"${REPORT_BASE}/.state/prod-4.9-${app}-snapshot"
        else
          ((skip_stale += 1))
        fi
      done < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name | contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort)
      if ((skip_checked > 0 && skip_stale == 0)); then
        STEP_DETAILS="no render dispatch recorded but ${skip_checked} index snapshots are current (post-date render at ${render_created})"
        return 0
      fi
    fi
    STEP_DETAILS='no locally recorded production render dispatch; staging or unrelated runs are never accepted'
    return "${OCR_RC_BLOCKED}"
  fi
  run=$(gh run view --repo openshift-pipelines/operator "${RUN_ID}" --json status,conclusion,createdAt,headBranch,url,event 2>"${REPORT_BASE}/.state/gh-error") || {
    error=$(<"${REPORT_BASE}/.state/gh-error")
    ocr_fail_with_error 'unable to verify recorded production render run' "${error}"
    return $?
  }
  jq -e --arg branch "${RELEASE_BRANCH}" --arg created "${CREATED_AT}" '.event=="workflow_dispatch" and .headBranch==$branch and .createdAt==$created and .status=="completed" and .conclusion=="success"' <<<"${run}" >/dev/null || {
    STEP_DETAILS="recorded production render run ${RUN_ID} is not successful"
    return "${OCR_RC_BLOCKED}"
  }
  ocr_workflow_log_has_environment "${RUN_ID}" production || {
    STEP_DETAILS="recorded render run ${RUN_ID} does not contain verifiable environment=production execution evidence"
    return "${OCR_RC_BLOCKED}"
  }
  run_url=$(jq -r '.url' <<<"${run}")
  created=$(jq -r '.createdAt' <<<"${run}")
  releases=$(releases_json) || return "${OCR_RC_BLOCKED}"
  bundle_release_created=$(jq -r --arg mm "${MM_DASHED}" '[.items[] | select(.spec.releasePlan|contains($mm) and contains("bundle") and contains("prod"))
    | select(any(.status.conditions[]?; .type=="Released" and .status=="True")) | .metadata.creationTimestamp] | sort | last // empty' <<<"${releases}")
  [[ -n "${bundle_release_created}" && "${created}" > "${bundle_release_created}" ]] || {
    STEP_DETAILS='production render does not follow the successful bundle production release'
    return "${OCR_RC_BLOCKED}"
  }
  state_file="${REPORT_BASE}/.state/production-catalog-pr"
  [[ -s "${state_file}" ]] || {
    STEP_DETAILS='exact production catalog PR provenance is missing'
    return "${OCR_RC_BLOCKED}"
  }
  IFS='|' read -r number recorded_head recorded_commit_at <"${state_file}"
  [[ "${number}" =~ ^[0-9]+$ && "${recorded_head}" =~ ^[0-9a-f]{40}$ && ("${recorded_commit_at}" == "${created}" || "${recorded_commit_at}" > "${created}") ]] || {
    STEP_DETAILS='recorded production catalog PR provenance is malformed'
    return "${OCR_RC_BLOCKED}"
  }
  pr=$(gh pr view --repo openshift-pipelines/operator "${number}" \
    --json state,url,headRefOid,mergedAt,mergeCommit 2>"${REPORT_BASE}/.state/gh-error") || {
    error=$(<"${REPORT_BASE}/.state/gh-error")
    ocr_fail_with_error 'unable to verify production catalog PR' "${error}"
    return $?
  }
  pr_state=$(jq -r '.state // empty' <<<"${pr}")
  pr_url=$(jq -r '.url // empty' <<<"${pr}")
  head_oid=$(jq -r '.headRefOid // empty' <<<"${pr}")
  merged_at=$(jq -r '.mergedAt // empty' <<<"${pr}")
  merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"${pr}")
  commit=$(gh api "repos/openshift-pipelines/operator/commits/${recorded_head}" 2>"${REPORT_BASE}/.state/gh-error") || {
    error=$(<"${REPORT_BASE}/.state/gh-error")
    ocr_fail_with_error 'unable to verify production catalog head commit' "${error}"
    return $?
  }
  jq -e --arg date "${recorded_commit_at}" '(.author.login=="openshift-pipelines-bot" or .author.login=="github-actions[bot]" or .author.login=="red-hat-konflux[bot]") and .commit.committer.date==$date' <<<"${commit}" >/dev/null || {
    STEP_DETAILS="recorded production catalog head ${recorded_head} lacks matching post-run bot provenance"
    return "${OCR_RC_BLOCKED}"
  }
  [[ "${pr_state}" == MERGED && "${head_oid}" == "${recorded_head}" && "${merged_at}" > "${created}" && "${merge_sha}" =~ ^[0-9a-f]{40}$ ]] || {
    STEP_DETAILS="production catalog PR #${number} is not a provenance-matching merge after run ${RUN_ID}"
    return "${OCR_RC_BLOCKED}"
  }
  diff=$(gh pr diff --repo openshift-pipelines/operator "${number}" 2>"${REPORT_BASE}/.state/gh-error") || {
    error=$(<"${REPORT_BASE}/.state/gh-error")
    ocr_fail_with_error 'unable to inspect production catalog PR diff' "${error}"
    return $?
  }
  ocr_diff_has_only_production_images "${diff}" || {
    STEP_DETAILS="production catalog PR #${number} lacks exact production-registry evidence or contains another registry"
    return "${OCR_RC_BLOCKED}"
  }
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  : >"${REPORT_BASE}/.state/production-index-snapshots.tsv"
  while IFS= read -r app; do
    ocr_index_app_selected "${app}" || continue
    # Index may be rebuilt for production — always use latest to find the post-rebuild snapshot
    snapshot=$(ocr_latest_snapshot "${app}")
    [[ -n "${snapshot}" ]] || continue
    ((checked += 1))
    rev=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components[0].source.git.revision}')
    local snapshot_created
    snapshot_created=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.metadata.creationTimestamp}')
    ancestry=$(gh api "repos/openshift-pipelines/operator/compare/${merge_sha}...${rev}" --jq '.status' 2>/dev/null) || ancestry=unknown
    if ocr_operator_release_stage_at "${rev}"; then release_stage=production; else release_stage=unknown; fi
    [[ "${snapshot_created}" > "${merged_at}" ]] || ((old += 1))
    [[ ("${ancestry}" == ahead || "${ancestry}" == identical) && "${release_stage}" == production ]] || ((stale += 1))
    local snapshot_status="STALE"
    if [[ ("${ancestry}" == ahead || "${ancestry}" == identical) && "${release_stage}" == production && "${snapshot_created}" > "${merged_at}" ]]; then
      snapshot_status="CURRENT"
      # Pin the production index snapshot for use by step 4.10
      printf '%s\n' "${snapshot}" >"${REPORT_BASE}/.state/prod-4.9-${app}-snapshot"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "${app}" "${snapshot}" "${rev}" "${snapshot_created}" "${snapshot_status}" >>"${REPORT_BASE}/.state/production-index-snapshots.tsv"
  done < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name | contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort)
  STEP_DETAILS="production render run ${RUN_ID} succeeded; ${checked} index snapshots checked; ${stale} stale; ${old} pre-render"
  STEP_LINKS="[render-olm-catalog](${run_url}), operator [#${number}](${pr_url})"
  ((checked > 0 && stale == 0 && old == 0)) || return "${OCR_RC_BLOCKED}"
}

# 4.10 — index production releases.
verify_4_10() {
  ocr_require_konflux || return $?
  local apps releases app snapshot total=0 succeeded=0 status
  apps=$(ocr_oc_get applications.appstudio.redhat.com -o json)
  releases=$(releases_json)
  while IFS= read -r app; do
    ocr_index_app_selected "${app}" || continue
    # Use the production-pinned index snapshot (saved by step 4.9)
    if [[ -f "${REPORT_BASE}/.state/prod-4.9-${app}-snapshot" ]]; then
      snapshot=$(<"${REPORT_BASE}/.state/prod-4.9-${app}-snapshot")
    else
      snapshot=$(ocr_latest_snapshot "${app}")
    fi
    [[ -n "${snapshot}" ]] || continue
    ((total += 1))
    status=$(jq -r --arg snap "${snapshot}" 'if any(.items[]; .spec.snapshot==$snap and (.spec.releasePlan|contains("prod")) and
      ((.spec.releasePlan|contains("fbc")) or (.spec.releasePlan|contains("index"))) and
      any(.status.conditions[]?; .type=="Released" and .status=="True")) then "True" else "" end' <<<"${releases}")
    [[ "${status}" == True ]] && ((succeeded += 1))
  done < <(jq -r --arg mm "${MM_DASHED}" '.items[] | select(.metadata.name | contains("index") and contains($mm)) | .metadata.name' <<<"${apps}" | sort)
  STEP_DETAILS="${succeeded}/${total} index production releases succeeded"
  ((total > 0 && succeeded == total)) || return "${OCR_RC_BLOCKED}"
}

# 4.11 — CDN production release.
verify_4_11() {
  ocr_require_konflux || return $?
  local snapshot data
  data=$(releases_json) || return "${OCR_RC_BLOCKED}"
  snapshot=$(ocr_latest_successful_release_snapshot "${data}" core prod cdn)
  [[ -n "${snapshot}" ]] || {
    STEP_DETAILS='succeeded core production snapshot not found'
    return "${OCR_RC_BLOCKED}"
  }
  verify_release cdn '' "${snapshot}"
}

# 4.12 — verify image published.
verify_4_12() {
  local image="registry.redhat.io/openshift-pipelines/pipelines-operator-bundle:v${VERSION}"
  local state_file="${REPORT_BASE}/.state/published-bundle-image.tsv"
  local inspect digest digest_short created

  if command -v skopeo >/dev/null 2>&1; then
    inspect=$(skopeo inspect --no-creds "docker://${image}" 2>/dev/null) || {
      STEP_DETAILS="image not yet available at ${image}"
      return "${OCR_RC_BLOCKED}"
    }
    digest=$(jq -r '.Digest // empty' <<<"${inspect}")
    created=$(jq -r '.Created // empty' <<<"${inspect}")
    digest_short=${digest:0:19}
    STEP_DETAILS="available; digest ${digest_short}; published $(ocr_abs_time "${created}")"
    printf '%s\t%s\t%s\n' "${image}" "${digest}" "${created}" >"${state_file}"
    STEP_LINKS="[${image}](https://catalog.redhat.com/software/containers/search?q=openshift-pipelines)"
  elif command -v docker >/dev/null 2>&1; then
    docker pull "${image}" >/dev/null 2>&1 || {
      STEP_DETAILS="image not yet available at ${image}"
      return "${OCR_RC_BLOCKED}"
    }
    digest=$(docker inspect --format='{{index .RepoDigests 0}}' "${image}" 2>/dev/null | cut -d@ -f2)
    digest_short=${digest:0:19}
    STEP_DETAILS="available; digest ${digest_short}"
    printf '%s\t%s\t\n' "${image}" "${digest}" >"${state_file}"
    STEP_LINKS="[${image}](https://catalog.redhat.com/software/containers/search?q=openshift-pipelines)"
  else
    STEP_DETAILS="skopeo and docker unavailable; cannot verify published image"
    return "${OCR_RC_SKIPPED}"
  fi
}

# 4.13 — list repos for release tag.
verify_4_13() {
  ocr_require_konflux || return $?
  local snapshot components repo rev tag_ref total=0 tagged=0
  local state_file="${REPORT_BASE}/.state/release-tag-repos.tsv"

  snapshot=$(resolve_core_snapshot) || {
    STEP_DETAILS='core snapshot not found'
    return "${OCR_RC_BLOCKED}"
  }

  components=$(ocr_oc_get snapshot "${snapshot}" -o jsonpath='{.spec.components}' 2>/dev/null) || {
    STEP_DETAILS='unable to read snapshot components'
    return "${OCR_RC_BLOCKED}"
  }

  : >"${state_file}"
  while IFS=$'\t' read -r repo rev; do
    [[ -n "${repo}" ]] || continue
    ((total += 1))
    tag_ref=$(git ls-remote "https://github.com/${repo}.git" "refs/tags/${RELEASE_TAG}" 2>/dev/null | awk '{print $1}')
    if [[ -n "${tag_ref}" ]]; then
      printf '%s\t%s\tyes\n' "${repo}" "${rev}" >>"${state_file}"
      ((tagged += 1))
    else
      printf '%s\t%s\tno\n' "${repo}" "${rev}" >>"${state_file}"
    fi
  done < <(python3 -c '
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
' <<<"${components}")

  STEP_DETAILS="${tagged}/${total} repos already tagged with ${RELEASE_TAG}"
  # This step always passes — it just lists repos for confirmation
}

# 4.14 — push release tags.
verify_4_14() {
  local state_file="${REPORT_BASE}/.state/release-tag-repos.tsv"
  [[ -s "${state_file}" ]] || {
    STEP_DETAILS='repo list not found; run step 4.13 first'
    return "${OCR_RC_BLOCKED}"
  }
  local repo rev tag_exists total=0 tagged=0
  while IFS=$'\t' read -r repo rev tag_exists; do
    [[ -n "${repo}" ]] || continue
    ((total += 1))
    # Re-check live tag status
    local tag_ref
    tag_ref=$(git ls-remote "https://github.com/${repo}.git" "refs/tags/${RELEASE_TAG}" 2>/dev/null | awk '{print $1}')
    [[ -n "${tag_ref}" ]] && ((tagged += 1))
  done <"${state_file}"
  STEP_DETAILS="${tagged}/${total} repos tagged with ${RELEASE_TAG}"
  ((tagged == total)) || return "${OCR_RC_BLOCKED}"
}

ocr_verify_step() {
  case "$1" in
    4.1) verify_4_1 ;; 4.2) verify_4_2 ;; 4.3) verify_4_3 ;; 4.4) verify_4_4 ;;
    4.5) verify_4_5 ;; 4.6) verify_4_6 ;; 4.7) verify_4_7 ;; 4.8) verify_4_8 ;;
    4.9) verify_4_9 ;; 4.10) verify_4_10 ;; 4.11) verify_4_11 ;; 4.12) verify_4_12 ;;
    4.13) verify_4_13 ;; 4.14) verify_4_14 ;;
  esac
}

ocr_report_stage_details() {
  local file
  file="${REPORT_BASE}/.state/stage-release-prerequisites.tsv"
  if [[ -s "${file}" ]]; then
    printf '\n## Stage Release Prerequisites\n\n| Application | Release Plan | Snapshot | Status |\n|-------------|--------------|----------|--------|\n'
    while IFS=$'\t' read -r app rp snapshot status; do printf '| %s | %s | %s | %s |\n' "${app}" "${rp:-—}" "${snapshot:-—}" "${status}"; done <"${file}"
  fi
  local bundle_choice index_choice
  bundle_choice=$([[ -s "$(rebuild_choice_file bundle)" ]] && tr '\t' ' ' <"$(rebuild_choice_file bundle)" || printf 'not decided')
  index_choice=$([[ -s "$(rebuild_choice_file index)" ]] && tr '\t' ' ' <"$(rebuild_choice_file index)" || printf 'not decided')
  printf '\n## Optional Rebuilds\n\n| Rebuild | Decision |\n|---------|----------|\n'
  printf '| bundle (4.3) | %s |\n' "${bundle_choice}"
  printf '| index (4.8) | %s |\n' "${index_choice}"
  file="${REPORT_BASE}/.state/production-index-snapshots.tsv"
  if [[ -s "${file}" ]]; then
    printf '\n## Production Index Snapshots\n\n| Application | Snapshot | Revision | Created | Status |\n|-------------|----------|----------|---------|--------|\n'
    while IFS=$'\t' read -r app snapshot revision created status; do printf '| %s | %s | %s | %s | %s |\n' "${app}" "${snapshot}" "${revision}" "$(ocr_abs_time "${created}")" "${status}"; done <"${file}"
  fi
  file="${REPORT_BASE}/.state/published-bundle-image.tsv"
  if [[ -s "${file}" ]]; then
    printf '\n## Published Bundle Image\n\n| Image | Digest | Published |\n|-------|--------|----------|\n'
    while IFS=$'\t' read -r image digest created; do
      printf '| %s | %s | %s |\n' "${image}" "${digest}" "$([[ -n "${created}" ]] && ocr_abs_time "${created}" || printf '—')"
    done <"${file}"
  fi
  file="${REPORT_BASE}/.state/release-tag-repos.tsv"
  if [[ -s "${file}" ]]; then
    printf '\n## Release Tag Repos\n\n| Repository | Revision | Tagged |\n|------------|----------|--------|\n'
    while IFS=$'\t' read -r repo rev tag_exists; do
      printf '| %s | %s | %s |\n' "${repo}" "${rev:0:12}" "${tag_exists}"
    done <"${file}"
  fi
}

ocr_verify_stage "${1:-}"
