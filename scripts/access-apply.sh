#!/usr/bin/env bash
# access-apply.sh - apply the declarative OpenBao access configuration in
# sites/<site>/clusters/<cluster>/wave-*/access/ to a live OpenBao instance.
#
# Modes:
#   config            (default) apply bootstrap.yaml, then every wave-*/access/*.yaml
#   kv <export-dir>   one-time KV import from a `vault kv get` export directory
#   --check           compare live policies/roles/mounts with the files, both
#                     directions; report drift and exit 1 if anything differs
#   --dry-run         print every command, change nothing
#   --skip-secrets    defer the two writes that need out-of-band credentials
#                     (aws/config/root and auth/oidc/config) and apply the rest
#
# Secrets are never stored in access/. They come from the environment:
#   BAO_AWS_ACCESS_KEY / BAO_AWS_SECRET_KEY     aws/config/root credentials
#   BAO_OIDC_CLIENT_ID / BAO_OIDC_CLIENT_SECRET Authentik OpenBao provider
#
# Auth for the CLI itself: BAO_TOKEN (or VAULT_TOKEN), else the CLI's default
# token file. Run against the published host after Phase 4, for example:
#   BAO_ADDR=https://openbao.indigo.dalmura.cloud BAO_TOKEN=... \
#     scripts/access-apply.sh config --dry-run
#
# Idempotent by design: policies, mounts, Kubernetes roles, AWS roles and OIDC
# config are upserts; identity groups use the /name/ endpoint and group aliases
# are looked up before creation. Nothing is ever deleted.
set -euo pipefail

SITE="${SITE:-indigo}"
CLUSTER="${CLUSTER:-dal-indigo-core-1}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WAVE_ROOT="$REPO_ROOT/sites/$SITE/clusters/$CLUSTER"

MODE="config"
DRY_RUN=0
CHECK=0
SKIP_SECRETS=0
KV_DIR=""

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    config|kv) MODE="$arg" ;;
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK=1; MODE="check" ;;
    --skip-secrets) SKIP_SECRETS=1 ;;
    -h|--help) usage; exit 0 ;;
    -*)
      printf 'unknown option: %s\n' "$arg" >&2
      exit 2
      ;;
    *)
      if [ "$MODE" = "kv" ]; then
        KV_DIR="$arg"
      else
        printf 'unexpected argument: %s\n' "$arg" >&2
        exit 2
      fi
      ;;
  esac
done

if [ "$MODE" = "kv" ] && [ -z "$KV_DIR" ]; then
  printf 'kv mode needs an export directory: access-apply.sh kv <dir>\n' >&2
  exit 2
fi

# --- CLI and address -------------------------------------------------------

if command -v bao >/dev/null 2>&1; then
  CLI="bao"
elif command -v vault >/dev/null 2>&1; then
  CLI="vault"
else
  printf 'need the bao (preferred) or vault CLI on PATH\n' >&2
  exit 1
fi

ADDR="${BAO_ADDR:-${VAULT_ADDR:-https://openbao.$SITE.dalmura.cloud}}"
export BAO_ADDR="$ADDR" VAULT_ADDR="$ADDR"
if [ -n "${BAO_TOKEN:-}" ]; then
  export VAULT_TOKEN="$BAO_TOKEN"
elif [ -n "${VAULT_TOKEN:-}" ]; then
  export BAO_TOKEN="$VAULT_TOKEN"
elif [ -s "$HOME/.openbao-token" ]; then
  export BAO_TOKEN VAULT_TOKEN
  BAO_TOKEN="$(cat "$HOME/.openbao-token")"
  VAULT_TOKEN="$BAO_TOKEN"
fi

if ! command -v jq >/dev/null 2>&1; then
  printf 'need jq on PATH\n' >&2
  exit 1
fi
if ! command -v yq >/dev/null 2>&1; then
  printf 'need yq (v4) on PATH\n' >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

