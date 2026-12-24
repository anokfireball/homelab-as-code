# Architecture & Conventions Reference

Cluster setup, service structure, and conventions. Companion to [README.md](README.md) which covers the high-level overview and tech stack.

## Table of Contents

- [Bootstrap Stages](#bootstrap-stages)
- [Flux GitOps Structure](#flux-gitops-structure)
- [Dependency Order](#dependency-order)
- [Networking](#networking)
- [Ingress Pattern](#ingress-pattern)
- [Storage Classes](#storage-classes)
- [Secrets Management](#secrets-management)
- [Variable Substitution](#variable-substitution)
- [Backup Strategy](#backup-strategy)
- [Application Patterns](#application-patterns)
- [Observability](#observability)
- [Dependency Update Automation](#dependency-update-automation)
- [Public Gateway](#public-gateway)

---

## Bootstrap Stages

### Stage 1: cloud-init (`cloud-init/`)

`setup.sh` generates the autoinstall and netboot files. No further interaction needed after triggering the netboot.

### Stage 2: Cluster Ansible (`ansible/cluster/`)

Single playbook (`cluster.yaml`) that runs six roles against all cluster nodes:

```
os_base      → base OS config (users, packages, sysctl, etc.)
os_check     → OS-level checks/assertions
os_power     → power management settings
k8s_cluster  → kubeadm install + init/join, Calico CNI, kube-vip
k8s_longhorn → prerequisites for Longhorn (open-iscsi, disk prep)
k8s_flux     → Flux bootstrap + SOPS key injection
```

`cluster.yaml` installs the versions pinned in `group_vars/all/versions.yaml` on new nodes only. On nodes that are already part of the cluster it fails if kubelet, kubeadm, containerd, the containerd config or kube-vip differ from the pins, instead of changing them. A new node is added by putting it in `inventory.ini` and running `cluster.yaml --limit <node>`; see [Onboarding a node](ansible/cluster/RUNBOOK.md#onboarding-a-node-clusteryaml).

Step-by-step instructions for onboarding a node, running `upgrade.yaml` and `maintenance.yaml` by hand: [ansible/cluster/RUNBOOK.md](ansible/cluster/RUNBOOK.md).

#### Node upgrades (`ansible/cluster/upgrade.yaml`)

Rolls the existing nodes to the pinned versions (Kubernetes patch or one minor step, containerd, containerd config, kube-vip). Workflow: merge the Renovate PR, then run

```sh
ansible-playbook -i inventory.ini upgrade.yaml --tags preflight   # checks + plan, no cluster changes
ansible-playbook -i inventory.ini upgrade.yaml                    # rolling upgrade, re-run to resume
ansible-playbook -i inventory.ini upgrade.yaml --tags restore     # scale shed workloads back up after an abort
```

- kubectl runs on the controller with `/etc/kubernetes/admin.conf` fetched to `~/.kube/homelab-admin.conf` (not via Pinniped/Authentik, which can be down mid-upgrade)
- preflight: one minor step at most, containerd/k8s pair listed in `containerd_supported`, pinned packages available in apt, API/etcd/Longhorn healthy, all nodes Ready, single-instance CNPG clusters with `enablePDB: false`, Longhorn `nodeDrainPolicy: block-for-eviction-if-contains-last-replica`
- control plane nodes one at a time: kube-vip manifest, `kubeadm upgrade apply` (first node) / `kubeadm upgrade node`, then the node cycle
- node cycle: cordon, restart single-replica webhooks/controllers elsewhere (`upgrade_premove`), drain with timeout, containerd + config, kubelet, wait for Ready with the pinned versions, uncordon, wait for Longhorn volumes to be healthy again
- before the workers, `upgrade_shed` workloads are scaled down / suspended / hibernated (a single worker cannot host everything) and restored at the end; the previous state is kept in `homelab.io/upgrade-restore` annotations, so interrupted runs can be resumed or restored
- every step derives what is left to do from the node and cluster state, so re-running after a failure continues where it stopped

#### OS maintenance (`ansible/cluster/maintenance.yaml`)

Unattended-upgrades installs security updates but never reboots a node (`Unattended-Upgrade::Automatic-Reboot "false"`). `apt-daily-upgrade.timer` fires at a fixed slot per node, 03:00 plus one hour per position in the `cluster` group (controlplane1 03:00 … worker3 08:00, `unattended_upgrade_base_hour`/`unattended_upgrade_hour_spacing`), and neither apt timer catches up on missed runs (`Persistent=false`). `apt-daily.service` (download only) is stopped after `TimeoutStartSec=1h`, so a hung download cannot block `apt-daily-upgrade.service` indefinitely; the upgrade service itself has no timeout, killing dpkg is unsafe. Apply only that part with `ansible-playbook -i inventory.ini cluster.yaml --tags unattended_upgrades`.

Pending reboots and full OS updates go through `maintenance.yaml`, one node at a time:

```sh
ansible-playbook -i inventory.ini maintenance.yaml --tags preflight   # health checks only
ansible-playbook -i inventory.ini maintenance.yaml                    # all nodes
ansible-playbook -i inventory.ini maintenance.yaml --limit worker3    # one node
```

- preflight: API/etcd/Longhorn healthy, all nodes Ready, nodes in the run at the pinned kubelet/containerd versions
- per node: the same cordon/drain and verify/uncordon steps as the upgrade node cycle, `apt-get dist-upgrade` in between (kubernetes packages stay held; `-e maintenance_apt_upgrade=false` skips it), reboot if `/var/run/reboot-required` exists (`-e maintenance_reboot=always` reboots every node), then the health gates
- `upgrade_shed` workloads are shed and restored only when a worker is part of the run; `--tags restore` works as for `upgrade.yaml`

API server authentication uses Authentik as the OIDC provider with Pinniped handling the kubeconfig-based OIDC flow (configured in `flux/system/infrastructure-configs/`).

### Stage 3: Flux GitOps (`flux/`)

See [Flux GitOps Structure](#flux-gitops-structure) below.

### Stage 4: Gateway Ansible (`ansible/gateway/`)

```
os_base       → base OS config
os_check      → OS-level checks/assertions
tailscale     → Tailscale mesh VPN for connectivity back to the cluster
ansible-pull  → GitOps outside k8s (ansible-pull + SOPS)
caddy         → Caddy reverse proxy built from source with the Cloudflare DNS plugin
```

---

## Flux GitOps Structure

All cluster state lives under `flux/`. The entry point is `flux/clusters/homelab/` which defines the root Flux Kustomizations.

```
flux/
  clusters/homelab/       # Root kustomizations (entry point for Flux)
    flux-system/          # Flux itself (bootstrapped by Ansible)
    infrastructure.yaml   # All system-level kustomizations
    secrets.yaml          # Secrets kustomization
    apps.yaml             # User apps kustomization
  namespaces/             # Namespace definitions
  repositories/           # HelmRepository definitions (one file per chart source)
  secrets/                # SOPS-encrypted Kubernetes Secrets
  system/
    infrastructure-controllers/   # Core infra Helm releases (metallb, cert-manager, etc.)
    infrastructure-configs/       # CRD instances for infra (IP pools, ClusterIssuers, etc.)
    app-controllers/              # Operator/controller Helm releases (longhorn, cnpg, etc.)
    app-configs/                  # Configuration for operators (StorageClasses, Gateways, etc.)
    rbac/                         # ClusterRoleBindings, etc.
  apps/                   # User-facing applications (one file or directory per app)
```

---

## Dependency Order

Flux Kustomizations are ordered via `dependsOn`. The full chain from first to last:
```
secrets               (no deps; SOPS secrets deployed independently)
system-namespaces     (no deps; namespace creation)
repositories          (no deps; HelmRepository sources)
envoy-gateway-crds    → repositories
system-infrastructure-controllers  → repositories, system-namespaces, envoy-gateway-crds
system-infrastructure-configs      → system-infrastructure-controllers
system-app-controllers             → system-infrastructure-configs
system-app-configs                 → system-app-controllers
system-rbac            → system-namespaces (independent branch)
apps                   → system-app-configs
```

Two additional CRD kustomizations exist inside the above directories: `csi-snapshotter-crds` (in `system-infrastructure-configs`) and `k8up-crds` (in `system-app-controllers`), each prepared before their controller kustomization applies.

All kustomizations reconcile on a 1h interval with a 1m retry and 5m timeout. SOPS decryption and `cluster-secrets` variable substitution are applied at every level from `system-infrastructure-controllers` onward.

---

## Networking

### MetalLB

MetalLB runs in L2/ARP mode (single-node VIP announcement, not true load balancing). Four dedicated IP pools, all dual-stack:

| Pool name | IPv4 | IPv6 | Used by |
|-----------|------|------|---------|
| `dns-vip` | 192.168.1.3 | fd08:192:168:1::3 | Pi-hole DNS service |
| `http-vip` | 192.168.1.4 | fd08:192:168:1::4 | unused (reserved) |
| `default-vip` | 192.168.1.5 | fd08:192:168:1::5 | UniFi controller |
| `envoy-gateway-vip` | 192.168.1.6 | fd08:192:168:1::6 | Envoy Gateway |

All pools are advertised on `eth0`.

### Ingress Controllers

**Envoy Gateway is the sole ingress controller.** The ingress-nginx migration is complete; ingress-nginx has been removed.

Envoy Gateway uses the Gateway API with a shared `Gateway` and per-app `ListenerSet` (see [Ingress Pattern](#ingress-pattern)). All services must use this pattern.

### HTTP/3

Every HTTPS listener on the shared `Gateway` also serves HTTP/3 (QUIC on `443/UDP` of the `envoy-gateway-vip` addresses); apps need no per-app configuration. One `ClientTrafficPolicy` named `http3` (`http3: {}`, in `envoy-gateway-system`) targets the `Gateway`, and Envoy adds `alt-svc: h3=":443"; ma=86400` to every HTTPS response.

Envoy Gateway only exposes `443/UDP` on the Service (`https-443-h3`) when the first listener on port 443 is HTTPS and covered by an http3 policy. Gateway-owned listeners sort before ListenerSets, and ListenerSets sort by creation time, so otherwise the oldest ListenerSet would decide, and a TLS passthrough listener there would disable HTTP/3. The `Gateway` therefore owns an `https-anchor` listener (certificate `h3-anchor-tls`, hostname `h3-anchor.${SERVICE_DOMAIN}`, no routes) that always sorts first. Without it HTTP/3 silently times out while every status condition stays green. Do not remove it while the policy exists.

- A `ClientTrafficPolicy` that targets a ListenerSet replaces the shared one for its listener, so it must repeat `http3: {}` and the forwarding-header mutations.
- The policy must live in `envoy-gateway-system`; in any other namespace Envoy Gateway ignores it silently.
- `pinniped.${SERVICE_DOMAIN}` is terminated at Envoy (so forged forwarding headers are stripped) and re-encrypted to the supervisor via a `BackendTLSPolicy`. The Tailscale `homelab-*` hostnames are plain HTTP on the tailnet and cannot use HTTP/3.
- Verify with `curl --http3-only --resolve <host>:443:192.168.1.6 https://<host>/` and by checking that the Envoy Service lists `https-443-h3`.

### external-dns

Split-horizon DNS is implemented via external-dns with the [OPNsense webhook](https://github.com/crutonjohn/external-dns-opnsense-webhook): internal DNS records point to the internal VIP, while public DNS (Cloudflare) points to the public gateway.

External-dns derives internal records from HTTPRoutes and TLSRoutes, following ListenerSets to the shared Gateway. A and AAAA records point to the Gateway's addresses (192.168.1.6 and fd08:192:168:1::6), so applications following the Ingress Pattern require no additional DNS resources such as `DNSEndpoint`.

### cert-manager
A single `ClusterIssuer` named `letsencrypt` using ACME DNS-01 challenge via Cloudflare. Certificates are requested per-app in the `envoy-gateway-system` namespace.

### Tailscale

The Tailscale Kubernetes operator runs in-cluster. Services that should be reachable over Tailscale get these annotations:

```yaml
tailscale.com/expose: "true"
tailscale.com/hostname: homelab-<appname>
```

### Client IPs

Apps never see the client as the TCP peer; they get it from forwarded headers set by the edge in front of them.

| Path | Edge | TCP peer the app sees |
|---|---|---|
| LAN (VIP 192.168.1.6, `externalTrafficPolicy: Local`) | Envoy | Envoy proxy pod |
| Public (`neti`) | Caddy, then the `homelab-<app>` Tailscale proxy (L4) | `ts-*` proxy pod |
| Tailnet `homelab-<app>` directly | none (L4) | `ts-*` proxy pod, no forwarded headers |

- Both edges send exactly one `X-Forwarded-For` entry and `X-Real-IP`, both the client. Client-supplied `X-Forwarded-For`, `X-Real-IP` and `Forwarded` are dropped (Envoy: `ClientTrafficPolicy` `http3`; Caddy: snippet `upstream_client_ip`).
- Apps trust these headers only from the pod CIDRs. They are private ranges, so apps whose defaults trust private proxies need no setting. Explicit trust lists use `${CLUSTER_POD_CIDR_V4}`/`${CLUSTER_POD_CIDR_V6}` (Nextcloud also lists `${CLUSTER_SERVICE_CIDR_V4}`/`${CLUSTER_SERVICE_CIDR_V6}`), never literals.
- Trust lists kept in app state (Home Assistant, Jellyfin, qBittorrent, SABnzbd) must follow any pod CIDR change; SABnzbd `local_ranges` also holds the service CIDRs.
- Tailnet clients reaching the LAN through the OPNsense subnet router (`petrus`) are SNATed to 192.168.1.1.
- L4 LoadBalancers on the shared 192.168.1.4 use `externalTrafficPolicy: Cluster` (MetalLB IP sharing), so those apps see node IPs.

---

## Ingress Pattern

Every user-facing app exposed via Envoy Gateway follows this consistent pattern. All five resources are typically co-located in the app's YAML file:

### 1. Certificate (in `envoy-gateway-system` namespace)

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: <app>-tls
  namespace: envoy-gateway-system
spec:
  secretName: <app>-tls
  dnsNames:
    - <app>.${SERVICE_DOMAIN}
  issuerRef:
    kind: ClusterIssuer
    name: letsencrypt
```

### 2. ListenerSet (app namespace, owns the HTTPS listener)

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: ListenerSet
metadata:
  name: <app>
  namespace: <app-namespace>
spec:
  parentRef:
    kind: Gateway
    name: shared
    namespace: envoy-gateway-system
  listeners:
    - name: https
      hostname: <app>.${SERVICE_DOMAIN}
      port: 443
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - name: <app>-tls
            namespace: envoy-gateway-system
```

### 3. ReferenceGrant (`envoy-gateway-system`, permits cross-namespace TLS secret reference)

```yaml
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: <app>-listenerset-to-<app>-tls
  namespace: envoy-gateway-system
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: ListenerSet
      namespace: <app-namespace>
  to:
    - group: ""
      kind: Secret
      name: <app>-tls
```

### 4. HTTPRoute (app namespace, routes to the backend)

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <app>
  namespace: <app-namespace>
spec:
  parentRefs:
    - kind: ListenerSet
      name: <app>
      namespace: <app-namespace>
      sectionName: https
  hostnames:
    - <app>.${SERVICE_DOMAIN}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
```

### 5. HTTP→HTTPS redirect HTTPRoute (in the app's namespace)

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <app>-http-redirect
  namespace: <app-namespace>
spec:
  parentRefs:
    - kind: Gateway
      name: shared
      namespace: envoy-gateway-system
      sectionName: http
  hostnames:
    - <app>.${SERVICE_DOMAIN}
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect:
            scheme: https
            statusCode: 301
```

---

## Storage Classes

Four storage classes are available. Choose based on resilience and data permanence requirements:

| Class | Provisioner | Replicas | Reclaim | Use for |
|-------|-------------|----------|---------|---------|
| `cluster-scratch` | Longhorn | 1 | Delete | Caches, ephemeral data, incomplete downloads |
| `cluster-replicated` | Longhorn | 3 | Retain | App config, persistent data, databases |
| `nas-scratch-ssd` | democratic-csi (NFS, SSD pool) | N/A | Delete | Scratch NFS volumes on fast storage |
| `nas-replicated-hdd` | democratic-csi (NFS, HDD pool) | N/A | Retain | Large persistent NFS volumes (e.g. Prometheus TSDB) |

**Longhorn** backs volumes with local node storage. All Longhorn volumes participate in a daily backup to the NAS NFS share (`nfs://192.168.1.2:/mnt/tank/Backup/longhorn`). The `cluster-replicated` class additionally runs a `daily-backup` recurring job.

**democratic-csi** provisions NFS datasets directly on the TrueNAS NAS via its API:
- SSD pool: `scratch/k8s` dataset
- HDD pool: `tank/Scratch/k8s` dataset

For NAS-hosted data that exists outside Kubernetes (photos, media, downloads), volumes are mounted directly as `nfs` type in the pod spec or as a static `PersistentVolume` with `storageClassName: ""`.

---

## Secrets Management

SOPS with an `age` key is used for all secrets. The age public key is committed; the private key is held only on the operator's machine and injected into the cluster by Ansible as the `sops-age` Kubernetes Secret in `flux-system`.

Two encryption rules in `.sops.yaml`:

| Path pattern | Behavior |
|---|---|
| `ansible/.*\.sops\.ya?ml` | Fully encrypted |
| `flux/secrets/.+\.sops\.ya?ml` | only data fields encrypted; `unencrypted_regex: "^(apiVersion\|kind\|metadata\|type)$"` |

All Flux Kustomizations (from `system-infrastructure-controllers` onwards) include:

```yaml
decryption:
  provider: sops
  secretRef:
    name: sops-age
```

---

## Variable Substitution

Two sources hold cluster-wide variables: the `cluster-secrets` Secret (`flux/secrets/cluster-secrets.sops.yaml`, deployed by the `secrets` Kustomization) and the non-secret `cluster-settings` ConfigMap (`flux/clusters/homelab/cluster-settings.yaml`). All Flux Kustomizations from `system-infrastructure-controllers` onwards include:

```yaml
postBuild:
  substituteFrom:
    - kind: Secret
      name: cluster-secrets
```

`system-app-configs` and `apps` also substitute from `cluster-settings`. This allows `${VAR}` substitution in any manifests. Known variables include:

| Variable | Purpose |
|---|---|
| `${SERVICE_DOMAIN}` | Base domain for all service hostnames |
| `${SMTP_HOST}` | Mail relay hostname |
| `${FREENAS_USERNAME}` | TrueNAS API/SSH username for democratic-csi |
| `${FREENAS_PASSWORD}` | TrueNAS API/SSH password for democratic-csi |
| `${CLUSTER_POD_CIDR_V4}`, `${CLUSTER_POD_CIDR_V6}` | Pod CIDRs (`cluster-settings`), trusted as proxies for [client IPs](#client-ips) |
| `${CLUSTER_SERVICE_CIDR_V4}`, `${CLUSTER_SERVICE_CIDR_V6}` | Service CIDRs (`cluster-settings`), for allow lists that cover ClusterIPs (gluetun outbound, Nextcloud `trusted_proxies`) |

---

## Backup Strategy

Backups use a combination of Longhorn's built-in backup and [k8up](https://k8up.io/) (restic-based) targeting Backblaze B2 (S3-compatible).

### Database backups (k8up + PreBackupPod)

Apps with a CloudNativePG database follow this pattern:

1. A `PreBackupPod` runs `pg_dumpall` against the CNPG `*-rw` service.
2. A k8up `Schedule` backs up the pod's output to a dedicated Backblaze bucket every 6 hours.

```
schedule: "MM H/6 * * *"    # staggered per app to avoid simultaneous runs
```

Retention for all database backups:
```
keepHourly: 6 / keepDaily: 14 / keepWeekly: 12 / keepMonthly: 6 / keepYearly: 2
```

### PVC data backups (k8up label-based)

PVCs annotated with `k8up.io/backup: "true"` and a `backup: <app>-data` label are picked up by a corresponding k8up `Schedule`. Exclusion patterns (e.g. thumbnails, logs) are specified via `k8up.io/backup-restic-args` annotations on the PVC.

### Longhorn volume backups

All volumes in `cluster-replicated` class participate in a `daily-backup` recurring job (23:45 daily, 7-day retention) and weekly filesystem trim (Sunday 00:00).

---

## Application Patterns

When adding a new service, add an entry to the Applications table in [README.md](README.md), following the existing format (logo, name, purpose, uptime badge if applicable).

### Chart selection

| Pattern | When used | Examples |
|---------|-----------|---------|
| App's own Helm chart | App publishes a maintained chart | Nextcloud, Immich, Pi-hole, Kube-prometheus-stack |
| [bjw-s app-template](https://github.com/bjw-s-labs/helm-charts) | No upstream chart or chart is poor quality | arr-stack, qBittorrent, SABnzbd, RSS-Bridge, most small apps |

### Database pattern: CloudNativePG (PostgreSQL)

Apps requiring PostgreSQL use a CloudNativePG `Cluster` resource. **Do not use app-chart-native database deployments** (e.g. `postgresql.enabled: true` in a Helm chart). The operator gives consistent backup coverage and credential management. Standard pattern:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: <app>-postgresql
  namespace: <app-namespace>
spec:
  imageName: ghcr.io/cloudnative-pg/postgresql:<version>@sha256:<digest>
  instances: 1
  managed:
    services:
      disabledDefaultServices: ["ro", "r"]   # only the -rw service is created
    roles:
      - name: backup                          # always present; used by k8up PreBackupPod
        passwordSecret:
          name: postgres-backup-user
        login: true
        superuser: false
        inRoles:
          - pg_read_all_data
  bootstrap:
    initdb:
      database: <app>
      owner: <app>
      secret:
        name: <app>-postgres-user
  storage:
    size: <N>Gi
    storageClass: cluster-replicated
```

- **Single instance**: no replicas at homelab scale; HA comes from Longhorn 3x volume replication
- **Only the `-rw` service**: `ro` and `r` services are disabled; apps connect to `<cluster-name>-rw`
- **Image pinned by digest**: all CNPG images use `image:tag@sha256:digest`
- **Backup role always present**: a `backup` user with `pg_read_all_data` is created in every cluster; used by the k8up `PreBackupPod` to run `pg_dumpall`
- **`cluster-replicated` storage**: all database volumes use the 3-replica Longhorn class with Retain policy

#### Special cases

| App | Deviation | Reason |
|-----|-----------|--------|
| Immich | Standard `ghcr.io/cloudnative-pg/postgresql` image (major 19) plus the `ghcr.io/pgsty/cnpg/vchord` image-volume extension | Requires `pgvector` and `vchord` for ML similarity search; the standard image ships `pgvector`, the extension image supplies `vchord` |
| Immich | Cluster named `immich-postgres` (no `-postgresql` suffix) | Version-free name so a later major can `pg_upgrade` in place; matches the `immich-postgres-user` secret |
| Immich | `superuser: true` on the app role | Required by immich migrations |

### Database pattern: MongoDB Community Operator

UniFi uses the MongoDB Community Operator (`MongoDBCommunity` CRD) instead of CloudNativePG:

```yaml
apiVersion: mongodbcommunity.mongodb.com/v1
kind: MongoDBCommunity
metadata:
  name: <app>-mongodb
  namespace: <app-namespace>
spec:
  members: 1
  type: ReplicaSet       # MongoDB requires ReplicaSet type even for single-member
  version: "<version>"
  security:
    authentication:
      modes: [SCRAM]
  statefulSet:
    spec:
      volumeClaimTemplates:
        - metadata:
            name: data-volume
          spec:
            storageClassName: cluster-replicated
```

- Single-member ReplicaSet (MongoDB Community only supports ReplicaSet topology)
- Storage on `cluster-replicated`
- Credentials injected via `passwordSecretRef` pointing to existing Secrets

### Database backup pattern

PostgreSQL and MongoDB databases are both backed up via k8up. For CNPG (PostgreSQL):

1. A `PreBackupPod` defines the backup command:
   ```yaml
   spec:
     backupCommand: sh -c 'PGHOST="$POSTGRES_HOST" PGUSER="$POSTGRES_USER" PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall --clean'
     pod:
       spec:
         containers:
           - image: postgres:<version>-alpine@sha256:<digest>
             env:
               - name: POSTGRES_HOST
                 value: <cluster-name>-rw
               - name: POSTGRES_USER
                 valueFrom:
                   secretKeyRef:
                     name: postgres-backup-user   # the 'backup' managed role
                     key: username
   ```

2. A k8up `Schedule` targets the PreBackupPod by label and runs every 6 hours (staggered per app to avoid simultaneous backup runs).

### Namespace layout

| Namespace | Contents |
|---|---|
| `default` | Most user-facing apps (Nextcloud, Immich, Pi-hole, etc.) |
| `arrchive` | Media stack: qBittorrent (with Gluetun VPN sidecar), SABnzbd, Jellyfin |
| `flux-system` | Flux controllers |
| `envoy-gateway-system` | Envoy Gateway + TLS certificates |
| `longhorn-system` | Longhorn storage |
| `democratic-csi-system` | democratic-csi drivers |
| `metallb-system` | MetalLB |
| `cert-manager-system` | cert-manager |
| `external-dns-system` | external-dns |
| `monitoring-system` | Prometheus, Alertmanager, Grafana, Loki, Promtail, CISA KEV exporter |
| `cloudnative-pg-system` | CloudNativePG operator |
| `mongodb-system` | MongoDB Kubernetes operator |
| `k8up-system` | k8up backup/restore |
| `spegel-system` | Spegel |
| `goldilocks-system` | Goldilocks |
| `tailscale` | Tailscale operator |
| `kyverno-system` | Kyverno policy engine |
| `renovate-system` | Renovate bot |
| `trivy-system` | Trivy Operator image vulnerability scanner |

### VPN sidecar pattern (qBittorrent)

Containers requiring VPN egress use Gluetun as a sidecar in the same pod:

- `gluetun` container gets `NET_ADMIN` capability and VPN credentials from `gluetun-secrets`
- Main app container shares the network namespace (traffic goes through Gluetun)
- A `port-forward` sidecar manages the forwarded port between Gluetun and qBittorrent
- A `logs` sidecar tails the app log file for visibility

### Reloader

Services whose pods should restart when their ConfigMap or Secret changes carry:

```yaml
annotations:
  reloader.stakater.com/auto: "true"
```

The [Reloader](https://docs.stakater.com/reloader/) controller watches for changes and triggers rolling restarts automatically.

### Grafana dashboards

Grafana dashboards are provisioned as ConfigMaps with the sidecar label:

```yaml
labels:
  grafana_dashboard: "1"
annotations:
  grafana_dashboard_folder: <folder-name>
```

The Grafana sidecar picks these up automatically from any namespace.

Dashboards that exist on grafana.com are imported by ID instead of inlined: `dashboards.<provider>.<name>` with `gnetId` and a pinned `revision` in the Grafana HelmRelease (`flux/system/app-configs/grafana.yaml`). The chart downloads them in an init container when the pod starts, so Grafana needs egress to `grafana.com`. A `datasource` entry rewrites each `${DS_*}` input of the export to the provisioned datasource uid (`prometheus`), because file provisioning does not resolve `__inputs`. Renovate bumps `revision` through the `grafana-dashboard` custom datasource. Each provider is one Grafana folder.

---

## Observability

The monitoring stack consists of:

| Component | Role |
|---|---|
| kube-prometheus-stack | Prometheus + Alertmanager + default dashboards (Grafana deployed separately) |
| Grafana | Dashboard UI, deployed as its own HelmRelease |
| Loki | Log aggregation and storage |
| Promtail | Log shipping from nodes/pods to Loki |
| Scrutiny | SMART disk health monitoring |
| Trivy Operator | Image vulnerability and baked-in secret inventory |
| cisa-kev-exporter | CISA Known Exploited Vulnerabilities catalog as `cisa_kev_info` series |

Prometheus is configured with:
- 90-day retention, 250 GiB size limit
- Storage on `nas-replicated-hdd` (250 Gi PVC on TrueNAS HDD pool)
- `podMonitorSelectorNilUsesHelmValues: false` and `serviceMonitorSelectorNilUsesHelmValues: false`: Prometheus picks up all ServiceMonitors/PodMonitors cluster-wide regardless of labels

Apps that export Prometheus metrics include a `ServiceMonitor` with:
```yaml
labels:
  release: kube-prometheus-stack
```

CNPG instance pods are scraped by the `cnpg-instances` PodMonitor (`cloudnative-pg-system`), which selects `cnpg.io/podRole: instance` in every namespace. Clusters do not set `spec.monitoring.enablePodMonitor`; the chart's `podMonitorEnabled` covers only the operator. A chart ServiceMonitor that selects every Service labelled `app.kubernetes.io/monitor: enabled` also hits the app's own `/metrics`; Nextcloud therefore has its own `nextcloud-metrics` ServiceMonitor that selects only the exporter Service.

### Image vulnerability inventory

Trivy Operator (`trivy-system`) scans the image of every running workload with a built-in Trivy server, which keeps the vulnerability DB and the per-layer analysis cache on a `cluster-scratch` PVC. Reports expire after 24 hours, so every image is rescanned daily and CVEs published after deployment show up without an image change. Bare Jobs are not scanned; their images are covered through their CronJob or Deployment owners. Scan Jobs get `hostUsers: false` from the `harden-trivy-scan-jobs` MutatingAdmissionPolicy.

`cisa-kev-exporter` (`monitoring-system`, prometheus-json-exporter) scrapes the CISA KEV catalog hourly into one `cisa_kev_info{vuln_id,date_added,ransomware}` series per entry, which queries join with `trivy_vulnerability_id` on `vuln_id`.

Grafana alert rules (ConfigMap `image-vulnerability-alerts`, folder Security) go straight to the `Pushover` contact point: a KEV CVE running, a new fixable Critical CVE, an image on an end-of-life base OS, and the scanner or the KEV feed going silent. The in-cluster Alertmanager has only a `null` receiver. Unwanted alerts are silenced in Grafana's UI. The "Image vulnerabilities" dashboard (folder Security) is the inventory view.

The README badges show three of those counts: running known-exploited CVEs, images on an end-of-life base OS, and fixable Critical CVEs. The `vulnerability-badges` CronJob (`default`) reads them from Prometheus once a day and writes them as shields.io endpoint JSON into a public gist, using a token that can only edit gists (`vulnerability-badges-secrets`). It publishes nothing while Prometheus holds no Trivy results, so a silent scanner cannot turn the badges green.

---

## Dependency Update Automation

[Renovate Bot](https://www.mend.io/renovate/) runs in-cluster and manages updates across the entire repo.

### Auto-merge policy

| Condition | Auto-merge |
|---|---|
| `flux/**`: patch or digest update, non-pre-1.0 package | Yes |
| `flux/**`: renovate or kube-prometheus-stack minor/patch/digest | Yes |
| `.github/workflows/**`: renovate CI validator image minor/patch/digest | Yes |
| Everything else | No (PR created, manual merge) |

### Always-manual packages

`longhorn`, `kubernetes`, `containerd`, `external-dns`, `scrutiny`, `longhorn/csi-snapshotter`, `pihole`

### Chart-owned images

Longhorn's UI, manager and CSI sidecar images, and the Pi-hole image, are set by their Helm chart, so they move only with it. Renovate disables standalone PRs for their major, minor and patch versions; digest refreshes of the same tag still arrive. A chart update runs `node .github/scripts/renovate-chart-images.mjs <chart>` as a post-upgrade task. It reads the tags the new chart ships (values defaults, or appVersion for Pi-hole), looks up each digest in the registry, and rewrites the pins in the same PR. The commands a post-upgrade task may run are the global `allowedCommands` in `flux/secrets/renovate-config.sops.yaml`. A new chart-owned image needs a `CHARTS` entry in the script, a `postUpgradeTasks` rule in `renovate.jsonc`, and its command in `allowedCommands`.

### Custom version tracking

Renovate uses regex custom managers to track versions that are not in standard Helm/Docker fields:

- k8s, containerd (Docker's apt repo via the `deb` datasource), kube-vip: `ansible/cluster/group_vars/all/versions.yaml`
- Calico: `ansible/cluster/roles/k8s_cluster/vars/main.yaml`
- Flux: `ansible/cluster/roles/k8s_flux/vars/main.yaml`
- Caddy, Go, SOPS, Caddy DNS plugins: `ansible/gateway/roles/*/vars/main.yaml`
- CloudNativePG PostgreSQL image versions (per major version): app YAML files
- Pinniped: tracked via comment annotation in the manifest file

---

## Public Gateway

A VPS at netcup acts as the public-facing entry point for select services. It connects back to the cluster exclusively via Tailscale and forwards traffic using Caddy.

- Caddy is built from source with the Cloudflare DNS plugin for ACME TLS
- Configuration is managed via `ansible-pull` (GitOps without Kubernetes)
- SOPS is used on the gateway, same as the cluster
- Only specific services are exposed; the internal cluster is not otherwise reachable from the internet
