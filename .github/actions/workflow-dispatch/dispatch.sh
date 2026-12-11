#!/usr/bin/env bash
set -uo pipefail

# a file edited on Windows would otherwise turn the branch into 'main\r' and skip the target
TARGETS="${TARGETS//$'\r'/}"
SKIP_MISSING="${SKIP_MISSING:-true}"
WAIT="${WAIT:-false}"
WAIT_MINUTES="${WAIT_MINUTES:-300}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
FAILURES=()
RUNS=()
declare -A RESULTS=()

fail() { # fail <message>, reports an error and collects it for the output 'failures'
  echo "::error::$1"
  FAILURES+=("$1")
}

missing() { # missing <message>, a target without branch to dispatch: a notice, or an error with SKIP_MISSING=false
  if [ "$SKIP_MISSING" = true ]; then
    echo "::notice::$1, skipped"
  else
    fail "$1"
  fi
}

# an organization secret that is not shared with the repository arrives as an empty string
if [ -z "${GH_TOKEN:-}" ]; then
  fail "the token is empty, check that DISPATCH_TOKEN is shared with ${GITHUB_REPOSITORY:-the repository} and passed on by the caller"
  TARGETS=''
fi

# the link back to this run, which the target shows in its summary if its workflow declares the input dispatched-by
DISPATCHED_BY=''
if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
  DISPATCHED_BY="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
fi

dispatch() { # dispatch <repository> <workflow> <branch>
  local out id url status
  local args=(--method POST "repos/$1/actions/workflows/$2/dispatches" -f "ref=$3" -F return_run_details=true)
  if [ -n "$DISPATCHED_BY" ]; then
    out="$(gh api "${args[@]}" -f "inputs[dispatched-by]=${DISPATCHED_BY}" 2>&1 < /dev/null)"
    status=$?
    # GitHub refuses inputs the workflow does not declare with 422, such a target is started without the link.
    # The text of that error is not documented, so every 422 is retried: one with another cause fails again
    if [ "$status" -ne 0 ] && [[ "$out" == *"(HTTP 422)"* ]]; then
      echo "::notice::dispatch of $2 in $1@$3 with the input dispatched-by failed: ${out##*$'\n'}, retrying without it"
      out="$(gh api "${args[@]}" 2>&1 < /dev/null)"
      status=$?
    fi
  else
    out="$(gh api "${args[@]}" 2>&1 < /dev/null)"
    status=$?
  fi
  if [ "$status" -ne 0 ]; then
    fail "dispatch of $2 in $1@$3 failed: ${out##*$'\n'}"
    return
  fi
  id="$(jq -r '.workflow_run_id // empty' <<< "$out" 2> /dev/null)"
  url="$(jq -r '.html_url // empty' <<< "$out" 2> /dev/null)"
  echo "dispatched $2 in $1@$3${url:+ ${url}}"
  if [ -n "$id" ]; then
    RUNS+=("$1 $2 $3 ${id} ${url}")
  elif [ "$WAIT" = true ]; then
    echo "::warning::no run id returned for $2 in $1@$3, not waiting for it"
  fi
}

