#!/usr/bin/env bash
set -Eeuo pipefail
trap 'exit 2' ERR

usage() {
  cat <<'EOF'
Usage: setup-environment.sh [options] <owner/repository> <snapshot|release>

Sets up the environment snapshot or release of a repository as described in the README of MyCoRe-Org/github-workflows:
deployment branches, the ruleset restricting the creation of these branches, for release the ruleset of the tags v*,
and the environment secrets. Missing secrets are asked for, existing ones are kept.

Options:
  --check            Only report what is missing or differs, change nothing. Exits with 1 if anything is missing.
  --app <slug>       Slug of the GitHub App that pushes releases, bypass actor of the rulesets. Default: mycore-release
  --branch <pattern> Pattern of the version branches, repeatable. Default: [0-9][0-9][0-9][0-9].[0-9][0-9].x
                     The name of the default branch is no version branch: --branch main alone sets up only main,
                     for repositories without version branches.
  --docker           Also the Docker Hub login, DOCKERHUB_USERNAME and DOCKERHUB_TOKEN.
  --reset-secrets    Ask for all secrets, also the existing ones.
  -h, --help         Show this help.

Exit status: 0 done or nothing missing, 1 something missing (--check), 2 usage or error.
EOF
}

check=false
docker=false
reset_secrets=false
app_slug='mycore-release'
branches=()

while [ $# -gt 0 ]; do
  case "$1" in
    --check) check=true ;;
    --docker) docker=true ;;
    --reset-secrets) reset_secrets=true ;;
    --app) app_slug="${2:?--app needs a slug}"; shift ;;
    --branch) branches+=("${2:?--branch needs a pattern}"); shift ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown option $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done

