#!/usr/bin/env bash
# Apply the declarative secret-manager access configuration in
# sites/<site>/clusters/<cluster>/wave-*/access/ to OpenBao/Vault.
#
# Usage:
#   access-apply.sh [config] [--dry-run] [--skip-secrets]
#   access-apply.sh --check
#   access-apply.sh kv <export-dir> [--dry-run]
#
#   config           apply bootstrap.yaml, then every wave-*/access/*.yaml
#   --check          compare live policies/roles/mounts/groups with the files
#                    and report drift (exit 1 if anything differs)
#   kv <export-dir>  one-time KV import from a `vault kv get` export directory
#   --dry-run        print write commands instead of running them
#   --skip-secrets   defer the two writes that need out-of-band credentials
#                    (aws/config/root and auth/oidc/config)
#
# Secrets are never stored in access/. Out-of-band credentials come from env:
#   BAO_AWS_ACCESS_KEY / BAO_AWS_SECRET_KEY     aws/config/root
#   BAO_OIDC_CLIENT_ID / BAO_OIDC_CLIENT_SECRET Authentik OpenBao provider
#
# CLI auth: BAO_TOKEN (or VAULT_TOKEN), else ~/.vault-token.
# SITE and CLUSTER default to indigo/dal-indigo-core-1. Override them, or set
# BAO_ADDR/VAULT_ADDR, for other clusters, for example:
#   BAO_ADDR=https://openbao.indigo.dalmura.cloud BAO_TOKEN=... \
#     scripts/access-apply.sh config --dry-run
#
# Idempotent and non-destructive: everything is created or updated in place,
# nothing is deleted.
set -euo pipefail

SITE="${SITE:-indigo}"
CLUSTER="${CLUSTER:-dal-indigo-core-1}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WAVE_ROOT="$REPO_ROOT/sites/$SITE/clusters/$CLUSTER"
BOOTSTRAP="$WAVE_ROOT/wave-3/access/bootstrap.yaml"

MODE=config
DRY_RUN=0
SKIP_SECRETS=0
KV_DIR=""

usage() {
  awk 'NR > 1 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "${BASH_SOURCE[0]}"
}

# --- output helpers --------------------------------------------------------

ok()    { printf '[ok]    %s\n' "$*"; }
skip()  { printf '[skip]  %s\n' "$*"; }
defer() { printf '[defer] %s\n' "$*"; }
plan()  { printf '[plan]  %s\n' "$*"; }
warn()  { printf '[warn]  %s\n' "$*" >&2; }
drift() { printf '[drift] %s\n' "$*" >&2; }
die()   { printf '[fail]  %s\n' "$*" >&2; exit 1; }

# --- argument parsing ------------------------------------------------------

while [ $# -gt 0 ]; do
  case "$1" in
    config|kv) MODE="$1" ;;
    --dry-run) DRY_RUN=1 ;;
    --check) MODE=check ;;
    --skip-secrets) SKIP_SECRETS=1 ;;
    -h|--help) usage; exit 0 ;;
    -*)
      printf 'unknown option: %s\n' "$1" >&2
      exit 2
      ;;
    *)
      if [ "$MODE" = kv ]; then
        KV_DIR="$1"
      else
        printf 'unexpected argument: %s\n' "$1" >&2
        exit 2
      fi
      ;;
  esac
  shift
done

if [ "$MODE" = kv ] && [ -z "$KV_DIR" ]; then
  die "kv mode needs an export directory: access-apply.sh kv <dir>"
fi

# --- CLI, address and dependencies -----------------------------------------

if command -v bao >/dev/null 2>&1; then
  CLI=bao
elif command -v vault >/dev/null 2>&1; then
  CLI=vault
else
  die "need the bao (preferred) or vault CLI on PATH"
fi

for dep in jq yq; do
  command -v "$dep" >/dev/null 2>&1 || die "need $dep on PATH"
done

ADDR="${BAO_ADDR:-${VAULT_ADDR:-https://openbao.$SITE.dalmura.cloud}}"
export BAO_ADDR="$ADDR" VAULT_ADDR="$ADDR"
TOKEN="${BAO_TOKEN:-${VAULT_TOKEN:-}}"
if [ -z "$TOKEN" ] && [ -s "$HOME/.vault-token" ]; then
  TOKEN="$(cat "$HOME/.vault-token")"
