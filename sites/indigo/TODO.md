# Feature Bucket List

Stuff to eventually get around to.

* Validate Backup & Restore Strategy
  * Longhorn
  * CloudNativePG
  * Create example apps in wave-9 to verify
* MetalLB
  * BGP instead of L2
* Vault
  * Decommission the old Vault (`vault.indigo.dalmura.cloud`); every workload now reads from OpenBao. Remove the `vault` ArgoCD app, overlay and namespace, drop its Cilium and descheduler entries, revoke leftover IAM-user leases, delete the Authentik `vault` application, and replace the Vault runbook with an OpenBao one.
* Traefik
  * Wait for cert-manager to implement: https://github.com/cert-manager/cert-manager/issues/7473
  * Cut over to Gateway API (when ListenerSets are supported and stable) instead of Ingress
* Switchboard
  * Deprecate when Gateway API is being used