if [ $# -ne 2 ] || [[ ! "$2" =~ ^(snapshot|release)$ ]]; then
  usage >&2
  exit 2
fi
if [ "$check" = true ] && [ "$reset_secrets" = true ]; then
  echo "--reset-secrets changes secrets and cannot be combined with --check" >&2
  exit 2
fi

repo="$1"
environment="$2"
[ ${#branches[@]} -gt 0 ] || branches=('[0-9][0-9][0-9][0-9].[0-9][0-9].x')

secrets=(MAVEN_USERNAME MAVEN_PASSWORD)
file_secrets=()
if [ "$environment" = release ]; then
  secrets+=(MAVEN_GPG_PASSPHRASE)
  file_secrets+=(MAVEN_GPG_PRIVATE_KEY RELEASE_APP_PRIVATE_KEY)
fi
if [ "$docker" = true ]; then
  secrets+=(DOCKERHUB_USERNAME DOCKERHUB_TOKEN)
fi
all_secrets=("${secrets[@]}" "${file_secrets[@]}")

findings=0
ok() { echo "  ok       $1"; }
found() {
  if [ "$check" = true ]; then
    echo "  missing  $1"
  else
    echo "  fixing   $1"
  fi
  findings=$((findings + 1))
}
warn() { echo "  warning  $1"; }
note() { echo "  note     $1"; }

contains() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

api_error="$(mktemp)"
trap 'rm -f "$api_error"' EXIT

api_body=''
api_get() {
  if api_body="$(gh api "$1" 2> "$api_error")"; then
    return 0
  fi
  if grep -q '(HTTP 404)' "$api_error"; then
    return 1
  fi
  cat "$api_error" >&2
  exit 2
}

api_list() {
  local -n _list="$1"
  local out
  out="$(gh api "$2" --paginate -q "$3")"
  _list=()
  if [ -n "$out" ]; then
    mapfile -t _list <<< "$out"
  fi
}

repo_json="$(gh api "repos/$repo")"
if [ "$(jq -r .permissions.admin <<< "$repo_json")" != true ]; then
  echo "admin permission on $repo is needed" >&2
  exit 2
fi

default_branch="$(jq -r .default_branch <<< "$repo_json")"
env_path="repos/$repo/environments/$environment"

version_branches=()
for pattern in "${branches[@]}"; do
  [ "$pattern" != "$default_branch" ] || continue
  contains "$pattern" "${version_branches[@]}" || version_branches+=("$pattern")
done
deployment_patterns=("$default_branch")
for pattern in "${version_branches[@]}"; do
  contains "$pattern" "${deployment_patterns[@]}" || deployment_patterns+=("$pattern")
done

echo "$repo, environment $environment"
echo "  default branch $default_branch, version branches: ${version_branches[*]:-none}"

app_id=''
if [ "$environment" = release ]; then
  echo "GitHub App"
  app="$(gh api "apps/$app_slug")"
  app_id="$(jq -r .id <<< "$app")"
  client_id="$(gh api "repos/$repo/actions/organization-variables" --paginate \
    -q '.variables[] | select(.name == "RELEASE_APP_CLIENT_ID") | .value')"
  if [ "$client_id" = "$(jq -r .client_id <<< "$app")" ]; then
    ok "$app_slug, its client ID is RELEASE_APP_CLIENT_ID"
  elif [ -z "$client_id" ]; then
    warn "organization variable RELEASE_APP_CLIENT_ID is not available to the repository"
  else
    warn "RELEASE_APP_CLIENT_ID is not the client ID of $app_slug"
  fi
fi

env_json=''
load_environment() {
  if api_get "$env_path"; then
    env_json="$api_body"
  else
    env_json=''
  fi
}

custom_branch_policies() {
  [ -n "$env_json" ] \
    && [ "$(jq -r .deployment_branch_policy.custom_branch_policies <<< "$env_json")" = true ]
}

echo "Environment"
branch_policy='{"protected_branches":false,"custom_branch_policies":true}'
load_environment
if [ -z "$env_json" ]; then
  found "environment $environment"
  if [ "$check" = false ]; then
    gh api -X PUT "$env_path" --silent --input - <<< "{\"deployment_branch_policy\":$branch_policy}"
    load_environment
  fi
elif custom_branch_policies; then
  ok "deployment branches: selected branches"
else
  found "deployment branches: selected branches"
  if [ "$check" = false ]; then
    jq --argjson policy "$branch_policy" '
      (.protection_rules // []) as $rules
      | ($rules | map(select(.type == "required_reviewers")) | first) as $review
      | {wait_timer: ($rules | map(select(.type == "wait_timer") | .wait_timer) | first // 0),
         prevent_self_review: ($review.prevent_self_review // false),
         reviewers: (($review.reviewers // []) | map({type, id: .reviewer.id})),
         deployment_branch_policy: $policy}' <<< "$env_json" \
      | gh api -X PUT "$env_path" --silent --input -
    load_environment
  fi
fi

existing_policies=()
if custom_branch_policies; then
  api_list existing_policies "$env_path/deployment-branch-policies" '.branch_policies[] | "\(.type) \(.name)"'
fi
for pattern in "${deployment_patterns[@]}"; do
  if contains "branch $pattern" "${existing_policies[@]}"; then
    ok "deployment branch $pattern"
  else
    found "deployment branch $pattern"
    [ "$check" = true ] || gh api -X POST "$env_path/deployment-branch-policies" --silent \
      -f name="$pattern" -f type=branch
  fi
done
for policy in "${existing_policies[@]}"; do
  if ! contains "${policy#* }" "${deployment_patterns[@]}"; then
    warn "deployment ${policy}, not one of the expected patterns, check whether it is still needed"
  fi
done

admin_role=5
maintain_role=2
bypass="[{\"actor_id\":${admin_role},\"actor_type\":\"RepositoryRole\",\"bypass_mode\":\"always\"},
  {\"actor_id\":${maintain_role},\"actor_type\":\"RepositoryRole\",\"bypass_mode\":\"always\"}]"
app_bypass='[]'
if [ -n "$app_id" ]; then
  app_bypass="[{\"actor_id\":${app_id},\"actor_type\":\"Integration\",\"bypass_mode\":\"always\"}]"
fi

ruleset() {
  local name="$1" target="$2" include="$3" rules="$4" actors="$5" ids id current wanted merged differences
  wanted="$(jq -n --arg name "$name" --arg target "$target" --argjson include "$include" \
    --argjson rules "$rules" --argjson actors "$actors" \
    '{name: $name, target: $target, enforcement: "active",
      conditions: {ref_name: {include: $include, exclude: []}},
      rules: ($rules | map({type: .})), bypass_actors: $actors}')"
  ids="$(gh api "repos/$repo/rulesets?includes_parents=false" --paginate \
    | jq -r --arg name "$name" --arg target "$target" '.[] | select(.name == $name and .target == $target) | .id')"
  if [ -z "$ids" ]; then
    found "ruleset \"$name\""
    [ "$check" = true ] || gh api -X POST "repos/$repo/rulesets" --silent --input - <<< "$wanted"
    return
  fi
  id="${ids%%$'\n'*}"
  if [ "$id" != "$ids" ]; then
    warn "several rulesets \"$name\", only the first one, $id, is checked"
  fi
  current="$(gh api "repos/$repo/rulesets/$id")"
  merged="$(jq -n --argjson cur "$current" --argjson want "$wanted" '
    ($cur.bypass_actors // []) as $have
    | $cur.conditions.ref_name.include as $include
    | ($cur.rules | map(.type)) as $types
    | def missing_actor: . as $b | $have | map(select(.actor_id == $b.actor_id and .actor_type == $b.actor_type))
        | length == 0;
    def wanted_actor: . as $a | any($want.bypass_actors[]; .actor_id == $a.actor_id and .actor_type == $a.actor_type);
    {name: $cur.name, target: $cur.target, enforcement: "active",
     conditions: {ref_name: {include: ($include + ($want.conditions.ref_name.include - $include)),
                             exclude: $cur.conditions.ref_name.exclude}},
     rules: ($cur.rules + [$want.rules[] | select(.type as $t | $types | index($t) | not)]),
     bypass_actors: ([$have[] | if wanted_actor and .bypass_mode == "pull_request" then .bypass_mode = "always" else . end]
                     + [$want.bypass_actors[] | select(missing_actor)])}')"
  differences="$(jq -rn --argjson cur "$current" --argjson merged "$merged" '
    (if $cur.enforcement != "active" then "enforcement \($cur.enforcement) instead of active" else empty end),
    (($merged.conditions.ref_name.include - $cur.conditions.ref_name.include) | .[] | "pattern \(.)"),
    ((($merged.rules | map(.type)) - ($cur.rules | map(.type))) | .[] | "rule \(.)"),
    (($merged.bypass_actors | length) - ($cur.bypass_actors // [] | length)
      | select(. > 0) | "\(.) bypass actor(s)"),
    ([($cur.bypass_actors // [])[] | select(.bypass_mode == "pull_request") | . as $a
      | $merged.bypass_actors[] | select(.actor_id == $a.actor_id and .actor_type == $a.actor_type
        and .bypass_mode == "always")] | length | select(. > 0) | "\(.) bypass actor(s) only for pull requests")')"
  if [ -z "$differences" ]; then
    ok "ruleset \"$name\""
  else
    while IFS= read -r difference; do
      found "ruleset \"$name\": $difference"
    done <<< "$differences"
    [ "$check" = true ] || gh api -X PUT "repos/$repo/rulesets/$id" --silent --input - <<< "$merged"
  fi
}

echo "Rulesets"
if [ ${#version_branches[@]} -gt 0 ]; then
  branch_include="$(printf '%s\n' "${version_branches[@]}" | jq -R '"refs/heads/" + .' | jq -s .)"
  ruleset "Version branches" branch "$branch_include" '["creation"]' \
    "$(jq -n --argjson a "$bypass" --argjson b "$app_bypass" '$a + $b')"
else
  existing="$(gh api "repos/$repo/rulesets?includes_parents=false" --paginate \
    | jq -r '.[] | select(.name == "Version branches" and .target == "branch") | .id')"
  if [ -n "$existing" ]; then
    note "no version branches, ruleset \"Version branches\" exists and stays unchanged"
  else
    note "no version branches, no ruleset \"Version branches\" needed"
  fi
fi
if [ "$environment" = release ]; then
  ruleset "Release tags" tag '["refs/tags/v*"]' '["creation","update","deletion"]' "$app_bypass"
fi

if [ "$environment" = release ]; then
  echo "Push access of $app_slug"
  push_branches=("$default_branch")
  repo_branches=()
  api_list repo_branches "repos/$repo/branches" '.[].name'
  for branch in "${repo_branches[@]}"; do
    for pattern in "${version_branches[@]}"; do
      # shellcheck disable=SC2053
      if [[ "$branch" == $pattern ]] && ! contains "$branch" "${push_branches[@]}"; then
        push_branches+=("$branch")
      fi
    done
  done
  declare -A ruleset_branches=()
  rulesets_found=()
  protected_branches=()
  for branch in "${push_branches[@]}"; do
    branch_rules=()
    api_list branch_rules "repos/$repo/rules/branches/$branch" \
      '.[] | select(.type != "creation" and .type != "deletion") | .ruleset_id'
    for id in "${branch_rules[@]}"; do
      if [ -z "${ruleset_branches[$id]+set}" ]; then
        rulesets_found+=("$id")
        ruleset_branches[$id]="$branch"
      elif [[ ", ${ruleset_branches[$id]}," != *", $branch,"* ]]; then
        ruleset_branches[$id]+=", $branch"
      fi
    done
    if api_get "repos/$repo/branches/$branch/protection"; then
      protected_branches+=("$branch")
    fi
  done
  for id in "${rulesets_found[@]}"; do
    current="$(gh api "repos/$repo/rulesets/$id")"
    name="$(jq -r .name <<< "$current")"
    case "$(jq -r --argjson app "$app_id" '
        [(.bypass_actors // [])[] | select(.actor_type == "Integration" and .actor_id == $app) | .bypass_mode] as $modes
        | if .bypass_actors == null then "unknown"
          elif $modes | any(. != "pull_request") then "yes"
          elif $modes | length > 0 then "pull_request"
          else "no" end' <<< "$current")" in
      yes) ok "ruleset \"$name\", $app_slug is a bypass actor" ;;
      pull_request) warn "ruleset \"$name\" on ${ruleset_branches[$id]}: $app_slug bypasses it only for pull requests,
           releases cannot push" ;;
      no) warn "ruleset \"$name\" on ${ruleset_branches[$id]}: $app_slug is no bypass actor, releases cannot push" ;;
      *) note "ruleset \"$name\" on ${ruleset_branches[$id]}: bypass actors not visible, check $app_slug is one" ;;
    esac
  done
  if [ ${#rulesets_found[@]} -eq 0 ]; then
    ok "no ruleset restricts pushes to ${push_branches[*]}"
  fi
  if [ ${#protected_branches[@]} -gt 0 ]; then
    note "branch protection on ${protected_branches[*]}, check that $app_slug may push past it"
  fi
fi

echo "Secrets"
existing_secrets=()
if [ -n "$env_json" ]; then
  api_list existing_secrets "$env_path/secrets" '.secrets[].name'
fi
for secret in "${all_secrets[@]}"; do
  if contains "$secret" "${existing_secrets[@]}" && [ "$reset_secrets" = false ]; then
    ok "environment secret $secret"
    continue
  fi
  found "environment secret $secret"
  [ "$check" = false ] || continue
  [ -t 0 ] || { echo "secrets are asked for on a terminal, run it interactively" >&2; exit 2; }
  if contains "$secret" "${file_secrets[@]}"; then
    read -r -e -p "  file with $secret: " file
    file="${file/#\~/$HOME}"
    [ -f "$file" ] || { echo "  no file $file" >&2; exit 2; }
    gh secret set "$secret" --repo "$repo" --env "$environment" < "$file"
  else
    read -r -s -p "  $secret: " value
    echo
    [ -n "$value" ] || { echo "  $secret must not be empty" >&2; exit 2; }
    printf '%s' "$value" | gh secret set "$secret" --repo "$repo" --env "$environment"
  fi
done

repo_secrets=()
org_secrets=()
api_list repo_secrets "repos/$repo/actions/secrets" '.secrets[].name'
api_list org_secrets "repos/$repo/actions/organization-secrets" '.secrets[].name'
for secret in "${all_secrets[@]}"; do
  if contains "$secret" "${repo_secrets[@]}"; then
    warn "repository secret $secret is readable from every branch, delete it once all branches run in the environment"
  fi
  if contains "$secret" "${org_secrets[@]}"; then
    warn "organization secret $secret reaches the repository, once all branches run in the environment take the
           repository out of it, or limit it to selected repositories if it is shared with all"
  fi
done
for secret in OSSRH_USERNAME OSSRH_TOKEN; do
  if contains "$secret" "${repo_secrets[@]}"; then
    warn "repository secret $secret of the old workflows is left"
  fi
done

echo "Workflow permissions"
workflow_permissions="$(gh api "repos/$repo/actions/permissions/workflow" -q .default_workflow_permissions)"
if [ "$workflow_permissions" = read ]; then
  ok "default GITHUB_TOKEN permissions read"
else
  warn "default GITHUB_TOKEN permissions write, set them to read in Settings, Actions, General"
fi

if [ "$environment" = release ]; then
  note "the GitHub App must be installed on $repo, this script cannot check that"
fi

if [ "$check" = true ] && [ "$findings" -gt 0 ]; then
  exit 1
fi
exit 0
