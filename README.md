# NixOS K8s

Declarative multi-node Kubernetes cluster on NixOS. Everything defined in Nix, deployed idempotently via systemd.

## What's included

- **Two Kubernetes engines**: K3s (lightweight) or kubeadm (standard, NixOS native)
- **Two CNI options**: Flannel (simple) or Calico (network policies, BGP)
- **Multi-node** with server/agent roles and optional HA
- **Two load balancer modes**: MetalLB (L2 IP pool on your LAN) or K3s servicelb (node IP, for single public-IP hosts)
- **Traefik** as ingress controller with HTTPS
- **TLS certificates**: manual (via agenix) or automatic (cert-manager + Cloudflare)
- **Storage options**: NFS, local hostPath, or Longhorn (replicated block storage)
- **Monitoring stack**: kube-prometheus-stack (Prometheus + Grafana + Alertmanager) + Loki + Promtail
- **SMART disk monitoring** via smartd + smartctl_exporter, with temperature and space checks
- **Optional LUKS disk encryption** with SSH or TPM2 unlock
- **Hardened base** with SSH key-only auth, fail2ban, kernel hardening, and systemd sandboxing

Services boot in order through 5 systemd tiers on the bootstrap server. Agent nodes join the cluster automatically.

## Usage modes

### Standalone

Clone this repo, add your configuration, and deploy directly. Everything lives in one repo.

```bash
# 1. Clone and enter dev shell
git clone <repo-url> && cd nixos-k8s
nix develop

# 2. Generate config.nix interactively
make setup

# 3. Add secrets (see Secrets section)

# 4. Install the bootstrap server
make install NODE=server1

# 5. After reboot, add more nodes
make install NODE=agent1

# 6. Verify
make status
```

Your `config.nix`, `secrets/`, and `hosts/` are tracked in your repo. The flake detects `config.nix` automatically and builds your cluster.

### Separate private repo (flake input)

Use this repo as a flake input from your own private repo. This keeps the framework public and your deployment config private.

In your private repo, create a `flake.nix`:

```nix
{
  description = "My K8s cluster deployment";

  inputs = {
    nixos-k8s.url = "github:your-user/nixos-k8s";
  };

  outputs = { self, nixos-k8s, ... }: {
    nixosConfigurations = nixos-k8s.lib.mkCluster {
      clusterConfig = import ./config.nix;
      hostsPath = "${self}/hosts";
      secretsPath = ./secrets;

      # Optional: inject your own modules and specialArgs on top of the base.
      extraModules = [
        ./modules/kubernetes   # your own K8s services
        ./modules/core         # your own host-level tweaks
      ];
      extraSpecialArgs = { inherit nixos-k8s; };
    };

    devShells = nixos-k8s.devShells;
  };
}
```

