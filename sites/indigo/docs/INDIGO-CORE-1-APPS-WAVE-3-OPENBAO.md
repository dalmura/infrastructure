# Provision OpenBao for dal-indigo-core-1

OpenBao replaced HashiCorp Vault on Indigo in December 2026. Every workload reads its secrets
from OpenBao via External Secrets Operator (ESO); the old Vault instance has been decommissioned.

The platform configuration is code: `wave-3/access/bootstrap.yaml`,
`wave-3/access/policies/*.hcl` and `wave-{4,5,6}/access/<app>.yaml`, applied with
`scripts/access-apply.sh`. This document covers the deployment, day-to-day operation, and -
most importantly - **recovery**, because the failure modes are not the same as Vault's.

We assume you have followed:
* [`dal-indigo-core-1` Apps - Wave 3](INDIGO-CORE-1-APPS-WAVE-3.md)
* [`dal-indigo-core-1` Apps - Wave 3 - Authentik](INDIGO-CORE-1-APPS-WAVE-3-AUTHENTIK.md)

and that you can reach `https://openbao.indigo.dalmura.cloud` on the private ingress.

## What is deployed

| Item | Value |
|---|---|
| ArgoCD app | `openbao`, wave-3, chart `openbao/openbao` `0.30.8`, image `quay.io/openbao/openbao:2.7.3` |
| Namespace / StatefulSet | `openbao` / `openbao` (single replica) |
| Service | `openbao.openbao.svc.cluster.local:8200` (plus `-internal`, `-active`, `-standby`, `-ui`) |
| Ingress | `https://openbao.indigo.dalmura.cloud` → `openbao:8200`, `ingress-private`, cert `openbao-cert` via ingress-shim |
| Storage | `storage "raft"`, one voter, PVC `data-openbao-0` 10Gi on `cluster-regular` |
| Seal | `seal "static"` (auto-unseal), key id `indigo-core-1-2026-12` |
| AWS engine | external plugin from OCI (`openbao-plugin-secrets-aws v0.3.3`, digest-pinned) |
| Backups | Raft snapshot sidecar → `/openbao/data/snapshots`, rides the daily Longhorn backup |

There is **no CiliumNetworkPolicy in the `openbao` namespace**, deliberately: the pod needs
egress to `ghcr.io` (plugin download) and to Authentik (OIDC discovery), and any policy that
selected the pod would flip it to default-deny.

## Initial setup (only needed for a rebuild)

The seal type is fixed at initialisation. The SealedSecret `openbao/openbao-static-seal` holds
a 32-byte key (base64) exposed as `BAO_STATIC_SEAL_KEY`; `values.yaml` pins
`current_key_id = "indigo-core-1-2026-12"`.

```bash
# after the Application has synced and openbao-0 is Running (sealed, uninitialised)
kubectl --kubeconfig sites/indigo/kubeconfigs/dal-indigo-core-1 -n openbao \
  exec -it openbao-0 -c openbao -- \
  bao operator init -recovery-shares=3 -recovery-threshold=2
```

Because the seal is `static`, the node unseals itself immediately after init. `bao status`
then shows `Seal Type static`, `Recovery Seal Type shamir`, `Sealed false`. Write the root
token and the three recovery keys to the password manager; see [Recovery](#recovery).

The chart's `updateStrategyType` is `RollingUpdate` on purpose (Vault's default `OnDelete`
is why its pod silently ran an old image for months). A values change rolls OpenBao, which is
safe: the new pod auto-unseals.

## Access configuration (the normal workflow)

`access/` never holds secret material - only policies and auth bindings. KV values are written
separately.

```bash
# one-time token for the CLI; the script reads this file
umask 077 && printf '%s' '<root token>' > ~/.vault-token

# apply bootstrap.yaml then every wave-*/access/*.yaml in wave order
scripts/access-apply.sh config --dry-run     # review the commands
scripts/access-apply.sh config

# compare live OpenBao against the files, both directions
scripts/access-apply.sh --check              # exits 1 on drift, prints orphans
```

* `config` is idempotent (policies, mounts, roles, OIDC role, groups are upserts; group aliases
  are looked up before creation).
* `--skip-secrets` defers the only two writes that need out-of-band credentials:
  `aws/config/root` (`BAO_AWS_ACCESS_KEY`/`BAO_AWS_SECRET_KEY`) and `auth/oidc/config`
  (`BAO_OIDC_CLIENT_ID`/`BAO_OIDC_CLIENT_SECRET`).
* `kv <dir>` imports a KV export tree (`<dir>/<engine>/wave-N/<app>/<secret>.json`).
* `--check` compares policies through `policy fmt`, so formatting does not report as drift.
  It reports deletions but never applies them.

