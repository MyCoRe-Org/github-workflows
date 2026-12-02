#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: setup-environment.sh [options] <owner/repository> <snapshot|release>

Sets up the environment snapshot or release of a repository as described in the README of MyCoRe-Org/github-workflows:
deployment branches, the ruleset restricting the creation of these branches, for release the ruleset of the tags v*,
and the environment secrets. Missing secrets are asked for, existing ones are kept.

Options:
  --check            Only report what is missing or differs, change nothing. Exits with 1 if anything is found.
  --app <slug>       Slug of the GitHub App that pushes releases, bypass actor of the rulesets. Default: mycore-release
  --branch <pattern> Pattern of the version branches, repeatable. Default: [0-9][0-9][0-9][0-9].[0-9][0-9].x
  --docker           Also the Docker Hub login, DOCKERHUB_USERNAME and DOCKERHUB_TOKEN.
  --reset-secrets    Ask for all secrets, also the existing ones.
  -h, --help         Show this help.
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
found() { echo "  $([ "$check" = true ] && echo 'missing ' || echo 'fixing  ') $1"; findings=$((findings + 1)); }
warn() { echo "  warning  $1"; findings=$((findings + 1)); }
note() { echo "  note     $1"; }

contains() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

if [ "$(gh api "repos/$repo" -q .permissions.admin)" != true ]; then
  echo "admin permission on $repo is needed" >&2
  exit 1
fi

default_branch="$(gh api "repos/$repo" -q .default_branch)"
env_path="repos/$repo/environments/$environment"

echo "$repo, environment $environment"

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

echo "Environment"
if gh api "$env_path" --silent 2> /dev/null; then
  if [ "$(gh api "$env_path" -q .deployment_branch_policy.custom_branch_policies)" = true ]; then
    ok "deployment branches: selected branches"
  else
    found "deployment branches: selected branches"
    [ "$check" = true ] || gh api -X PUT "$env_path" --silent --input - <<< \
      '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  fi
else
  found "environment $environment"
  [ "$check" = true ] || gh api -X PUT "$env_path" --silent --input - <<< \
    '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
fi

existing_policies=()
if gh api "$env_path" --silent 2> /dev/null \
  && [ "$(gh api "$env_path" -q .deployment_branch_policy.custom_branch_policies)" = true ]; then
  mapfile -t existing_policies < <(gh api "$env_path/deployment-branch-policies" --paginate \
    -q '.branch_policies[] | "\(.type) \(.name)"')
fi
for pattern in "$default_branch" "${branches[@]}"; do
  if contains "branch $pattern" "${existing_policies[@]}"; then
    ok "deployment branch $pattern"
  else
    found "deployment branch $pattern"
    [ "$check" = true ] || gh api -X POST "$env_path/deployment-branch-policies" --silent \
      -f name="$pattern" -f type=branch
  fi
done
for policy in "${existing_policies[@]}"; do
  pattern="${policy#* }"
  if [ "$pattern" != "$default_branch" ] && ! contains "$pattern" "${branches[@]}"; then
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
  local name="$1" target="$2" include="$3" rules="$4" actors="$5" id current wanted merged
  wanted="$(jq -n --arg name "$name" --arg target "$target" --argjson include "$include" \
    --argjson rules "$rules" --argjson actors "$actors" \
    '{name: $name, target: $target, enforcement: "active",
      conditions: {ref_name: {include: $include, exclude: []}},
      rules: ($rules | map({type: .})), bypass_actors: $actors}')"
  id="$(gh api "repos/$repo/rulesets?includes_parents=false" --paginate \
    | jq -r --arg name "$name" --arg target "$target" '.[] | select(.name == $name and .target == $target) | .id' \
    | head -n 1)"
  if [ -z "$id" ]; then
    found "ruleset \"$name\""
    [ "$check" = true ] || gh api -X POST "repos/$repo/rulesets" --silent --input - <<< "$wanted"
    return
  fi
  current="$(gh api "repos/$repo/rulesets/$id")"
  merged="$(jq -n --argjson cur "$current" --argjson want "$wanted" '
    ($cur.bypass_actors // []) as $have
    | $cur.conditions.ref_name.include as $include
    | ($cur.rules | map(.type)) as $types
    | def missing_actor: . as $b | $have | map(select(.actor_id == $b.actor_id and .actor_type == $b.actor_type))
        | length == 0;
    {name: $cur.name, target: $cur.target, enforcement: "active",
     conditions: {ref_name: {include: ($include + ($want.conditions.ref_name.include - $include)),
                             exclude: $cur.conditions.ref_name.exclude}},
     rules: ($cur.rules + [$want.rules[] | select(.type as $t | $types | index($t) | not)]),
     bypass_actors: ($have + [$want.bypass_actors[] | select(missing_actor)])}')"
  local differences
  differences="$(jq -rn --argjson cur "$current" --argjson merged "$merged" '
    (if $cur.enforcement != "active" then "enforcement \($cur.enforcement) instead of active" else empty end),
    (($merged.conditions.ref_name.include - $cur.conditions.ref_name.include) | .[] | "pattern \(.)"),
    ((($merged.rules | map(.type)) - ($cur.rules | map(.type))) | .[] | "rule \(.)"),
    (($merged.bypass_actors | length) - ($cur.bypass_actors // [] | length)
      | select(. > 0) | "\(.) bypass actor(s)")')"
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
branch_include="$(printf '%s\n' "${branches[@]}" | jq -R 'select(. != "") | "refs/heads/" + .' | jq -s .)"
ruleset "Version branches" branch "$branch_include" '["creation"]' \
  "$(jq -n --argjson a "$bypass" --argjson b "$app_bypass" '$a + $b')"
if [ "$environment" = release ]; then
  ruleset "Release tags" tag '["refs/tags/v*"]' '["creation","update","deletion"]' "$app_bypass"
fi

echo "Secrets"
existing_secrets=()
if gh api "$env_path" --silent 2> /dev/null; then
  mapfile -t existing_secrets < <(gh api "$env_path/secrets" --paginate -q '.secrets[].name')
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
    [ -f "$file" ] || { echo "  no file $file" >&2; exit 1; }
    gh secret set "$secret" --repo "$repo" --env "$environment" < "$file"
  else
    read -r -s -p "  $secret: " value
    echo
    [ -n "$value" ] || { echo "  $secret must not be empty" >&2; exit 1; }
    printf '%s' "$value" | gh secret set "$secret" --repo "$repo" --env "$environment"
  fi
done

mapfile -t repo_secrets < <(gh api "repos/$repo/actions/secrets" --paginate -q '.secrets[].name')
mapfile -t org_secrets < <(gh api "repos/$repo/actions/organization-secrets" --paginate -q '.secrets[].name')
for secret in "${all_secrets[@]}"; do
  contains "$secret" "${repo_secrets[@]}" \
    && warn "repository secret $secret is readable from every branch, delete it once the environment works"
  contains "$secret" "${org_secrets[@]}" \
    && warn "organization secret $secret is shared with the repository, remove the repository from it"
done
for secret in OSSRH_USERNAME OSSRH_TOKEN; do
  contains "$secret" "${repo_secrets[@]}" && warn "repository secret $secret of the old workflows is left"
done

echo "Workflow permissions"
if [ "$(gh api "repos/$repo/actions/permissions/workflow" -q .default_workflow_permissions)" = read ]; then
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