Use `"${self}/hosts"` (string interpolation against the flake's own `self`) rather than `./hosts` when the consumer repo imports `nixos-k8s` as an input. Path coercion across flake boundaries can fail to resolve if the target dir isn't tracked in git; `self` gives you the realized store path.

Your private repo structure:

```
my-cluster/
  flake.nix              Imports nixos-k8s
  config.nix             Your cluster configuration
  hosts/
    server1/             Per-node hardware config
  secrets/
    secrets.nix          Agenix public keys
    k3s-token.age        Cluster join token
    tls-cert.age         TLS certificate (encrypted)
    tls-key.age          TLS private key (encrypted)
  Makefile               Copy from nixos-k8s
  scripts/               Copy from nixos-k8s
```

Copy the `Makefile` and `scripts/` from this repo into your private repo. Update the framework with `nix flake update`.

## Prerequisites

- One or more machines (x86_64, UEFI boot) to form the cluster
- [Nix](https://nixos.org/download/) with flakes enabled on your local machine
- SSH access to the target machines
- A USB stick with the installer ISO for each new machine (see [Installer ISO](#installer-iso))
- An agenix identity key for encrypting secrets

## Commands

```
make help                          Show all available targets
make setup                         Run interactive setup wizard
make iso                           Build the installer ISO
make install NODE=x                Install NixOS on a node (FORMATS DISK)
make deploy NODE=x                 Deploy config to a node
make deploy-all                    Deploy to all nodes (servers first)
make bootstrap                     Initial cluster bootstrap
make ssh NODE=x                    SSH into a node
make unlock NODE=x                 SSH-unlock a LUKS disk via initrd
make enroll-tpm NODE=x             Enroll TPM2 for auto-unlock (run once after install)
make sync-bootstrap-secrets NODE=x Pull CA/apitoken from bootstrap and encrypt into agenix
make status                        Show cluster nodes and pods
make logs NODE=x                   Show K3s logs for a node
make reinstall SVC=x               Force reinstall a service (clears marker)
make check                         Build all configs without deploying
make fmt                           Format .nix files
make clean                         Remove build artifacts
```

Each cluster service is a oneshot `<name>-setup` unit. When it finishes, it writes the marker `/var/lib/<name>-setup-done` with a hash of its configuration. On the next start, the unit compares the hash and skips the install if nothing changed. Thus `make deploy` re-runs only the services whose chart version, values or ingresses changed. To run a setup again without a change, use `make reinstall SVC=<name>`. It deletes the marker and restarts the unit.

The units start in five tiers, in this order: `k8s-infrastructure`, `k8s-storage`, `k8s-core`, `k8s-apps` and `k8s-extras`. Each tier is a systemd target.

## Configuration

All settings live in `config.nix`. See `config.example.nix` for the full template.

### Nodes

Define your cluster nodes in the `nodes` attrset. Each key maps to a `hosts/<key>/` directory:

```nix
{
  # Cluster-wide settings
  domain = "example.com";
  subdomain = "k8s";
  gateway = "192.168.1.1";
  # ...

  nodes = {
    server1 = {
      ip = "192.168.1.100";
      role = "server";    # "server" or "agent"
      bootstrap = true;   # true on the first server only
    };
    server2 = {
      ip = "192.168.1.101";
      role = "server";
      bootstrap = false;
    };
    agent1 = {
      ip = "192.168.1.102";
      role = "agent";
      bootstrap = false;
    };
  };
}
```

A host directory holds only the hardware: `hardware-configuration.nix`, `disk-config.nix`, and a `default.nix` that imports both and sets `system.stateVersion`. `modules/core/network.nix` configures the network of every node from the cluster config: the hostname, the static address on `network.interfaceMatch` (default `en*`) or on `wlan0` with `useWifi`, `/etc/hosts` for all nodes, and a dnsmasq cache on 127.0.0.1.

The settings for the network:

- `network.localDnsCache = false` removes dnsmasq. The nodes then use `nameservers` directly.
- `network.dnsRebindProtection = false` accepts private addresses from `nameservers`. Set it when your DNS server resolves local names to LAN addresses.
- `network.dnsFallbacks` sets the servers that dnsmasq asks after `nameservers`.
- A node can set `prefixLength` (default 24), and `ipv6`, `ipv6PrefixLength` and `ipv6Gateway` for a static IPv6 address with an on-link gateway.

### Node roles

| Role | What it does |
|------|-------------|
| **server** (bootstrap=true) | First server. Initializes cluster, runs the load balancer (MetalLB, unless `loadBalancer = "servicelb"`), Traefik and cert-manager setup |
| **server** (bootstrap=false) | Additional server. Joins cluster, provides HA |
| **agent** | Worker node. Runs workloads only, no control plane |

### Kubernetes engine

```nix
kubernetes = {
  engine = "k3s";      # or "kubeadm"
  cni = "flannel";     # or "calico"
};
```

| Engine | Description |
|--------|-------------|
| **k3s** | Lightweight, single binary. Bundles Flannel, CoreDNS, local-path provisioner. Fast to deploy. |
| **kubeadm** | Standard Kubernetes via NixOS `services.kubernetes` module. Closer to upstream, automatic PKI. |

| CNI | Description |
|-----|-------------|
| **flannel** | Simple VXLAN overlay. Bundled with K3s, installed separately with kubeadm. |
| **calico** | Network policies, BGP support. Deployed via Tigera operator. Works with both engines. |

Both engines use the same infrastructure on top (load balancer, Traefik, cert-manager, storage) and the same helpers (`lib.sh`, `lib.nix`). Switching engine only changes how the cluster is bootstrapped. Note that `loadBalancer = "servicelb"` is k3s-only; kubeadm always uses MetalLB.

### TLS certificates

Two providers, controlled by `certificates.provider` in `config.nix`:

**Manual** (`provider = "manual"`): bring your own certificate. Encrypt it with agenix and it gets uploaded to the cluster automatically on deploy.

```bash
cd secrets

# Encrypt your wildcard certificate and key
agenix -e tls-cert.age < /path/to/wildcard.crt
agenix -e tls-key.age < /path/to/wildcard.key
```

Add them to `secrets/secrets.nix`:

```nix
"tls-cert.age".publicKeys = [ admin server1 ];
"tls-key.age".publicKeys = [ admin server1 ];
```

The certificate is uploaded to the cluster as a K8s TLS secret in the `traefik-system` namespace and a default `TLSStore` is created pointing to it. IngressRoutes don't reference per-namespace copies of the secret, so the private key lives in a single namespace only (less blast radius if an app namespace is compromised).

All HTTPS responses include an `HSTS` header (`max-age=31536000; includeSubDomains; preload`) and HTTP is redirected to HTTPS with a permanent 308.

**Renewing a manual certificate:**

Re-encrypt the `.age` files and redeploy. The service compares a hash of the encrypted cert against the marker file, so changes are applied automatically without `make reinstall`:

```bash
cd secrets
agenix -e tls-cert.age < /path/to/new-wildcard.crt
agenix -e tls-key.age < /path/to/new-wildcard.key
```

Then a regular `make deploy NODE=<name>` picks it up.

**ACME** (`provider = "acme"`): automatic via cert-manager + Cloudflare DNS-01. Requires the `cloudflare-api-token.age` secret. cert-manager handles issuance and renewal automatically.

```nix
certificates = {
  provider = "acme";            # or "manual"
  restoreFromBackup = false;    # only for acme
};
```

### Storage

Three modes, not mutually exclusive. You can enable Longhorn alongside NFS or local.

- **NFS** (`storage.useNFS = true`): Kubernetes-native NFS PVs, pods can schedule on any node
- **Local** (`storage.useNFS = false`): hostPath PV with nodeAffinity to the bootstrap server
- **Longhorn** (`storage.longhorn.enable = true`): replicated block storage. Installs Longhorn via Helm, configures every node with open-iscsi and the required kernel modules (`iscsi_tcp`, `nfs`, `nfsv4`, `dm_crypt`), and (optionally) sets `longhorn` as the default StorageClass.

```nix
storage = {
  useNFS = false;
  longhorn = {
    enable = true;
    replicaCount = 2;           # replicas per volume
    defaultStorageClass = true; # unsets default on k3s local-path
    ingress = {                 # optional: Longhorn UI at longhorn.<sub>.<domain>
      host = "longhorn";
      middlewares = [
        { name = "forward-auth"; namespace = "traefik-system"; }
      ];
    };
  };
};
```

When `defaultStorageClass = true`, the setup script also removes the default annotation from k3s's `local-path` StorageClass so PVC binding stays predictable. The Longhorn UI has no built-in auth, so if you expose the `ingress` block, add a `middlewares` entry to chain a forward-auth / BasicAuth / ipAllowList middleware.

## Secrets

Secrets are managed with [agenix](https://github.com/ryantm/agenix). Encrypted `.age` files are tracked in git.

### Setup

1. Generate an agenix identity key:
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/my-agenix-key
   ```

2. Copy the template:
   ```bash
   cp secrets/secrets.example.nix secrets/secrets.nix
   ```

3. Add your public key and host keys to `secrets/secrets.nix`

4. Create secrets:
   ```bash
   cd secrets

   # Generate cluster join token (required)
   openssl rand -hex 32 | agenix -e k3s-token.age

   # TLS certificate (only if certificates.provider = "manual")
   agenix -e tls-cert.age < /path/to/wildcard.crt
   agenix -e tls-key.age < /path/to/wildcard.key

   # Cloudflare API token (only if certificates.provider = "acme")
   agenix -e cloudflare-api-token.age
   ```

Required secrets:

| Secret | Purpose | Who needs it |
|--------|---------|-------------|
| `k3s-token.age` | Cluster join token | All nodes |
| `admin-password-hash.age` | sha-512 hash of the admin user password (used for sudo) | All nodes |

Certificate secrets (one or the other):

| Secret | Purpose | When needed |
|--------|---------|-------------|
| `tls-cert.age` | Wildcard TLS certificate | `certificates.provider = "manual"` |
| `tls-key.age` | Wildcard TLS private key | `certificates.provider = "manual"` |
| `cloudflare-api-token.age` | DNS-01 certificates | `certificates.provider = "acme"` |

Service-specific secrets:

| Secret | Purpose | When needed |
|--------|---------|-------------|
| `registry-htpasswd.age` | htpasswd for Docker registry/mirror BasicAuth | `services.docker-registry = true` or `services.docker-mirror = true` |
| `docker-mirror-proxy.age` | Docker Hub upstream creds for the mirror (two lines: user, PAT) | `services.docker-mirror = true` |
| `github-app-key.age` | GitHub App private key (.pem) | `services.github-runners = true` + `githubApp` block |
| `github-pat.age` | GitHub PAT (fallback if no App configured) | `services.github-runners = true` without `githubApp` |
| `kubernetes-ca.age` | Kubernetes CA cert generated on the master | `kubernetes.engine = "kubeadm"` + worker nodes (auto-populated by `make sync-bootstrap-secrets`) |
| `kubernetes-apitoken.age` | cfssl bootstrap token for worker CSR signing | Same as `kubernetes-ca.age` |

Optional:

| Secret | Purpose |
|--------|---------|
| `wifi-password.age` | WiFi PSK (if `useWifi = true`) |

### Generating the admin password hash

```bash
# mkpasswd appends a trailing newline that breaks PAM auth; strip it.
nix-shell -p mkpasswd --run 'mkpasswd -m sha-512' | tr -d '\n' > /tmp/pass-hash
agenix -e secrets/admin-password-hash.age < /tmp/pass-hash
rm /tmp/pass-hash
```

The admin user's sudo requires this password for any command outside the explicit NOPASSWD list (the Makefile-driven flow runs commands that are allowed without a password). `make deploy` prompts once for the password per deploy.

## Project structure

```
nixos-k8s/
  flake.nix                          Exports lib.mkCluster + standalone mode
  config.example.nix                 Configuration template
  Makefile                           All commands
  installer/
    default.nix                      Installer ISO (minimal NixOS, SSH login nixos/nixos)
  hosts/
    server1/                         Example host config
      default.nix                    Imports and system.stateVersion
      hardware-configuration.nix     Hardware-specific
      disk-config.nix                Disk partitioning
  modules/
    core/
      nix.nix                        Flakes, GC, store optimization
      users.nix                      Admin user, sudo, SSH keys
      ssh.nix                        SSH hardening
      security.nix                   Firewall, fail2ban, kernel sysctls
      encryption.nix                 LUKS disk encryption (SSH/TPM unlock)
      smart.nix                      SMART monitoring (smartd + exporter + periodic checks)
      network.nix                    Hostname, static IP, /etc/hosts, local DNS cache
    services/                        System services (add as needed)
    kubernetes/
      lib.nix                        Nix helpers
      helm-releases.nix              k8s.helmReleases option: one setup unit per Helm release
      lib.sh                         Bash helpers
      systemd-targets.nix            Boot tier ordering
      default.nix                    Kubernetes module orchestrator
      infrastructure/
        default.nix                  Infrastructure orchestrator
        k3s.nix                      K3s engine (multi-node)
        kubeadm.nix                  kubeadm engine (NixOS services.kubernetes)
        cni-flannel.nix              Flannel CNI (for kubeadm)
        calico/                      Calico CNI via Tigera (both engines)
        metallb/                     L2 load balancer (bootstrap, metallb mode only)
        traefik/                     Ingress controller (bootstrap)
        tls-secret/                  TLS cert upload (manual provider)
        cert-manager/                Wildcard certs (bootstrap, acme only)
        traefik-dashboard/           Traefik dashboard IngressRoute (opt-in)
        local-path-provisioner.nix   Storage provisioner (kubeadm only)
        nfs-mounts.nix               NFS mount declarations (all nodes)
        nfs-storage.nix              PV/PVC creation (bootstrap)
        longhorn/                    Longhorn storage (host prereqs + Helm release)
        cleanup.nix                  Cleanup disabled services (bootstrap)
      apps/
        default.nix                  Apps orchestrator
        docker-registry/             Docker Registry + UI
        docker-mirror/               Docker Hub pull-through cache
        github-runners/              GitHub Actions self-hosted runners (DinD)
        monitoring/                  kube-prometheus-stack + Loki + Promtail
          default.nix                Orchestrator (Grafana/Prometheus/AM/Loki/Promtail releases)
          dashboards.nix             Built-in Grafana dashboards (ConfigMaps)
          smart-exporter.nix         Prometheus scrape config for smartctl_exporter
          nas-smart-exporter.nix     Scrape NAS-side SMART exporter (if nas.* defined)
          nas-node-exporter.nix      Scrape NAS-side node_exporter
          node-exporter-relabel.nix  Relabels to tag series with node role
  scripts/
    setup.sh                         Interactive config wizard
    install.sh                       Node installation with nixos-anywhere
    generate-hardware-config.sh      Auto-detect hardware from target machine
  secrets/
    secrets.example.nix              Agenix key template
```

## Adding a node

1. Add the node to `config.nix`:
   ```nix
   nodes = {
     # ...existing nodes...
     agent2 = {
       ip = "192.168.1.103";
       role = "agent";
       bootstrap = false;
     };
   };
   ```

2. Create its host directory (copy from an existing one):
   ```bash
   cp -r hosts/server1 hosts/agent2
   # Edit hosts/agent2/hardware-configuration.nix for the new hardware
   # Edit hosts/agent2/disk-config.nix if the disk differs
   ```

3. Get the host's SSH public key and add it to `secrets/secrets.nix`, then re-encrypt:
   ```bash
   ssh-keyscan 192.168.1.103 | grep ed25519  # get the key
   # Add to secrets/secrets.nix, then:
   agenix -r  # re-encrypt all secrets for new recipients
   ```

4. Install:
   ```bash
   make install NODE=agent2
   make status  # verify it joined
   ```

The install script auto-detects hardware (CPU, disk, network driver) and generates `hardware-configuration.nix` if it doesn't exist.

## Installer ISO

`make iso` builds a minimal NixOS live ISO into `result-iso/iso/`. The ISO uses the nixpkgs revision that this flake pins. To build it from a consumer repository, run `nix build github:josecriane/nixos-k8s#installer-iso -o result-iso`.

The live system starts `sshd` and accepts the login `nixos` with the password `nixos`. `make install` uses these credentials to copy your SSH key, so no console step is necessary after boot. The ISO only boots the machine. `nixos-anywhere` installs the closure of the flake, so the version of the ISO does not set the version of the installed system.

Do not leave a machine on the live system longer than necessary. The password is public and the user `nixos` has sudo without a password.

To write the ISO to a USB stick:

```bash
make iso
sudo dd if=result-iso/iso/nixos-minimal-*.iso of=/dev/sdX bs=4M status=progress oflag=sync
```

If you copy the ISO to a Ventoy stick, run `sync` before you remove the stick. A partial copy boots but fails to mount `/nix/.ro-store`.

## Multi-node with kubeadm

With `kubernetes.engine = "kubeadm"`, NixOS `services.kubernetes` handles the control plane and generates its own PKI on the bootstrap server. The CA and a bootstrap token end up in `/var/lib/kubernetes/secrets/{ca.pem,apitoken.secret}`. Worker nodes need both files before `certmgr` starts (certmgr uses them to sign kubelet/kube-proxy client certs against cfssl on the master); without them kubelet loops on missing client certificates.

To keep this fully declarative, run once after installing the bootstrap:

```bash
make install NODE=<bootstrap>
make sync-bootstrap-secrets NODE=<bootstrap>
# git add secrets/kubernetes-ca.age secrets/kubernetes-apitoken.age
# git commit + push
```

`make sync-bootstrap-secrets` SSHes into the bootstrap, copies `ca.pem` and `apitoken.secret` into an agenix-encrypted pair (`kubernetes-ca.age`, `kubernetes-apitoken.age`) encrypted for every host key in `secrets/secrets.nix`. From then on every worker (`make install NODE=<worker>`) picks the decrypted files up on first activation and joins the cluster without manual scp.

The `age.secrets` block for those two files is guarded by `builtins.pathExists`, so a repo that has never run `sync-bootstrap-secrets` (or a single-node setup with no workers) still evaluates. Once the pair exists, every worker decrypts them to `/var/lib/kubernetes/secrets/{ca.pem,apitoken.secret}` on activation.

### Firewall ports

`kubeadm.nix` opens the ports that multi-node clusters need, restricted to cluster nodes and pod/service CIDRs:

| Port | Use |
|------|-----|
| 6443 / 10257 / 10259 | apiserver, controller-manager, scheduler (server role) |
| 2379 / 2380 | etcd peer + client (HA server role) |
| 8888 | cfssl API (workers authenticate their CSR against this) |
| 10250 | kubelet |
| 9100 | node-exporter (hostNetwork, scraped cross-node) |
| 8472/UDP | VXLAN overlay (Flannel) |

### Load balancer mode

`kubernetes.loadBalancer` selects how `LoadBalancer` Services get an address:

| Mode | Behaviour | When |
|------|-----------|------|
| `metallb` (default) | MetalLB in L2 mode hands out IPs from `metallbPoolStart`-`metallbPoolEnd`. Traefik is pinned to `traefikIP`. | LAN clusters with a spare IP range |
| `servicelb` | K3s klipper-lb is left enabled and publishes Services on the node IPs via hostPort. MetalLB is not deployed and `traefikIP` is unused. | A single host with one public IP (VPS), where an L2 pool makes no sense |

`servicelb` requires `engine = "k3s"`; an assertion enforces it.

Traefik is published with `externalTrafficPolicy: Local` in this mode. Klipper
otherwise SNATs, which would make every request look like it came from a pod IP
and render access logs and IP-based blocking useless. The trade-off is that only
nodes running a Traefik pod answer on 80/443, which is the intended shape for a
single-host deployment. On a multi-node `servicelb` cluster, point DNS at the node
that runs Traefik or override the policy in your own values.

### MetalLB L2 election

`L2Advertisement` is pinned to the bootstrap node via `nodeSelectors: kubernetes.io/hostname: <bootstrap>`. Without the pin, joining a new worker triggers a re-election of the gratuitous ARP owner and L2 networks frequently keep a stale ARP cache, blackholing the LB IP until speakers are restarted. Keeping the announcement on a single stable node avoids that flap.

If you move the bootstrap role to another node, bump the `L2Advertisement` accordingly (the module picks up the current bootstrap from `cluster.bootstrapNode`).

## Included services

All services are optional, toggled in `config.nix`. They deploy as Helm charts automatically.

| Service | Toggle | URL | Notes |
|---------|--------|-----|-------|
| Docker Registry | `services.docker-registry = true` | `registry.<sub>.<domain>` | Private registry. Anonymous pulls, authenticated push (BasicAuth via `registry-htpasswd.age`). Web UI at `registry-ui.<sub>.<domain>` (auth required). |
| Docker Mirror | `services.docker-mirror = true` | `mirror.<sub>.<domain>` + cluster-internal | Pull-through cache for Docker Hub. BasicAuth reuses `registry-htpasswd.age`. Docker Hub upstream creds in `docker-mirror-proxy.age` (two lines: user + PAT) avoid the anonymous rate limit. Cluster pods reach it without auth at `docker-mirror-docker-registry.container-mirror.svc.cluster.local:5000`. |
| GitHub Runners | `services.github-runners = true` | - | Self-hosted ARC runners with Docker-in-Docker. Egress restricted via NetworkPolicy (see security notes below). |
| Longhorn | `storage.longhorn.enable = true` | `longhorn.<sub>.<domain>` (opt-in) | Replicated block storage. Host prereqs on every node (open-iscsi + kernel modules) applied automatically. UI ingress is opt-in via `storage.longhorn.ingress`. |
| Monitoring | `services.monitoring = true` | `grafana.<sub>.<domain>` (+ optional `prometheus.`, `alertmanager.`) | kube-prometheus-stack + Loki + Promtail. Scrapes kubelet, node-exporter, and smartctl_exporter. Dashboards loaded from ConfigMaps labelled `grafana_dashboard=1`. Prometheus/Alertmanager ingresses only created when `monitoring.<name>.middlewares` is non-empty. |

### Docker Registry config

Anonymous pulls, BasicAuth for push (and for the UI). Credentials live in `secrets/registry-htpasswd.age`.

Generate the htpasswd file and encrypt it:

```bash
nix-shell -p apacheHttpd --run 'htpasswd -Bc /tmp/htpasswd ci'
agenix -e secrets/registry-htpasswd.age < /tmp/htpasswd
rm /tmp/htpasswd
```

Add more users with `htpasswd -B /tmp/htpasswd <user>` (without `-c`) before encrypting.

From the CI:

```bash
docker login registry.<sub>.<domain> -u ci
docker push registry.<sub>.<domain>/myimage:tag
```

Rotate credentials: regenerate the htpasswd, re-encrypt, then `make reinstall SVC=docker-registry`.

### GitHub Actions runners config

**Recommended: GitHub App auth** (minimal scopes, short-lived tokens)

1. Create a GitHub App in your org (`https://github.com/organizations/<org>/settings/apps/new`) with permissions:
   - **Repository**: `Actions: Read`, `Metadata: Read`
   - **Organization**: `Self-hosted runners: Read and write`
2. Generate a private key (`.pem`), note the App ID, install the app on your org and note the Installation ID.
3. Configure:

```nix
services.github-runners = true;
github-runners = {
  configUrl = "https://github.com/your-org";
  maxRunners = 5;
  runnerName = "self-hosted-linux";
  githubApp = {
    appId = 1234567;
    installationId = 87654321;
  };
};
```

4. Encrypt the App private key:

```bash
agenix -e secrets/github-app-key.age < /path/to/app-private-key.pem
```

**Fallback: fine-grained PAT** (omit the `githubApp` block)

```bash
echo "ghp_xxxx" | agenix -e secrets/github-pat.age
```

Use a fine-grained PAT scoped to `Self-hosted runners: Read and write` on the target org/repo. Avoid classic PATs with broad scopes.

Runners include Docker-in-Docker support. When `docker-mirror` is enabled, DinD is configured to use the mirror automatically via cluster-internal DNS (no external exposure).

Set `github-runners.aptMirror` (e.g. `"http://es.archive.ubuntu.com/ubuntu"`) to point `apt` inside runner jobs at a different Ubuntu mirror, for both the archive and security suites. The runner rewrites `/etc/apt/sources.list.d/ubuntu.sources` at startup, so steps running on the runner benefit; jobs using their own `container:` image keep that image's sources.

### Security considerations for runners

DinD runs as a **privileged** container, which is equivalent to giving the workflow root on the host node. The module mitigates this by applying a `NetworkPolicy` that restricts egress from the runner namespace:

| Allowed | Blocked |
|---------|---------|
| DNS (kube-system CoreDNS) | kube-apiserver |
| Docker mirror (cluster-internal) | kubelet on nodes |
| Traefik (for registry push) | Other namespaces (cert-manager, calico-system, ...) |
| Internet (public IPs only) | LAN and all RFC1918 private networks |

Remaining risk: a workflow that manages to escape DinD still has root on the node where the runner pod is scheduled. To minimize impact:

- **Use dedicated worker nodes for runners**: in multi-node clusters, taint the control-plane nodes so runner pods can only schedule on workers. A node compromise then only affects a worker, not the cluster control plane.
- **Limit who can trigger runs**: use branch protection rules, restrict `pull_request_target`, and avoid running untrusted PRs from external contributors.
- **Prefer rootless builders for image builds**: replace `docker build` with kaniko or buildah in workflow steps where possible. DinD is only strictly needed when workflows use `docker run`.

### Monitoring manifests

The raw manifests (`smart-exporter`, `nas-smart-exporter`, `nas-node-exporter`) derive their `configHash` from `builtins.hashString "sha256" manifestText`, hashing the manifest string rather than the `pkgs.writeText` derivation that holds it. Hashing the built file would be import-from-derivation, which forces a build during evaluation and breaks the path-signing check `nixos-anywhere` performs while installing. Keep new manifests on the same pattern.

## Adding a service

Declare a Helm chart under `k8s.helmReleases.<name>`. The option generates the `<name>-setup` systemd service with the marker file, the helm install, the ingresses and TLS.

1. Create a module in `modules/kubernetes/apps/`:

   ```nix
   # modules/kubernetes/apps/my-service.nix
   { config, lib, ... }:
   lib.mkIf config.cluster.services.my-service {
     k8s.helmReleases.my-service = {
       namespace = "my-service";
       repo = { name = "my-repo"; url = "https://charts.example.com"; };
       chart = "my-repo/my-service";
       version = "1.0.0";
       tier = "core";              # systemd tier: infrastructure, storage, core, apps, extras
       values = {                  # Nix attrset, converted to YAML automatically
         replicaCount = 2;
         persistence.enabled = true;
       };
       ingresses = [ {             # optional: Traefik IngressRoutes with TLS
         host = "my-service";      # -> my-service.<subdomain>.<domain>
         service = "my-service";
         port = 8080;
       } ];
       waitFor = "my-service";     # optional: wait for the deployment to be ready
       after = [ ];                # optional: units to want and run after
       prepare = "";               # optional: ExecStartPre script, runs on every start
       runtime = "";               # optional: bash before the marker check, to resolve deploy-time values
       runtimeSets = [ ];          # optional: "key=$VAR" strings appended as --set
       preInstall = "";            # optional: bash before helm install
       postInstall = "";           # optional: bash after helm install
     };
   }
   ```

   The release runs only on the bootstrap node unless `bootstrapOnly = false`. `modules/kubernetes/helm-releases.nix` documents every field.

2. Add the module to the `imports` list in `modules/kubernetes/apps/default.nix`. Declare the toggle under `services` in `modules/options.nix` and add it to `config.example.nix`. Every module is imported on every node, and its `lib.mkIf` decides whether it is active.

3. Enable and deploy:
   ```bash
   # In config.nix:
   services.my-service = true;

   make deploy NODE=server1
   ```

## Extension points

When consuming `nixos-k8s` as a flake input, you extend the base cluster through two mechanisms: `mkCluster` arguments and NixOS module options.

### `mkCluster` arguments

| Argument | Type | Purpose |
|----------|------|---------|
| `clusterConfig` | attrset | Your `config.nix` (nodes, domain, services toggles, ...) |
| `hostsPath` | path or string | Directory containing `<nodeName>/default.nix` for each node |
| `secretsPath` | path | Directory with `.age` files and `secrets.nix` |
| `extraModules` | list of modules | Extra NixOS modules loaded on every node (your own `modules/core`, `modules/kubernetes`, etc.) |
| `extraSpecialArgs` | attrset | Extra values merged into `specialArgs` (e.g. pass your own flake inputs into modules) |

Every module (base and extra) receives `k8s` and `inputs` via `specialArgs`, plus anything you add through `extraSpecialArgs`. The cluster configuration is the `cluster` option: modules read `config.cluster`, the current node as `config.cluster.node`, the bootstrap node as `config.cluster.bootstrapNode`, and the secrets directory as `config.cluster.secretsPath`.

### What you own and what the framework owns

| You own | The framework owns |
|---------|--------------------|
| `config.nix`: nodes, domain, network, service toggles | `modules/`: host network, users, security, the Kubernetes engine, the services |
| `hosts/<node>/`: hardware, disk layout, `system.stateVersion` | `scripts/` and the `Makefile` targets |
| `secrets/`: the `.age` files and `secrets.nix` | The setup units, their markers and their tiers |
| Your own modules in `extraModules` | The `cluster.*` and `k8s.*` options |

### NixOS options exposed by the base

The options use two namespaces:

- `cluster.*` holds what you write in `config.nix`. `mkCluster` passes `clusterConfig` to it. Modules only read it.
- `k8s.*` holds what modules set for other modules: releases, users, storage, cleanup and SMART. Set these options in your own modules, not in `config.nix`.

Modules define `k8s.*` inside `lib.mkIf` blocks that read `config.cluster`. A definition of `cluster.*` inside such a block causes infinite recursion.

The `description` of each option in the source documents its fields. The examples below show common uses.

**`k8s.users`** (`modules/core/users.nix`)

```nix
k8s.users = {
  kubectlSetenv = true;   # adds SETENV to the sudo kubectl rule (preserves KUBECONFIG env)
  extraSudoCommands = [   # appended to the wheel sudo rule
    { command = "/run/current-system/sw/bin/systemctl restart my-svc.service"; options = [ "NOPASSWD" ]; }
  ];
};
```

If `secrets/admin-password-hash.age` is not present, the module skips `hashedPasswordFile` and sudo rules (makes the admin hash strictly optional for downstream use).

**`k8s.storage.nfs`** (`modules/kubernetes/infrastructure/nfs-storage.nix`)

```nix
k8s.storage.nfs = {
  namespace = "media";                  # namespace that owns the shared PVC
  pvcName = "shared-data";              # PVC name; PV is <pvcName>-pv
  localDataPath = "/var/lib/media";     # host path when storage.useNFS = false
  directoryLayout = [                   # subdirs created before binding the PVC
    "torrents/movies" "torrents/tv"
    "media/movies" "media/tv"
    "backups"
  ];
  extraMountUnits = [ "mnt-nas2.mount" ]; # extra NFS mounts to wait for (useNFS only)
};
```

Use this when you want the shared PVC in a specific namespace, with a project-specific folder layout, or to gate on extra NAS mounts.

**`k8s.smart.*`** (`modules/core/smart.nix`)

```nix
k8s.smart = {
  enable = true;              # smartd + periodic health/temperature/space checks
  tempThreshold = 55;         # Celsius above which a warning is logged
  usageThreshold = 85;        # filesystem usage percent above which a warning is logged
  monitoredPaths = [ "/" ];   # paths checked by the disk-space timer
  exporter = {
    enable = true;            # smartctl_exporter for Prometheus (defaults to monitoring toggle)
    port = 9633;
    openFirewall = false;     # true opens LAN-wide; cluster nodes + pod/service CIDRs are always allowed
  };
};
```

The exporter skips iSCSI virtual disks (e.g. Longhorn replica attachments), so the metric stream stays clean on cluster nodes that also serve as Longhorn workers. Periodic health/temperature checks apply the same filter. If `exporter.enable = true` without a cluster, set `openFirewall = true` so Prometheus can reach port 9633.

**`monitoring` in `config.nix`** (`modules/kubernetes/apps/monitoring/`)

```nix
monitoring = {
  storageClass = "longhorn";                     # optional; overrides default SC for all monitoring PVCs
  grafana.middlewares      = [ ];                # Grafana self-auths (OIDC / login page)
  prometheus.middlewares   = [                   # empty list = no ingress created
    { name = "forward-auth"; namespace = "traefik-system"; }
  ];
  alertmanager.middlewares = [
    { name = "forward-auth"; namespace = "traefik-system"; }
  ];
};
```

Grafana is exposed at `grafana.<sub>.<domain>`. Prometheus and Alertmanager ingresses are only created when their respective `middlewares` lists are non-empty (they have no built-in auth, so empty = no ingress). Toggling a middleware list back to empty after a deploy deletes the stale IngressRoute automatically.

**`k8s.cleanup.serviceMap`** (`modules/kubernetes/infrastructure/cleanup.nix`)

```nix
k8s.cleanup.serviceMap.my-service.extraCleanup = ''
  $KUBECTL delete middleware -n traefik-system my-service-auth --ignore-not-found
'';
```

On the bootstrap node, the `k8s-cleanup` service removes every `/var/lib/<unit>-done` marker whose `<unit>` (a `*-setup` service) no longer exists in the configuration. A disabled service therefore runs its full setup again when it is enabled. For each service in `serviceMap` whose `config.cluster.services.<name>` is false, `k8s-cleanup` also runs `extraCleanup`. K8s resources themselves are scaled down (not deleted) to preserve PVCs.

A marker of a setup unit must be `/var/lib/<unit>-done`, for example `/var/lib/my-service-setup-done` for `my-service-setup.service`.

### Example: minimal consumer flake

```nix
{
  inputs.nixos-k8s.url = "github:your-user/nixos-k8s";

  outputs = { self, nixos-k8s, ... }: {
    nixosConfigurations = nixos-k8s.lib.mkCluster {
      clusterConfig = import ./config.nix;
      hostsPath = "${self}/hosts";
      secretsPath = ./secrets;
      extraModules = [ ./modules/my-services.nix ];
    };
  };
}
```

Where `./modules/my-services.nix` is a regular NixOS module that can read `config.cluster`, set `k8s.storage.nfs.directoryLayout`, append to `k8s.cleanup.serviceMap`, and define its own systemd services ordered against the `k3s-*.target` tiers.

## Boot sequence

**Bootstrap server:**

1. Network up, static IP, dnsmasq starts
2. `k3s-network-check` verifies connectivity
3. K3s starts with `--cluster-init` (HA) or as single server
4. **Tier 1**: CNI, MetalLB (metallb mode only), Traefik, TLS secret, local-path-provisioner (parallel)
5. **Tier 2**: NFS mounts, PV/PVC creation
6. **Tier 3-5**: Your services

**Other servers / agents:**

1. Network up, verify bootstrap server reachable
2. K3s joins cluster using shared token
3. CNI bridge fixer starts
4. Node appears in `kubectl get nodes`

## Disk encryption

Each node can optionally use LUKS encryption on its root partition. The EFI partition stays unencrypted (required for boot).

### Configuration

Add `encryption` to a node in `config.nix`:

```nix
nodes = {
  server1 = {
    ip = "192.168.1.100";
    role = "server";
    bootstrap = true;
    encryption = {
      enable = true;
      unlock = "ssh";    # or "tpm"
      sshPort = 2222;    # only used with unlock = "ssh"
    };
  };
};
```

### Unlock methods

**SSH unlock** (`unlock = "ssh"`): the node boots into a minimal initrd with an SSH server. You connect and type the passphrase to continue boot. Best for maximum security where you accept manual intervention after every reboot.

```bash
# After reboot, connect to the initrd SSH server:
ssh -p 2222 root@192.168.1.100

# Once connected, unlock the disk:
systemd-tty-ask-password-agent --query

# Type the LUKS passphrase when prompted. The node will continue booting
# and the SSH session will close automatically.
```

The initrd SSH server uses port 2222 by default (configurable via `sshPort`) and accepts the same admin SSH keys defined in `adminSSHKeys`. The node gets its static IP during initrd so it's reachable on the network before the root filesystem is unlocked. Make sure the network driver for your hardware is included in `boot.initrd.availableKernelModules` (the install script detects this automatically).

**TPM unlock** (`unlock = "tpm"`): automatic unlock using the machine's TPM2 chip. The encryption key is sealed to the hardware and firmware state. No manual intervention needed, nodes reboot unattended. If someone removes the disk and puts it in another machine, it can't be read.

After the first install, enroll the TPM key:

```bash
make enroll-tpm NODE=server1
```

The command SSHes into the node, reads the LUKS passphrase you set during install, and runs `systemd-cryptenroll` against `disk-main-root` bound to PCRs `0+7` (firmware + Secure Boot state). The passphrase you set during install stays as a fallback if TPM unlock fails (e.g. after a firmware update).

Run it once per node. Subsequent reboots unlock without prompting.

### Comparison

| | SSH unlock | TPM unlock |
|---|---|---|
| Manual intervention on reboot | Yes | No |
| Survives power outage unattended | No | Yes |
| Protects against disk theft | Yes | Yes |
| Protects against boot tampering | No (passphrase can be phished) | Yes (bound to firmware state) |
| Requires TPM2 hardware | No | Yes |

### Mixed setups

Different nodes can use different methods. For example, the bootstrap server with SSH unlock for maximum security, and agents with TPM for unattended restarts:

```nix
nodes = {
  server1 = {
    ip = "192.168.1.100";
    role = "server";
    bootstrap = true;
    encryption = { enable = true; unlock = "ssh"; };
  };
  agent1 = {
    ip = "192.168.1.102";
    role = "agent";
    bootstrap = false;
    encryption = { enable = true; unlock = "tpm"; };
  };
  agent2 = {
    ip = "192.168.1.103";
    role = "agent";
    bootstrap = false;
    # No encryption on this node
  };
};
```

## Security posture

The defaults aim for a reasonable security/ergonomics balance for a homelab / small team cluster. Highlights:

**User and sudo**
- Admin user is fully declarative (`users.mutableUsers = false`) with a password hash from `admin-password-hash.age`. Manual `passwd`/`usermod` changes are reset on every activation.
- `sudo` requires a password for interactive use. Only specific commands used by the Makefile are `NOPASSWD`: `systemctl status/start/stop/restart *-setup.service`, `journalctl`, `kubectl`, and `rm -f /var/lib/*-setup-done`.
- `make deploy` prompts once for the sudo password (passed to the remote via `--ask-sudo-password`).
- Root login disabled (`root.hashedPassword = "!"`).

**Kubernetes API access**
- The cluster-admin kubeconfig is NOT copied to the admin's home directory. Use `sudo kubectl` (kubectl is in the NOPASSWD list; `KUBECONFIG` is preserved via `env_keep`).

**Network**
- Kubelet's port 10250 is NOT open to all interfaces. It's restricted via nftables rules to cluster node IPs + pod/service CIDRs.
- SSH hardened (no passwords, no root, modern KEX/ciphers, fail2ban).
- Kernel sysctl hardening (rp_filter, no source routing, no redirects, etc.).

**TLS**
- Wildcard TLS secret lives in a single namespace (`traefik-system`). The default `TLSStore` makes it available to all IngressRoutes without copying the private key into every app namespace.
- HTTPS enforced: HTTP is redirected to HTTPS permanently (308) and `Strict-Transport-Security` is set on all HTTPS responses (1 year, includeSubDomains, preload).
- Certificate rotation is automatic: re-encrypt `tls-cert.age`/`tls-key.age` with agenix, deploy, and the upload service re-runs because a content-hash marker detects the change.

**Supply chain**
- External manifests (Flannel, local-path-provisioner) are fetched via `pkgs.fetchurl` with SHA-256 pinning, so the hash is verified at build time. Helm charts are pinned to exact versions.
- Docker registry accepts anonymous pulls but requires BasicAuth (htpasswd via agenix) for push and UI access.
- Docker mirror is cluster-internal only (no external ingress).
- GitHub runners authenticate to GitHub via a GitHub App (short-lived tokens) by default; a fine-grained PAT is accepted as fallback.
- Runner pods have a restrictive `NetworkPolicy` that blocks the Kubernetes API, kubelet, other namespaces, and the LAN. Outbound allowed only to DNS, the docker mirror/registry, and public internet.

**Agenix secret ordering**
- The NixOS users activation waits for agenix (`system.activationScripts.users.deps = [ "agenixInstall" ]`), so `hashedPasswordFile` sees the decrypted file at activation time instead of locking the account.

## DNS setup

For services to be reachable at `*.<subdomain>.<domain>` (e.g. `registry.k8s.example.com`), your local DNS must resolve the wildcard to the Traefik LoadBalancer IP (`traefikIP` in `config.nix`).

### pfSense (Unbound)

On pfSense with Unbound DNS Resolver:

1. Go to **Services > DNS Resolver**
2. Scroll to **Custom options** and add:

```
server:
local-data: "<subdomain>.<domain>. A <traefikIP>"
local-zone: "<subdomain>.<domain>." redirect
```

For example, with `subdomain = "k8s"`, `domain = "example.com"`, and `traefikIP = "192.168.1.200"`:

```
server:
local-data: "k8s.example.com. A 192.168.1.200"
local-zone: "k8s.example.com." redirect
```

This makes any `*.k8s.example.com` query resolve to the Traefik IP. Traefik then routes each subdomain to the correct service based on IngressRoute rules.

### Pi-hole

Pi-hole uses dnsmasq, which supports wildcard DNS natively.

1. SSH into your Pi-hole
2. Create a custom config file:

```bash
sudo nano /etc/dnsmasq.d/04-k8s-wildcard.conf
```

3. Add the wildcard entry:

```
address=/<subdomain>.<domain>/<traefikIP>
```

For example:

```
address=/k8s.example.com/192.168.1.200
```

4. Restart dnsmasq:

```bash
sudo pihole restartdns
```

This resolves `k8s.example.com` and all its subdomains to the Traefik IP. The config file persists across Pi-hole updates.

## Hardware

Edit `hosts/<node>/hardware-configuration.nix` per machine:

- **AMD**: `boot.kernelModules = [ "kvm-amd" ]` + `hardware.cpu.amd.updateMicrocode = true`
- **Intel**: `boot.kernelModules = [ "kvm-intel" ]` + `hardware.cpu.intel.updateMicrocode = true`
- **Disk**: set `disko.devices.disk.main.device` to your disk

The install script auto-detects these values when installing from a live USB.

## License

MIT