**Address and token variables:** the `bao` CLI reads `BAO_ADDR` and falls back to
`VAULT_ADDR`; the HashiCorp `vault` CLI reads only `VAULT_ADDR` (it ignores `BAO_ADDR`).
Export `VAULT_ADDR` when either CLI might be used, or both - which is what this script does.
Tokens follow the same rule (`BAO_TOKEN`/`VAULT_TOKEN`).

To add an application: create `wave-N/access/<app>.yaml` (see the
`vault-workload-secrets` skill), run `scripts/access-apply.sh config`, then add the
`SecretStore`/`ExternalSecret` to the overlay.

## Secrets layout

KV v2 mounts `public`, `site`, `site-sensitive`; paths are
`<engine>/data/wave-<N>/<app>/<secret-name>`. Read them with
`bao kv get site/wave-5/tandoor/config` (the CLI adds `data`; ESO paths omit it).

```bash
# write / rotate a value
bao kv put site/wave-5/<app>/config @/tmp/secret.json

# history and rollback (KV v2)
bao kv metadata get site/wave-5/<app>/config
bao kv rollback -version=<n> site/wave-5/<app>/config
```

## Kubernetes auth and AWS roles

* Mount `kubernetes`, `kubernetes_host=https://192.168.77.2:6443/`, audience
  `https://192.168.77.2:6443/`. `disable_iss_validation` is **not set**: OpenBao 2.7 defaults
  it to `true` for new mounts, which matches the old Vault, and the flag is deprecated.
* Roles are `workload-reader-<app>-secrets` (TTL 24h) or the older
  `workload-reader-vma`/`workload-reader-tailscale`; the six IAM-vending apps use 31d.
* AWS: `bao secrets enable -path=aws aws` (the plugin's catalog name is the block label
  `aws`). Roles are `<app>-db-backup`, `credential_type=iam_user`, policy
  `arn:aws:iam::678501865904:policy/dal-indigo-iam-vended-permissions`, tags
  `domain/site/app/role`. `aws/config/root` uses the `dal-indigo-iam-vendor` user from the
  `dalmura/network` repo; `aws/config/lease` is unset (768h defaults).
* Do not run `aws/config/rotate-root` unless you intend to invalidate the vendor key
  everywhere - it cannot be read back.

## OIDC login

* Authentik application `OpenBao` (slug `openbao`), discovery
  `https://auth.indigo.dalmura.cloud/application/o/openbao/`, role `default`,
  claims `preferred_username`/`roles`, scopes `openid,profile,email,entitlements`.
* Redirect URIs are **strict** and include the literal `/ui/vault/` path OpenBao's UI uses:
  `/ui/vault/auth/oidc/oidc/callback`, `/oidc/callback`, `http://localhost:8250/oidc/callback`.
* Entitlements `administrator`/`power-user`/`basic-user` map to Authentik groups and to the
  identity groups in `bootstrap.yaml`; the group-alias names must match exactly.

**The UI login needs `Cross-Origin-Opener-Policy: unsafe-none` on the Authentik ingress**
(`wave-3/overlays/authentik/middleware-csp.yaml`). The UI opens a popup and hands the token
back with `window.opener.postMessage`; any stricter COOP value - including
`same-origin-allow-popups` - severs `window.opener` and the login dies on the callback with
`can't access property "postMessage", window.opener is null`, after Authentik has already
succeeded. If the UI is broken but the CLI works, check that header first.

```bash
# CLI login, no popup (localhost:8250 callback)
export VAULT_ADDR=https://openbao.indigo.dalmura.cloud
vault login -method=oidc
```

If OIDC is unavailable, the UI and CLI accept the root token as `Method: Token`.

## Backups

Two layers, deliberately independent of S3 credentials on the pod:

1. **Raft snapshot sidecar** in the OpenBao pod, every 6 hours, keeping 14 files (~3.5 days)
   in `/openbao/data/snapshots`. It logs in with the pod's service account via the `snapshot`
   role (policy `openbao-snapshot`, read on `sys/storage/raft/snapshot`). A snapshot contains
   KV data and metadata, policies, auth mounts/roles, AWS config/roles and identity groups -
   it restores into a *fresh* OpenBao, which the disk image cannot give you.
2. **Longhorn** `daily-default-backup` at **17:00 UTC, retain 1**, uploading `data-openbao-0`
   to `dal-site-backups`. The StorageClass carries the recurring-job selector, so the volume
   is labelled automatically.

Longhorn keeps only one backup, so the on-volume snapshot files are the day-to-day history;
the Longhorn copy is the off-cluster disaster copy and always contains whichever snapshots
existed at 17:00.