while read -r repository workflow branch; do
  [ -z "$repository" ] && continue
  [[ "$repository" == \#* ]] && continue
  if ! REPOSITORY_DEFAULT="$(gh api "repos/${repository}" --jq '.default_branch' 2>&1 < /dev/null)"; then
    fail "cannot access ${repository}: ${REPOSITORY_DEFAULT##*$'\n'}"
    continue
  fi
  # an empty DEFAULT_BRANCH stands for the default branch of each repository
  branch="${branch:-${DEFAULT_BRANCH:-$REPOSITORY_DEFAULT}}"

  # git does not allow '*', '?' and '[' in branch names, so they mark a pattern
  if [[ "$branch" == *[*?[]* ]]; then
    if ! NAMES="$(gh api --paginate "repos/${repository}/branches?per_page=100" --jq '.[].name' 2>&1 < /dev/null)"; then
      fail "cannot list the branches of ${repository}: ${NAMES##*$'\n'}"
      continue
    fi
    MATCHED=0
    while read -r name; do
      # shellcheck disable=SC2053 # the unquoted right-hand side is the pattern
      [[ "$name" == $branch ]] || continue
      if ERR="$(gh api "repos/${repository}/contents/.github/workflows/${workflow}?ref=${name}" --silent 2>&1 < /dev/null)"; then
        MATCHED=1
        dispatch "$repository" "$workflow" "$name"
      elif [[ "$ERR" == *"HTTP 404"* ]]; then
        echo "${repository}@${name} has no ${workflow}, skipped"
      else
        fail "cannot check ${workflow} in ${repository}@${name}: ${ERR##*$'\n'}"
      fi
    done <<< "$NAMES"
    if [ "$MATCHED" = 0 ]; then
      missing "no branch of ${repository} matching ${branch} has ${workflow}"
    fi
    continue
  fi

  if ! ERR="$(gh api "repos/${repository}/branches/${branch}" --silent 2>&1 < /dev/null)"; then
    if [[ "$ERR" == *"HTTP 404"* ]]; then
      missing "${repository} has no branch ${branch}"
    else
      fail "cannot check ${repository}@${branch}: ${ERR##*$'\n'}"
    fi
    continue
  fi
  dispatch "$repository" "$workflow" "$branch"
done <<< "$TARGETS"

if [ "$WAIT" = true ] && [ "${#RUNS[@]}" -gt 0 ]; then
  echo "waiting for ${#RUNS[@]} runs, at most ${WAIT_MINUTES} minutes"
  # ends before the job limit of GitHub, which would cancel the job without a failure to report
  DEADLINE=$(($(date +%s) + WAIT_MINUTES * 60))
  while [ "${#RESULTS[@]}" -lt "${#RUNS[@]}" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      for i in "${!RUNS[@]}"; do
        [ -n "${RESULTS[$i]:-}" ] && continue
        read -r repository workflow branch id url <<< "${RUNS[$i]}"
        RESULTS[$i]=unfinished
        fail "${workflow} in ${repository}@${branch} did not finish within ${WAIT_MINUTES} minutes, ${url}"
      done
      break
    fi
    sleep "$POLL_INTERVAL"
    for i in "${!RUNS[@]}"; do
      [ -n "${RESULTS[$i]:-}" ] && continue
      read -r repository workflow branch id url <<< "${RUNS[$i]}"
      if ! STATE="$(gh api "repos/${repository}/actions/runs/${id}" --jq '.status + " " + (.conclusion // "")' 2>&1 < /dev/null)"; then
        echo "cannot check ${url} yet: ${STATE##*$'\n'}"
        continue
      fi
      read -r status conclusion <<< "$STATE"
      [ "$status" = completed ] || continue
      RESULTS[$i]="${conclusion:-unknown}"
      case "${RESULTS[$i]}" in
        success)
          echo "${workflow} in ${repository}@${branch} succeeded"
          ;;
        cancelled | skipped)
          echo "::warning::${workflow} in ${repository}@${branch} was ${RESULTS[$i]}, ${url}"
          ;;
        *)
          fail "${workflow} in ${repository}@${branch} ended with ${RESULTS[$i]}, ${url}"
          ;;
      esac
    done
  done
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ "${#RUNS[@]}" -gt 0 ]; then
  {
    echo "| Repository | Workflow | Branch | Run |"
    echo "|------------|----------|--------|-----|"
    for i in "${!RUNS[@]}"; do
      read -r repository workflow branch id url <<< "${RUNS[$i]}"
      echo "| ${repository} | ${workflow} | ${branch} | [${RESULTS[$i]:-started}](${url}) |"
    done
  } >> "$GITHUB_STEP_SUMMARY"
fi

SUCCEEDED=0
CANCELLED=0
for result in "${RESULTS[@]}"; do
  case "$result" in
    success) SUCCEEDED=$((SUCCEEDED + 1)) ;;
    cancelled | skipped) CANCELLED=$((CANCELLED + 1)) ;;
  esac
done

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "started=${#RUNS[@]}"
    echo "succeeded=${SUCCEEDED}"
    echo "cancelled=${CANCELLED}"
    echo "failed=${#FAILURES[@]}"
    if [ "${#FAILURES[@]}" -gt 0 ]; then
      echo 'failures<<__FAILURES_EOF__'
      printf '%s\n' "${FAILURES[@]}"
      echo '__FAILURES_EOF__'
    fi
  } >> "$GITHUB_OUTPUT"
fi

if [ "${#FAILURES[@]}" -gt 0 ]; then
  exit 1
fi