say()   { printf '%s %s\n' "$1" "$2"; }
ok()    { say '[ok]   ' "$*"; }
skip()  { say '[skip] ' "$*"; }
warn()  { say '[warn] ' "$*" >&2; }
drift() { say '[drift]' "$*" >&2; }
die()   { say '[fail] ' "$*" >&2; exit 1; }

# run CMD... : execute, or print under --dry-run
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '+ %s\n' "$*"
    return 0
  fi
  "$@"
}

# read-only query used by --check and by existence tests (never dry-run)
q() { "$CLI" "$@"; }

mount_json()  { q secrets list -format=json 2>/dev/null || echo '{}'; }
auth_json()   { q auth list -format=json 2>/dev/null || echo '{}'; }

auth_exists() { auth_json | jq -e --arg p "$1/" 'has($p)' >/dev/null; }

policy_live() { q policy read "$1" 2>/dev/null || return 1; }

# fmt_policy FILE : canonical HCL on stdout, for whitespace-insensitive compares
fmt_policy() {
  local f="$1" tmp="$WORK/fmt.$$.$RANDOM.hcl"
  cp "$f" "$tmp"
  if q policy fmt "$tmp" >/dev/null 2>&1; then
    cat "$tmp"
  else
    sed -e 's/#.*$//' -e 's/[[:space:]]\{1,\}/ /g' -e 's/^ //' -e '/^$/d' "$tmp"
  fi
  rm -f "$tmp"
}

# --- shared apply helpers --------------------------------------------------

ensure_kv_mount() {
  local path="$1" version="$2"
  local info
  info="$(mount_json | jq -c --arg p "$path/" '.[$p] // empty')"
  if [ -n "$info" ]; then
    local type ver
    type="$(jq -r '.type' <<<"$info")"
    ver="$(jq -r '.options.version // "1"' <<<"$info")"
    if [ "$type" != "kv" ] || [ "$ver" != "$version" ]; then
      die "mount $path exists as $type v$ver, expected kv v$version"
    fi
    skip "mount $path (kv v$ver)"
    return 0
  fi
  run "$CLI" secrets enable -path="$path" -version="$version" kv
}

write_policy() {
  local name="$1" file="$2"
  run "$CLI" policy write "$name" "$file"
}

ensure_kubernetes_auth() {
  local host="$1" alias_src="$2"
  if auth_exists kubernetes; then
    skip "auth kubernetes (enabled)"
  else
    run "$CLI" auth enable kubernetes
  fi
  # disable_iss_validation is deliberately not sent: OpenBao 2.7 defaults it to
  # true for new mounts, matching the live Vault. See bootstrap.yaml.
  run "$CLI" write auth/kubernetes/config kubernetes_host="$host"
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
  run "$CLI" write "${args[@]}"
}

ensure_aws_role() {
  local name="$1" credential_type="$2" policy_arns="$3" tags="$4"
  local args=("aws/roles/$name" "credential_type=$credential_type")
  IFS=',' read -r -a arns <<<"$policy_arns"
  for arn in "${arns[@]}"; do
    args+=("policy_arns=$arn")
  done
  if [ -n "$tags" ]; then
    IFS=',' read -r -a pairs <<<"$tags"
    for pair in "${pairs[@]}"; do
      args+=("iam_tags=$pair")
    done
  fi
  run "$CLI" write "${args[@]}"
}

ensure_group() {
  local name="$1" policies="$2"
  run "$CLI" write "identity/group/name/$name" type=external policies="$policies"
}

# ensure_group_alias NAME ACCESSOR CANONICAL_ID
# Group aliases are create-only, so look one up by (name, mount accessor) first.
ensure_group_alias() {
  local name="$1" accessor="$2" canonical="$3" id
  for id in $(q list -format=json identity/group-alias/id 2>/dev/null | jq -r '.[]'); do
    if q read -format=json "identity/group-alias/id/$id" \
      | jq -e --arg n "$name" --arg a "$accessor" \
          '.data.name == $n and .data.mount_accessor == $a' >/dev/null; then
      skip "group alias $name (exists)"
      return 0
    fi
  done
  run "$CLI" write identity/group-alias \
    name="$name" mount_accessor="$accessor" canonical_id="$canonical"
}