The sidecar's 6-hour clock is anchored to pod start, not to the backup time. After a restart
at, say, 11:49 the snapshots land at 17:49/23:49/05:49, so the 17:00 backup carries the 11:49
snapshot (up to ~6h old). That is still consistent; if you want one immediately before the
backup, make the loop sleep until ~16:00 UTC instead of a fixed 6h.

Manual snapshot (root token), and pulling it off-cluster:

```bash
K="kubectl --kubeconfig sites/indigo/kubeconfigs/dal-indigo-core-1"
$K -n openbao exec openbao-0 -c openbao -- \
  sh -c 'BAO_ADDR=http://127.0.0.1:8200 bao operator raft snapshot save /tmp/manual.snap'
$K -n openbao exec openbao-0 -c openbao -- cat /tmp/manual.snap > ./openbao-manual.snap
```

## Recovery

### What is in the password manager

Everything below must exist in **two places**: the password manager and (for the sealed
material) git. Losing the right combination is unrecoverable, so keep this list accurate.

| Entry | Contents | Why it matters |
|---|---|---|
| `openbao — dal-indigo-core-1` | **static seal key** (44-character base64) **and key id `indigo-core-1-2026-12`** | Decrypts the barrier: the data volume and every Raft snapshot. Without it OpenBao data is gone. |
| `openbao — dal-indigo-core-1` | **initial root token** | Break-glass API access; needed for `generate-root`, snapshot restore and `access-apply.sh`. |
| `openbao — dal-indigo-core-1` | **recovery key 1/2/3** (3 shares, threshold 2) | Only used for `operator generate-root`. They are *not* daily unseal keys - the static seal unseals itself. |
| `sealed-secrets controller keys — dal-indigo-core-1` | export of all active keys (`kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key=active -o yaml`) | Decrypt every `SealedSecret` in git, including `openbao-static-seal`. Re-export after each ~monthly rotation. |

The seal key entry must include the key id: a future rotation pairs a new
`current_key_id`/`current_key` with `previous_key_id`/`previous_key`, and a key without its id
is a puzzle.

### Scenario A - pod restarted, node rebooted, or chart rolled

Nothing to do. The static seal reads `BAO_STATIC_SEAL_KEY` from the SealedSecret and unseals
on start. Verify:

```bash
K="kubectl --kubeconfig sites/indigo/kubeconfigs/dal-indigo-core-1"
$K -n openbao get pod openbao-0
$K -n openbao exec openbao-0 -c openbao -- sh -c 'BAO_ADDR=http://127.0.0.1:8200 bao status'
```