fi
if [ -n "$TOKEN" ]; then
  export BAO_TOKEN="$TOKEN" VAULT_TOKEN="$TOKEN"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- CLI and config helpers ------------------------------------------------

# Read-only CLI call (never affected by --dry-run).
vault() { "$CLI" "$@"; }

# Write CLI call: print instead when --dry-run is set.
run_vault() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '+ %s %s\n' "$CLI" "$*"
  else
    "$CLI" "$@"
  fi
}

boot() { yq -r "$1" "$BOOTSTRAP"; }

mount_json() { vault secrets list -format=json 2>/dev/null || echo '{}'; }
auth_json()  { vault auth list -format=json 2>/dev/null || echo '{}'; }

mount_info() { mount_json | jq -c --arg p "$1/" '.[$p] // empty'; }

auth_exists() { auth_json | jq -e --arg p "$1/" 'has($p)' >/dev/null; }

# Per-application access files in wave order. Wave 3 holds bootstrap.yaml and
# the shared user policies, not per-application files.
app_files() {
  local wave file
  for wave in $(ls -d "$WAVE_ROOT"/wave-*/access 2>/dev/null | sort -V); do
    if [ "$wave" = "$WAVE_ROOT/wave-3/access" ]; then
      continue
    fi
    for file in "$wave"/*.yaml; do
      if [ -f "$file" ]; then
        printf '%s\n' "$file"
      fi
    done
  done
}

app_policy_name() {
  local file="$1" name
  name="$(yq -r '.policyName // ""' "$file")"
  if [ -z "$name" ]; then
    name="workload-reader-$(yq -r '.app' "$file")-secrets"
  fi
  printf '%s\n' "$name"
}

# fmt_policy FILE : canonical HCL on stdout, for whitespace-insensitive compares
fmt_policy() {
  local tmp
  tmp="$(mktemp "$WORK/fmt.XXXXXX")"
  cp "$1" "$tmp"
  if vault policy fmt "$tmp" >/dev/null 2>&1; then
    cat "$tmp"
  else
    sed -e 's/#.*$//' -e 's/[[:space:]]\{1,\}/ /g' -e 's/^ //' -e '/^$/d' "$tmp"
  fi
  rm -f "$tmp"
}

# --- apply helpers ---------------------------------------------------------

ensure_kv_mount() {
  local path="$1" version="$2" info active
  info="$(mount_info "$path")"
  if [ -n "$info" ]; then
    active="$(jq -r '"\(.type) v\(.options.version // "1")"' <<<"$info")"
    [ "$active" = "kv v$version" ] ||
      die "mount $path exists as $active, expected kv v$version"
    skip "mount $path ($active)"
    return
  fi
  run_vault secrets enable -path="$path" -version="$version" kv
}

ensure_auth() {
  local name="$1"
  if auth_exists "$name"; then
    skip "auth $name (enabled)"
  else
    run_vault auth enable "$name"
  fi
}

ensure_kubernetes_auth() {
  local host="$1"
  ensure_auth kubernetes
  # disable_iss_validation is deliberately not sent: OpenBao 2.7 defaults it to
  # true for new mounts, matching the old Vault. See bootstrap.yaml.
  run_vault write auth/kubernetes/config kubernetes_host="$host"
}

ensure_k8s_role() {
  local name="$1" sa="$2" ns="$3" policy="$4" audience="$5" ttl="$6" alias_src="$7"
  local args=(
    "auth/kubernetes/role/$name"
    "bound_service_account_names=$sa"
    "bound_service_account_namespaces=$ns"
    "token_policies=$policy"
    "ttl=$ttl"
  )
  [ -n "$audience" ] && args+=("audience=$audience")
  [ -n "$alias_src" ] && args+=("alias_name_source=$alias_src")
  run_vault write "${args[@]}"
}

ensure_aws_role() {
  local file="$1" name arg
  name="$(yq -r '.awsRole.name // ""' "$file")"
  [ -n "$name" ] || return 0

  local args=(
    "aws/roles/$name"
    "credential_type=$(yq -r '.awsRole.credentialType // "iam_user"' "$file")"
  )
  while IFS= read -r arg; do
    args+=("policy_arns=$arg")
  done < <(yq -r '.awsRole.policyArns[]' "$file")
  while IFS= read -r arg; do
    args+=("iam_tags=$arg")
  done < <(yq -r '.awsRole.tags // {} | to_entries[] | "\(.key)=\(.value)"' "$file")
  run_vault write "${args[@]}"
}

ensure_group() {
  local name="$1" policies="$2"
  run_vault write "identity/group/name/$name" type=external policies="$policies"
}

# Group aliases are create-only, so look one up by (name, mount accessor) first.
ensure_group_alias() {
  local name="$1" accessor="$2" id canonical
  if [ "$DRY_RUN" = 1 ]; then
    printf '+ %s write identity/group-alias name=%s mount_accessor=%s canonical_id=<id of %s>\n' \
      "$CLI" "$name" "$accessor" "$name"
    return 0
  fi
  for id in $(vault list -format=json identity/group-alias/id 2>/dev/null | jq -r '.[]'); do
    if vault read -format=json "identity/group-alias/id/$id" \
      | jq -e --arg n "$name" --arg a "$accessor" \
          '.data.name == $n and .data.mount_accessor == $a' >/dev/null; then
      skip "group alias $name (exists)"
      return 0
    fi
  done
  canonical="$(vault read -format=json "identity/group/name/$name" | jq -r '.data.id')"
  run_vault write identity/group-alias \
    name="$name" mount_accessor="$accessor" canonical_id="$canonical"
}

# --- apply modes -----------------------------------------------------------

apply_config() {
  [ -f "$BOOTSTRAP" ] || die "missing $BOOTSTRAP"

  local site cluster
  site="$(boot '.site')"
  cluster="$(boot '.cluster')"
  [ "$site" = "$SITE" ] || warn "bootstrap site=$site but SITE=$SITE"
  [ "$cluster" = "$CLUSTER" ] || warn "bootstrap cluster=$cluster but CLUSTER=$CLUSTER"

  plan "site=$SITE cluster=$CLUSTER cli=$CLI addr=$ADDR mode=config dry_run=$DRY_RUN"

  # 1. KV mounts
  local mount
  for mount in $(boot '.mounts | keys[]'); do
    ensure_kv_mount "$mount" "$(boot ".mounts.\"$mount\".version")"
  done

  # 2. User policies
  local policy_file
  for policy_file in "$WAVE_ROOT"/wave-3/access/policies/*.hcl; do
    [ -f "$policy_file" ] || continue
    run_vault policy write "$(basename "$policy_file" .hcl)" "$policy_file"
  done

  # 3. Kubernetes auth
  local k8s_host audience alias_src
  k8s_host="$(boot '.kubernetesAuth.host')"
  audience="$(boot '.kubernetesAuth.defaultAudience')"
  alias_src="$(boot '.kubernetesAuth.aliasNameSource // ""')"
  ensure_kubernetes_auth "$k8s_host"

  # 4. AWS engine
  local aws_path aws_region aws_tmpl
  aws_path="$(boot '.aws.path // ""')"
  if [ -n "$aws_path" ]; then
    if [ -n "$(mount_info "$aws_path")" ]; then
      skip "mount $aws_path (enabled)"
    else
      run_vault secrets enable -path="$aws_path" aws
    fi
    aws_region="$(boot '.aws.region')"
    aws_tmpl="$(boot '.aws.usernameTemplate')"
    if [ -n "${BAO_AWS_ACCESS_KEY:-}" ] && [ -n "${BAO_AWS_SECRET_KEY:-}" ]; then
      run_vault write "$aws_path/config/root" \
        access_key="$BAO_AWS_ACCESS_KEY" secret_key="$BAO_AWS_SECRET_KEY" \
        region="$aws_region" username_template="$aws_tmpl"
    elif vault read -format=json "$aws_path/config/root" >/dev/null 2>&1; then
      skip "$aws_path/config/root (already configured, env not set)"
    elif [ "$SKIP_SECRETS" = 1 ]; then
      defer "$aws_path/config/root (BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY not set)"
    else
      die "$aws_path/config/root is unset and BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY are not set"
    fi
  fi

  # 5. OIDC
  local oidc_disc oidc_role
  oidc_disc="$(boot '.oidc.discoveryUrl // ""')"
  if [ -n "$oidc_disc" ]; then
    ensure_auth oidc
    local client_id="${BAO_OIDC_CLIENT_ID:-}" client_secret="${BAO_OIDC_CLIENT_SECRET:-}"
    if [ -n "$client_id" ] && [ -n "$client_secret" ]; then
      run_vault write auth/oidc/config \
        oidc_discovery_url="$oidc_disc" \
        oidc_client_id="$client_id" \
        oidc_client_secret="$client_secret" \
        default_role="$(boot '.oidc.defaultRole')"
    elif vault read -format=json auth/oidc/config >/dev/null 2>&1; then
      skip "auth/oidc/config (already configured, env not set)"
    elif [ "$SKIP_SECRETS" = 1 ]; then
      defer "auth/oidc/config (BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET not set)"
    else
      die "auth/oidc/config is unset and BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET are not set"
    fi

    oidc_role="$(boot '.oidc.role.name')"
    run_vault write "auth/oidc/role/$oidc_role" \
      role_type=oidc \
      allowed_redirect_uris="$(boot '.oidc.role.redirectUris | join(",")')" \
      user_claim="$(boot '.oidc.role.userClaim')" \
      groups_claim="$(boot '.oidc.role.groupsClaim')" \
      oidc_scopes="$(boot '.oidc.role.scopes | join(",")')"
  fi

  # 6. Identity groups and aliases
  local group_count accessor idx group_name policies
  group_count="$(boot '.identityGroups | length')"
  if [ "$group_count" -gt 0 ]; then
    accessor="$(auth_json | jq -r '."oidc/".accessor // empty')"
    if [ -z "$accessor" ]; then
      if [ "$DRY_RUN" = 1 ]; then
        accessor="<new oidc accessor>"
      else
        die "oidc auth mount not found; cannot create group aliases"
      fi
    fi
    for idx in $(seq 0 $((group_count - 1))); do
      group_name="$(boot ".identityGroups[$idx].name")"
      policies="$(boot ".identityGroups[$idx].policies | join(\",\")")"
      ensure_group "$group_name" "$policies"
      ensure_group_alias "$group_name" "$accessor"
    done
  fi

  # 7. Snapshot role (used by the raft-snapshot sidecar)
  local snap_policy snap_role
  snap_policy="$(boot '.snapshot.policyName // ""')"
  if [ -n "$snap_policy" ]; then
    boot '.snapshot.policy' >"$WORK/snapshot.hcl"
    run_vault policy write "$snap_policy" "$WORK/snapshot.hcl"
    snap_role="$(boot '.snapshot.roleName')"
    ensure_k8s_role "$snap_role" \
      "$(boot '.snapshot.serviceAccount')" \
      "$(boot '.snapshot.namespace')" \
      "$snap_policy" "$audience" \
      "$(boot '.snapshot.ttl')" "$alias_src"
  fi

  # 8. Per-application access, in wave order
  local file
  while IFS= read -r file; do
    apply_app_file "$file" "$audience" "$alias_src"
  done < <(app_files)

  ok "config applied"
}

apply_app_file() {
  local file="$1" audience="$2" alias_src="$3"
  local app ns sa ttl policy_name

  app="$(yq -r '.app // ""' "$file")"
  ns="$(yq -r '.namespace' "$file")"
  sa="$(yq -r '.serviceAccount' "$file")"
  ttl="$(yq -r '.ttl // "24h"' "$file")"
  [ -n "$app" ] || die "$file: missing app"
  [ -n "$ns" ] || die "$file: missing namespace"
  [ -n "$sa" ] || die "$file: missing serviceAccount"
  policy_name="$(app_policy_name "$file")"

  yq -r '.policy' "$file" >"$WORK/$app.hcl"
  run_vault policy write "$policy_name" "$WORK/$app.hcl"
  ensure_k8s_role "$policy_name" "$sa" "$ns" "$policy_name" "$audience" "$ttl" "$alias_src"
  ensure_aws_role "$file"
}

apply_kv() {
  local dir="$1" mount file rel
  [ -d "$dir" ] || die "no such directory: $dir"
  plan "kv import from $dir (dry_run=$DRY_RUN)"
  for mount in public site site-sensitive; do
    [ -d "$dir/$mount" ] || continue
    ensure_kv_mount "$mount" 2
    while IFS= read -r -d '' file; do
      rel="${file#"$dir/$mount/"}"
      rel="${rel%.json}"
      run_vault kv put "$mount/$rel" "@$file"
    done < <(find "$dir/$mount" -name '*.json' -print0 | sort -z)
  done
  ok "kv imported"
}

# --- check mode ------------------------------------------------------------

CHECK_FAIL=0
note_drift() { drift "$1"; CHECK_FAIL=1; }

check_config() {
  [ -f "$BOOTSTRAP" ] || die "missing $BOOTSTRAP"
  plan "check site=$SITE cluster=$CLUSTER cli=$CLI addr=$ADDR"
  declare -A declared_policies=() declared_k8s=() declared_aws=()

  local mount version info active
  for mount in $(boot '.mounts | keys[]'); do
    version="$(boot ".mounts.\"$mount\".version")"
    info="$(mount_info "$mount")"
    if [ -z "$info" ]; then
      note_drift "mount $mount missing"
    else
      active="$(jq -r '"\(.type) v\(.options.version // "1")"' <<<"$info")"
      if [ "$active" = "kv v$version" ]; then
        ok "mount $mount"
      else
        note_drift "mount $mount is $active, expected kv v$version"
      fi
    fi
  done

  local policy_file name
  for policy_file in "$WAVE_ROOT"/wave-3/access/policies/*.hcl; do
    [ -f "$policy_file" ] || continue
    name="$(basename "$policy_file" .hcl)"
    declared_policies["$name"]=1
    check_policy "$name" "$policy_file"
  done

  # Values that must be supplied out-of-band: no file can describe them.
  local aws_path
  aws_path="$(boot '.aws.path // ""')"
  if [ -n "$aws_path" ]; then
    if vault read -format=json "$aws_path/config/root" >/dev/null 2>&1; then
      ok "$aws_path/config/root"
    else
      note_drift "$aws_path/config/root unset (needs BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY)"
    fi
  fi
  if [ -n "$(boot '.oidc.discoveryUrl // ""')" ]; then
    if vault read -format=json auth/oidc/config >/dev/null 2>&1; then
      ok "auth/oidc/config"
    else
      note_drift "auth/oidc/config unset (needs BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET)"
    fi
  fi

  local file app policy_name aws_name
  while IFS= read -r file; do
    app="$(yq -r '.app // ""' "$file")"
    policy_name="$(app_policy_name "$file")"
    declared_policies["$policy_name"]=1
    yq -r '.policy' "$file" >"$WORK/check-$app.hcl"
    check_policy "$policy_name" "$WORK/check-$app.hcl"
    declared_k8s["$policy_name"]=1
    check_k8s_role "$policy_name" \
      "$(yq -r '.serviceAccount' "$file")" \
      "$(yq -r '.namespace' "$file")" \
      "$policy_name" \
      "$(yq -r '.ttl // "24h"' "$file")"
    aws_name="$(yq -r '.awsRole.name // ""' "$file")"
    if [ -n "$aws_name" ]; then
      declared_aws["$aws_name"]=1
      check_aws_role "$aws_name" "$file"
    fi
  done < <(app_files)

  local snap_policy snap_role
  snap_policy="$(boot '.snapshot.policyName // ""')"
  if [ -n "$snap_policy" ]; then
    declared_policies["$snap_policy"]=1
    boot '.snapshot.policy' >"$WORK/check-snapshot.hcl"
    check_policy "$snap_policy" "$WORK/check-snapshot.hcl"
    snap_role="$(boot '.snapshot.roleName')"
    declared_k8s["$snap_role"]=1
    check_k8s_role "$snap_role" \
      "$(boot '.snapshot.serviceAccount')" \
      "$(boot '.snapshot.namespace')" \
      "$snap_policy"
  fi

  # Orphans: live config with no file. Reported, never deleted.
  local live
  for live in $(vault policy list -format=json | jq -r '.[]'); do
    case "$live" in root|default|default-ceiling) continue ;; esac
    if [ -z "${declared_policies[$live]:-}" ]; then
      note_drift "orphan policy $live (live only, not in access/)"
    fi
  done
  for live in $(vault list -format=json auth/kubernetes/role 2>/dev/null | jq -r '.[]'); do
    if [ -z "${declared_k8s[$live]:-}" ]; then
      note_drift "orphan Kubernetes auth role $live (live only)"
    fi
  done
  for live in $(vault list -format=json aws/roles 2>/dev/null | jq -r '.[]'); do
    if [ -z "${declared_aws[$live]:-}" ]; then
      note_drift "orphan AWS role $live (live only)"
    fi
  done

  check_oidc
  check_groups

  if [ "$CHECK_FAIL" = 0 ]; then
    ok "no drift"
  else
    die "drift detected"
  fi
}

check_policy() {
  local name="$1" file="$2"
  local expected="$WORK/expected-$name.hcl" live="$WORK/live-$name.hcl"
  local formatted="$WORK/formatted-$name.hcl"

  if ! vault policy read "$name" >"$live" 2>/dev/null; then
    note_drift "policy $name missing"
    return
  fi
  fmt_policy "$file" >"$expected"
  fmt_policy "$live" >"$formatted"
  if diff -q "$expected" "$formatted" >/dev/null; then
    ok "policy $name"
  else
    note_drift "policy $name differs from $file"
    diff -u "$expected" "$formatted" | sed 's/^/       /' >&2 || true
  fi
}

check_k8s_role() {
  local name="$1" sa="$2" ns="$3" policy="$4" ttl="${5:-}" live
  if ! live="$(vault read -format=json "auth/kubernetes/role/$name" 2>/dev/null)"; then
    note_drift "Kubernetes auth role $name missing"
    return
  fi
  if jq -e --arg sa "$sa" --arg ns "$ns" --arg p "$policy" '.data
      | (.bound_service_account_names == [$sa])
        and (.bound_service_account_namespaces == [$ns])
        and (.token_policies == [$p])' <<<"$live" >/dev/null; then
    ok "Kubernetes auth role $name"
  else
    local expected="sa=$sa ns=$ns policy=$policy"
    [ -n "$ttl" ] && expected+=" ttl=$ttl"
    note_drift "Kubernetes auth role $name differs (expected $expected)"
  fi
}

check_aws_role() {
  local name="$1" file="$2" live expected
  if ! live="$(vault read -format=json "aws/roles/$name" 2>/dev/null)"; then
    note_drift "AWS role $name missing"
    return
  fi
  expected="$(yq -o=json '.' "$file" | jq -c '{
    credential_type: (.awsRole.credentialType // "iam_user"),
    policy_arns: .awsRole.policyArns,
    iam_tags: (.awsRole.tags // {})
  }')"
  if jq -e --argjson e "$expected" '.data as $d
      | ($d.credential_type == $e.credential_type)
        and (($d.policy_arns | sort) == ($e.policy_arns | sort))
        and ($d.iam_tags == $e.iam_tags)' <<<"$live" >/dev/null; then
    ok "AWS role $name"
  else
    note_drift "AWS role $name differs (expected $expected)"
  fi
}

check_oidc() {
  local role live expected
  role="$(boot '.oidc.role.name // ""')"
  [ -n "$role" ] || return 0
  if ! auth_exists oidc; then
    note_drift "auth oidc missing"
    return
  fi
  if ! live="$(vault read -format=json "auth/oidc/role/$role" 2>/dev/null)"; then
    note_drift "OIDC role $role missing"
    return
  fi
  expected="$(yq -o=json '.oidc.role' "$BOOTSTRAP" | jq -c '{
    user_claim: .userClaim,
    groups_claim: .groupsClaim,
    oidc_scopes: .scopes,
    redirects: (.redirectUris | sort)
  }')"
  if jq -e --argjson e "$expected" '.data as $d
      | ($d.user_claim == $e.user_claim)
        and ($d.groups_claim == $e.groups_claim)
        and (($d.oidc_scopes | sort) == ($e.oidc_scopes | sort))
        and (($d.allowed_redirect_uris | sort) == $e.redirects)' <<<"$live" >/dev/null; then
    ok "OIDC role $role"
  else
    note_drift "OIDC role $role differs from bootstrap.yaml"
  fi
}

check_groups() {
  local n idx name policies live
  n="$(boot '.identityGroups | length')"
  [ "$n" -gt 0 ] || return 0
  for idx in $(seq 0 $((n - 1))); do
    name="$(boot ".identityGroups[$idx].name")"
    policies="$(boot ".identityGroups[$idx].policies | sort | join(\",\")")"
    if ! live="$(vault read -format=json "identity/group/name/$name" 2>/dev/null)"; then
      note_drift "identity group $name missing"
      continue
    fi
    if [ "$(jq -r '.data.policies | sort | join(",")' <<<"$live")" = "$policies" ]; then
      ok "identity group $name"
    else
      note_drift "identity group $name policies differ (expected $policies)"
    fi
  done
}

# --- main ------------------------------------------------------------------

case "$MODE" in
  config) apply_config ;;
  kv)     apply_kv "$KV_DIR" ;;
  check)  check_config ;;
  *)      die "unknown mode: $MODE" ;;
esac