# --- modes -----------------------------------------------------------------

apply_config() {
  local bootstrap="$WAVE_ROOT/wave-3/access/bootstrap.yaml"
  [ -f "$bootstrap" ] || die "missing $bootstrap"

  local site cluster
  site="$(yq -r '.site' "$bootstrap")"
  cluster="$(yq -r '.cluster' "$bootstrap")"
  [ "$site" = "$SITE" ] || warn "bootstrap site=$site but SITE=$SITE"
  [ "$cluster" = "$CLUSTER" ] || warn "bootstrap cluster=$cluster but CLUSTER=$CLUSTER"

  say '[plan] ' "site=$SITE cluster=$CLUSTER cli=$CLI addr=$ADDR mode=config dry_run=$DRY_RUN"

  # 1. KV mounts
  local mount version
  for mount in $(yq -r '.mounts | keys[]' "$bootstrap"); do
    version="$(yq -r ".mounts.\"$mount\".version" "$bootstrap")"
    ensure_kv_mount "$mount" "$version"
  done

  # 2. User policies
  local policy_file
  for policy_file in "$WAVE_ROOT"/wave-3/access/policies/*.hcl; do
    [ -f "$policy_file" ] || continue
    write_policy "$(basename "$policy_file" .hcl)" "$policy_file"
  done

  # 3. Kubernetes auth
  local k8s_host audience alias_src
  k8s_host="$(yq -r '.kubernetesAuth.host' "$bootstrap")"
  audience="$(yq -r '.kubernetesAuth.defaultAudience' "$bootstrap")"
  alias_src="$(yq -r '.kubernetesAuth.aliasNameSource // ""' "$bootstrap")"
  ensure_kubernetes_auth "$k8s_host" "$alias_src"

  # 4. AWS engine
  local aws_path aws_region aws_tmpl
  aws_path="$(yq -r '.aws.path // ""' "$bootstrap")"
  if [ -n "$aws_path" ]; then
    if mount_json | jq -e --arg p "$aws_path/" 'has($p)' >/dev/null; then
      skip "mount $aws_path (enabled)"
    else
      run "$CLI" secrets enable -path="$aws_path" aws
    fi
    aws_region="$(yq -r '.aws.region' "$bootstrap")"
    aws_tmpl="$(yq -r '.aws.usernameTemplate' "$bootstrap")"
    if [ -n "${BAO_AWS_ACCESS_KEY:-}" ] && [ -n "${BAO_AWS_SECRET_KEY:-}" ]; then
      run "$CLI" write "$aws_path/config/root" \
        access_key="$BAO_AWS_ACCESS_KEY" secret_key="$BAO_AWS_SECRET_KEY" \
        region="$aws_region" username_template="$aws_tmpl"
    elif q read -format=json "$aws_path/config/root" >/dev/null 2>&1; then
      skip "$aws_path/config/root (already configured, env not set)"
    elif [ "$SKIP_SECRETS" = 1 ]; then
      say '[defer]' "$aws_path/config/root (BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY not set)"
    else
      die "$aws_path/config/root is unset and BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY are not set"
    fi
  fi

  # 5. OIDC
  local oidc_disc oidc_role oidc_user_claim oidc_groups_claim oidc_scopes
  oidc_disc="$(yq -r '.oidc.discoveryUrl // ""' "$bootstrap")"
  if [ -n "$oidc_disc" ]; then
    if auth_exists oidc; then
      skip "auth oidc (enabled)"
    else
      run "$CLI" auth enable oidc
    fi
    local oidc_client_id="${BAO_OIDC_CLIENT_ID:-}" oidc_client_secret="${BAO_OIDC_CLIENT_SECRET:-}"
    if [ -n "$oidc_client_id" ] && [ -n "$oidc_client_secret" ]; then
      run "$CLI" write auth/oidc/config \
        oidc_discovery_url="$oidc_disc" \
        oidc_client_id="$oidc_client_id" \
        oidc_client_secret="$oidc_client_secret" \
        default_role="$(yq -r '.oidc.defaultRole' "$bootstrap")"
    elif q read -format=json auth/oidc/config >/dev/null 2>&1; then
      skip "auth/oidc/config (already configured, env not set)"
    elif [ "$SKIP_SECRETS" = 1 ]; then
      say '[defer]' "auth/oidc/config (BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET not set)"
    else
      die "auth/oidc/config is unset and BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET are not set"
    fi

    oidc_role="$(yq -r '.oidc.role.name' "$bootstrap")"
    oidc_user_claim="$(yq -r '.oidc.role.userClaim' "$bootstrap")"
    oidc_groups_claim="$(yq -r '.oidc.role.groupsClaim' "$bootstrap")"
    oidc_scopes="$(yq -r '.oidc.role.scopes | join(",")' "$bootstrap")"
    run "$CLI" write "auth/oidc/role/$oidc_role" \
      role_type=oidc \
      allowed_redirect_uris="$(yq -r '.oidc.role.redirectUris | join(",")' "$bootstrap")" \
      user_claim="$oidc_user_claim" \
      groups_claim="$oidc_groups_claim" \
      oidc_scopes="$oidc_scopes"
  fi

  # 6. Identity groups + aliases
  local group_count accessor group_name policies group_id
  group_count="$(yq -r '.identityGroups | length' "$bootstrap")"
  if [ "$group_count" != "0" ]; then
    accessor="$(auth_json | jq -r '."oidc/".accessor // empty')"
    if [ -z "$accessor" ]; then
      if [ "$DRY_RUN" = 1 ]; then
        accessor="<new oidc accessor>"
      else
        die "oidc auth mount not found; cannot create group aliases"
      fi
    fi
    for idx in $(seq 0 $((group_count - 1))); do
      group_name="$(yq -r ".identityGroups[$idx].name" "$bootstrap")"
      policies="$(yq -r ".identityGroups[$idx].policies | join(\",\")" "$bootstrap")"
      ensure_group "$group_name" "$policies"
      if [ "$DRY_RUN" = 1 ]; then
        printf '+ %s\n' "$CLI write identity/group-alias name=$group_name mount_accessor=$accessor canonical_id=<id of $group_name>"
        continue
      fi
      group_id="$(q read -format=json "identity/group/name/$group_name" | jq -r '.data.id')"
      ensure_group_alias "$group_name" "$accessor" "$group_id"
    done
  fi

  # 7. Snapshot role (used by the raft-snapshot sidecar)
  local snap_policy snap_role snap_ns snap_sa snap_ttl
  snap_policy="$(yq -r '.snapshot.policyName // ""' "$bootstrap")"
  if [ -n "$snap_policy" ]; then
    yq -r '.snapshot.policy' "$bootstrap" >"$WORK/snapshot.hcl"
    write_policy "$snap_policy" "$WORK/snapshot.hcl"
    snap_role="$(yq -r '.snapshot.roleName' "$bootstrap")"
    snap_ns="$(yq -r '.snapshot.namespace' "$bootstrap")"
    snap_sa="$(yq -r '.snapshot.serviceAccount' "$bootstrap")"
    snap_ttl="$(yq -r '.snapshot.ttl' "$bootstrap")"
    ensure_k8s_role "$snap_role" "$snap_sa" "$snap_ns" "$snap_policy" "$audience" "$snap_ttl" "$alias_src"
  fi

  # 8. Per-application access, in wave order
  local file wave
  for wave in $(ls -d "$WAVE_ROOT"/wave-*/access 2>/dev/null | sort -V); do
    case "$wave" in
      */wave-3/access) continue ;; # bootstrap is wave-3
    esac
    for file in "$wave"/*.yaml; do
      [ -f "$file" ] || continue
      apply_app_file "$file" "$audience" "$alias_src"
    done
  done

  ok "config applied"
}

apply_app_file() {
  local file="$1" audience="$2" alias_src="$3"
  local app ns sa policy_name ttl policy_text
  app="$(yq -r '.app // ""' "$file")"
  ns="$(yq -r '.namespace' "$file")"
  sa="$(yq -r '.serviceAccount' "$file")"
  ttl="$(yq -r '.ttl // "24h"' "$file")"
  policy_name="$(yq -r '.policyName // ""' "$file")"
  [ -n "$policy_name" ] || policy_name="workload-reader-${app}-secrets"
  [ -n "$app" ] || die "$file: missing app"
  [ -n "$ns" ] || die "$file: missing namespace"
  [ -n "$sa" ] || die "$file: missing serviceAccount"

  policy_text="$(yq -r '.policy' "$file")"
  printf '%s\n' "$policy_text" >"$WORK/$app.hcl"
  write_policy "$policy_name" "$WORK/$app.hcl"
  ensure_k8s_role "$policy_name" "$sa" "$ns" "$policy_name" "$audience" "$ttl" "$alias_src"

  local aws_name aws_type aws_arns aws_tags
  aws_name="$(yq -r '.awsRole.name // ""' "$file")"
  if [ -n "$aws_name" ]; then
    aws_type="$(yq -r '.awsRole.credentialType // "iam_user"' "$file")"
    aws_arns="$(yq -r '.awsRole.policyArns | join(",")' "$file")"
    aws_tags="$(yq -r '.awsRole.tags // {} | to_entries | map("\(.key)=\(.value)") | join(",")' "$file")"
    ensure_aws_role "$aws_name" "$aws_type" "$aws_arns" "$aws_tags"
  fi
}

apply_kv() {
  local dir="$1" mount
  [ -d "$dir" ] || die "no such directory: $dir"
  local bootstrap="$WAVE_ROOT/wave-3/access/bootstrap.yaml"
  say '[plan] ' "kv import from $dir (dry_run=$DRY_RUN)"
  for mount in public site site-sensitive; do
    [ -d "$dir/$mount" ] || continue
    ensure_kv_mount "$mount" 2
    while IFS= read -r -d '' file; do
      local rel="${file#"$dir/$mount/"}"
      rel="${rel%.json}"
      run "$CLI" kv put "$mount/$rel" "@$file"
    done < <(find "$dir/$mount" -name '*.json' -print0 | sort -z)
  done
  ok "kv imported"
}

# --- check -----------------------------------------------------------------

CHECK_FAIL=0
note_drift() { drift "$1"; CHECK_FAIL=1; }

check_config() {
  local bootstrap="$WAVE_ROOT/wave-3/access/bootstrap.yaml"
  say '[plan] ' "check site=$SITE cluster=$CLUSTER cli=$CLI addr=$ADDR"
  declare -A declared_policies=() declared_k8s=() declared_aws=()

  local mount version info
  for mount in $(yq -r '.mounts | keys[]' "$bootstrap"); do
    version="$(yq -r ".mounts.\"$mount\".version" "$bootstrap")"
    info="$(mount_json | jq -c --arg p "$mount/" '.[$p] // empty')"
    if [ -z "$info" ]; then
      note_drift "mount $mount missing"
    elif [ "$(jq -r '.type' <<<"$info")" != "kv" ] || [ "$(jq -r '.options.version // "1"' <<<"$info")" != "$version" ]; then
      note_drift "mount $mount is $(jq -r '.type' <<<"$info") v$(jq -r '.options.version // "1"' <<<"$info"), expected kv v$version"
    else
      ok "mount $mount"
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
  aws_path="$(yq -r '.aws.path // ""' "$bootstrap")"
  if [ -n "$aws_path" ]; then
    if q read -format=json "$aws_path/config/root" >/dev/null 2>&1; then
      ok "$aws_path/config/root"
    else
      note_drift "$aws_path/config/root unset (needs BAO_AWS_ACCESS_KEY/BAO_AWS_SECRET_KEY)"
    fi
  fi
  if [ -n "$(yq -r '.oidc.discoveryUrl // ""' "$bootstrap")" ]; then
    if q read -format=json auth/oidc/config >/dev/null 2>&1; then
      ok "auth/oidc/config"
    else
      note_drift "auth/oidc/config unset (needs BAO_OIDC_CLIENT_ID/BAO_OIDC_CLIENT_SECRET)"
    fi
  fi

  local file app policy_name wave
  for wave in $(ls -d "$WAVE_ROOT"/wave-*/access 2>/dev/null | sort -V); do
    case "$wave" in
      */wave-3/access) continue ;; # bootstrap only
    esac
    for file in "$wave"/*.yaml; do
      [ -f "$file" ] || continue
      app="$(yq -r '.app // ""' "$file")"
      policy_name="$(yq -r '.policyName // ""' "$file")"
      [ -n "$policy_name" ] || policy_name="workload-reader-${app}-secrets"
      declared_policies["$policy_name"]=1
      yq -r '.policy' "$file" >"$WORK/check-$app.hcl"
      check_policy "$policy_name" "$WORK/check-$app.hcl"
      declared_k8s["$policy_name"]=1
      check_k8s_role "$policy_name" "$file"
      local aws_name
      aws_name="$(yq -r '.awsRole.name // ""' "$file")"
      if [ -n "$aws_name" ]; then
        declared_aws["$aws_name"]=1
        check_aws_role "$aws_name" "$file"
      fi
    done
  done

  local snap_policy
  snap_policy="$(yq -r '.snapshot.policyName // ""' "$bootstrap")"
  if [ -n "$snap_policy" ]; then
    declared_policies["$snap_policy"]=1
    yq -r '.snapshot.policy' "$bootstrap" >"$WORK/check-snapshot.hcl"
    check_policy "$snap_policy" "$WORK/check-snapshot.hcl"
    declared_k8s["$(yq -r '.snapshot.roleName' "$bootstrap")"]=1
    check_snapshot_role "$bootstrap"
  fi

  # Orphans: live config with no file. Reported, never deleted.
  local live
  for live in $(q policy list -format=json | jq -r '.[]'); do
    case "$live" in root|default|default-ceiling) continue ;; esac
    if [ -z "${declared_policies[$live]:-}" ]; then
      note_drift "orphan policy $live (live only, not in access/)"
    fi
  done
  for live in $(q list -format=json auth/kubernetes/role 2>/dev/null | jq -r '.[]'); do
    if [ -z "${declared_k8s[$live]:-}" ]; then
      note_drift "orphan Kubernetes auth role $live (live only)"
    fi
  done
  for live in $(q list -format=json aws/roles 2>/dev/null | jq -r '.[]'); do
    if [ -z "${declared_aws[$live]:-}" ]; then
      note_drift "orphan AWS role $live (live only)"
    fi
  done

  check_oidc "$bootstrap"
  check_groups "$bootstrap"

  if [ "$CHECK_FAIL" = 0 ]; then
    ok "no drift"
  else
    say '[fail] ' "drift detected"
    exit 1
  fi
}

check_policy() {
  local name="$1" file="$2"
  if ! policy_live "$name" >"$WORK/live-$name.hcl" 2>/dev/null; then
    note_drift "policy $name missing"
    return
  fi
  if diff -q <(fmt_policy "$file") <(fmt_policy "$WORK/live-$name.hcl") >/dev/null; then
    ok "policy $name"
  else
    note_drift "policy $name differs from $file"
    diff -u <(fmt_policy "$file") <(fmt_policy "$WORK/live-$name.hcl") | sed 's/^/       /' >&2 || true
  fi
}

check_k8s_role() {
  local name="$1" file="$2"
  local live sa ns policy ttl audience
  live="$(q read -format=json "auth/kubernetes/role/$name" 2>/dev/null)" || {
    note_drift "Kubernetes auth role $name missing"; return; }
  sa="$(yq -r '.serviceAccount' "$file")"
  ns="$(yq -r '.namespace' "$file")"
  policy="$(yq -r '.policyName // ""' "$file")"
  [ -n "$policy" ] || policy="workload-reader-$(yq -r '.app' "$file")-secrets"
  ttl="$(yq -r '.ttl // "24h"' "$file")"
  local d
  d="$(jq -c --arg sa "$sa" --arg ns "$ns" --arg p "$policy" '.data as $d
    | {ok: (($d.bound_service_account_names == [$sa])
        and ($d.bound_service_account_namespaces == [$ns])
        and ($d.token_policies == [$p]))}' <<<"$live")"
  if [ "$(jq -r '.ok' <<<"$d")" = "true" ]; then
    ok "Kubernetes auth role $name"
  else
    note_drift "Kubernetes auth role $name differs (expected sa=$sa ns=$ns policy=$policy ttl=$ttl)"
  fi
}

check_snapshot_role() {
  local bootstrap="$1"
  local name ns sa policy live
  name="$(yq -r '.snapshot.roleName' "$bootstrap")"
  ns="$(yq -r '.snapshot.namespace' "$bootstrap")"
  sa="$(yq -r '.snapshot.serviceAccount' "$bootstrap")"
  policy="$(yq -r '.snapshot.policyName' "$bootstrap")"
  live="$(q read -format=json "auth/kubernetes/role/$name" 2>/dev/null)" || {
    note_drift "Kubernetes auth role $name missing"; return; }
  if jq -e --arg sa "$sa" --arg ns "$ns" --arg p "$policy" '.data
      | (.bound_service_account_names == [$sa])
        and (.bound_service_account_namespaces == [$ns])
        and (.token_policies == [$p])' <<<"$live" >/dev/null; then
    ok "Kubernetes auth role $name"
  else
    note_drift "Kubernetes auth role $name differs (expected sa=$sa ns=$ns policy=$policy)"
  fi
}

check_aws_role() {
  local name="$1" file="$2"
  local live expected
  live="$(q read -format=json "aws/roles/$name" 2>/dev/null)" || {
    note_drift "AWS role $name missing"; return; }
  expected="$(yq -o=json '.' "$file" | jq -c '{credential_type: (.awsRole.credentialType // "iam_user"),
      policy_arns: .awsRole.policyArns, iam_tags: (.awsRole.tags // {})}')"
  local d
  d="$(jq -c --argjson e "$expected" '.data as $d
    | {ok: ($d.credential_type == $e.credential_type
        and (($d.policy_arns | sort) == ($e.policy_arns | sort))
        and ($d.iam_tags == $e.iam_tags))}' <<<"$live")"
  if [ "$(jq -r '.ok' <<<"$d")" = "true" ]; then
    ok "AWS role $name"
  else
    note_drift "AWS role $name differs (expected $expected)"
  fi
}

check_oidc() {
  local bootstrap="$1" role live expected
  role="$(yq -r '.oidc.role.name // ""' "$bootstrap")"
  [ -n "$role" ] || return 0
  if ! auth_exists oidc; then
    note_drift "auth oidc missing"
    return
  fi
  live="$(q read -format=json "auth/oidc/role/$role" 2>/dev/null)" || {
    note_drift "OIDC role $role missing"; return; }
  expected="$(yq -o=json '.oidc.role' "$bootstrap" \
    | jq -c '{user_claim: .userClaim, groups_claim: .groupsClaim,
        oidc_scopes: .scopes, redirects: (.redirectUris | sort)}')"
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
  local bootstrap="$1" n idx name policies live
  n="$(yq -r '.identityGroups | length' "$bootstrap")"
  [ "$n" -gt 0 ] || return 0
  for idx in $(seq 0 $((n - 1))); do
    name="$(yq -r ".identityGroups[$idx].name" "$bootstrap")"
    policies="$(yq -r ".identityGroups[$idx].policies | sort | join(\",\")" "$bootstrap")"
    if ! live="$(q read -format=json "identity/group/name/$name" 2>/dev/null)"; then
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