If it is sealed, the *secret* is the problem (`$K -n openbao get secret openbao-static-seal`,
and the container's `BAO_STATIC_SEAL_KEY`), not a missing Shamir quorum. Do **not** try
`bao operator unseal` with the recovery keys - that is not how this seal works.

### Scenario B - lost or leaked root token

Generate a new root token with any two of the three recovery keys:

```bash
export BAO_ADDR=https://openbao.indigo.dalmura.cloud
bao operator generate-root -init          # note the Nonce and OTP
bao operator generate-root -nonce=<nonce> # paste recovery key 1
bao operator generate-root -nonce=<nonce> # paste recovery key 2 -> Encoded Token
bao operator generate-root -decode=<encoded> -otp=<otp>
```

Some CLI versions print the decoded token directly instead of an encoded one; if `-decode` is
rejected, the token was already shown.

Store the result, then revoke the old root token (`bao token revoke <token>`) if it is still
valid.

### Scenario C - a secret was deleted or overwritten

Prefer KV v2 history over a restore: `bao kv metadata get`, then `bao kv undelete` or
`bao kv rollback -version=<n>`. A full snapshot restore replaces *everything* since the
snapshot, so it is the last resort.

### Scenario D - full rebuild (cluster lost)

Order matters; the seal key and the snapshot must be available before you start.

1. **Restore the sealed-secrets controller keys** (file from the password manager) as Secrets
   in `kube-system`, labelled `sealedsecrets.bitnami.com/sealed-secrets-key=active`, then
   restart the controller. Without this, `static-seal.sealed.yaml` will not decrypt because
   the rebuilt controller generated a new keypair.
2. **Deploy OpenBao** (`argocd app sync openbao`). The pod starts, decrypts the SealedSecret
   and auto-unseals. If you do *not* have the controller keys, create the Secret by hand from
   the password-manager seal key before the pod starts:
   ```bash
   kubectl -n openbao create secret generic openbao-static-seal \
     --from-file=seal-key=<key from password manager>
   ```
3. **Restore the newest Raft snapshot.** Recover the file from the Longhorn backup (restore
   the volume to a new PVC, mount it in a throwaway pod, `cat` the `.snap`), or from any
   off-cluster copy. Then, with a root token:
   ```bash
   $K -n openbao exec -i openbao-0 -c openbao -- sh -c 'cat > /tmp/restore.snap' < ./openbao-manual.snap
   $K -n openbao exec openbao-0 -c openbao -- \
     sh -c 'BAO_ADDR=http://127.0.0.1:8200 bao operator raft snapshot restore -force /tmp/restore.snap'
   ```
   (`cat` over `kubectl exec` rather than `kubectl cp`, which needs `tar` in the image.)
   The snapshot carries its own policies/roles/groups, so the cluster is usable immediately.
4. **Repoint consumers** (`server: http://openbao.openbao.svc.cluster.local:8200`), then
   `scripts/access-apply.sh --check` should report no drift. Revoke stale AWS leases.

The restore needs the *same* static seal key: snapshots are encrypted under the barrier key.

### Scenario E - seal key lost

The data volume and every snapshot are unreadable. There is no recovery; the only path is a
fresh instance plus re-writing secrets from their sources. This is why the key lives in the
password manager and why the key id is stored with it.

### Scenario F - controller keys lost, seal key kept

OpenBao itself is fine (step 2 above creates the Secret by hand). The other SealedSecrets in
git (`cert-manager` Route53, `external-dns`, `longhorn` S3, the three `authentik` secrets, the
Traefik and obsidian-mcp tokens) must be re-issued from their sources and re-sealed against
the new controller.

### Drill it

At least once, restore the newest snapshot into a scratch namespace with the same seal key and
confirm the KV count, policies and roles. That is the only way to know the backups work; a
successful upload is not a successful restore.

## Everyday tasks

| Task | Command |
|---|---|
| Check health | `bao status`; `kubectl -n openbao get pod` |
| Check config drift | `scripts/access-apply.sh --check` |
| List / prune snapshots | `kubectl -n openbao exec openbao-0 -c openbao -- ls -l /openbao/data/snapshots` |
| Rotate a secret | `bao kv put <path> @file`, wait for the ExternalSecret refresh (or force it) |
| Force an ExternalSecret | `kubectl -n <ns> annotate externalsecret <name> force-sync="$(date +%s)" --overwrite` |
| Vend a DB user | `bao read aws/creds/<app>-db-backup`; revoke with `bao lease revoke <lease_id>` |

## Gotchas worth remembering

* **`bao login -method=kubernetes` prompts for a JWT** instead of reading the mounted service
  account token. In a sidecar it fails silently (`file descriptor 0 is not a terminal`). Pass
  `jwt="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"`.
* **`force-sync` cannot stick on ExternalSecrets generated by a `ClusterExternalSecret`.**
  The CES controller owns them and reverts out-of-band annotations within seconds; they take
  the change on their next periodic refresh (1h). `crowdsec-bouncer` is one of these.
* **`VaultDynamicSecret` consumers refresh every 672h.** Changing a generator's `server:`
  does nothing for 28 days; force the consuming ExternalSecret after the switch - otherwise
  the cutover silently looks done while the app still uses the old server.
* **ESO vends twice per generator refresh**, leaving one orphaned IAM user per app that
  expires with its lease (~32 days). Expect roughly two users per role in AWS; revoke the
  older lease when tidying. `lease revoke` is asynchronous ("operations queued").
* **`vault login`/`bao login` writes `~/.vault-token`.** An OpenBao OIDC login silently
  overwrites a root token stored there. `access-apply.sh` reads `~/.vault-token`; keep the
  root token in the password manager or pass `BAO_TOKEN` during interactive logins.
* **The snapshot cadence follows the pod, not the backup** (see Backups).
* **`plugin_download_behavior = "fail"`** means OpenBao will not start if `ghcr.io` is
  unreachable. The plugin (~25 MB) is re-fetched into an `emptyDir` on every pod start. Switch
  to `"warn"` plus an alert if availability matters more than failing loudly.
* **A detached Longhorn volume cannot be snapshotted** ("snapshot <nil> is invalid"). If you
  must, attach it with the frontend disabled by setting `spec.nodeID` on the volume, snapshot,
  then clear it.
* **`kubectl get backup` is ambiguous** (Longhorn and CloudNativePG both register it). Use
  `backups.postgresql.cnpg.io`.
* **Do not declare a `Certificate`** for the OpenBao ingress: the `cert-manager.io/cluster-issuer`
  annotation creates `openbao-cert` through ingress-shim, and two owners fight.
* **The UI path still says `/ui/vault/...`** even though the product is OpenBao. Redirect URIs
  must match that, not `/ui/openbao/`.
* **`identity/group-alias` is create-only.** The applier looks one up by
  `(name, mount_accessor)` before creating; a rename means deleting the old alias.
* **`disable_iss_validation` is deprecated** and defaults to true on new mounts - do not set it.
