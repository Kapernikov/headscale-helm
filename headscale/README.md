# headscale

A Helm chart for deploying Headscale, an open-source implementation of the Tailscale control server.

![Version: 0.2.0](https://img.shields.io/badge/Version-0.2.0-informational?style=flat-square) ![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square) ![AppVersion: 0.29.9](https://img.shields.io/badge/AppVersion-0.29.9-informational?style=flat-square)

## Client Container

This Helm chart includes an optional client container that runs a Tailscale client (`tailscaled`) alongside the Headscale server. This client automatically registers with the Headscale server using a pre-authenticated key, simplifying the initial setup for testing or demonstration purposes.

The client container is configured to:
- Start the `tailscaled` daemon in the background.
- Use `tailscale up` to connect to the Headscale server.
- Optionally advertise routes to act as a subnet router.
- Optionally advertise itself as an exit node.

You can enable or disable the client container via the `client.enabled` value in `values.yaml`. Configure subnet routing with `client.advertiseRoutes` and exit node functionality with `client.exitNode`.

**Warning:** Using the client as an exit node (or advertising `0.0.0.0/0` and `::/0` routes) exposes all Kubernetes pods and services to nodes using this exit node. This is usually not recommended. Only enable this if you understand the security implications.

### DaemonSet Mode

Setting `client.daemonset=true` deploys the client as a DaemonSet with `hostNetwork: true`, giving every node direct tailnet connectivity. This is useful when nodes need to reach tailnet IPs directly (e.g. pulling images from a private registry on the tailnet).

**Risk analysis — steps to take before enabling DaemonSet mode:**

- **Verify no subnet overlap.** The tailscale CGNAT range (`100.64.0.0/10`) and any subnets advertised by other tailscale nodes must not overlap with your cluster's pod CIDR, service CIDR, or node network. Overlapping ranges will cause unpredictable routing and can make pods or services unreachable.
- **Have a recovery plan.** DaemonSet mode modifies the host network stack directly. If something goes wrong (misconfigured DNS, route conflicts, tailscale crash), nodes can become unreachable over the cluster network. Ensure you have **out-of-band access** to every node (IPMI, cloud serial console, physical console) before enabling this mode.
- **Keep `client.acceptDns: false`** (the default). With `true`, tailscale takes over the client pod's DNS and cluster names stop resolving in it. See the [accept-dns](#accept-dns-clientacceptdns) section below.
- **Cilium users: prevent XDP crash on `tailscale0`.** The DaemonSet creates a `tailscale0` TUN device on each node. Cilium discovers all host interfaces and tries to attach XDP (eBPF) programs to them, but TUN devices do not support XDP. This causes Cilium to crash with `attaching XDP program to interface tailscale0: failed` (level=fatal), taking down pod networking on the node. The simplest fix is to set `loadBalancer.acceleration: best-effort` in your Cilium Helm values — this makes Cilium skip XDP on devices that don't support it instead of crashing. Alternatively, use `devices` to whitelist only the interfaces Cilium should manage, or `bpf.exclude-devices` to blacklist `tailscale0`.

**Warning:** DaemonSet mode uses host networking and runs on every node, directly modifying the host network stack. This means:

- The tailscale interface is created on the **host**, not inside a pod network namespace.
- The chart runs the client with `--accept-dns=false` by default (`client.acceptDns`), so tailscale leaves DNS alone.
- IP forwarding (`net.ipv4.ip_forward`) is already enabled on Kubernetes nodes, so the chart does not set it in DaemonSet mode.
- **Route advertisement in DaemonSet mode:** When `client.advertiseRoutes` is set together with `client.daemonset=true`, every node will advertise the same routes as a subnet router. Headscale will pick one node as the primary router and use the others as failover. This is usually not what you want — it adds redundant subnet routers without real load balancing. If you need subnet routing, consider using the default Deployment mode (single replica) instead.

### accept-dns (`client.acceptDns`)

The chart passes `--accept-dns=false` to the in-cluster client by default.

With `--accept-dns=true` (tailscale's own default), tailscaled rewrites the client container's `/etc/resolv.conf` to `nameserver 100.100.100.100` with `search <dns.base_domain>`. MagicDNS forwards every non-tailnet name to headscale's global nameservers (`config.dns.nameservers.global`, `1.1.1.1` and `8.8.8.8` by default), and they answer NXDOMAIN for `*.svc.cluster.local`. The pod's cluster search domains are gone too. In the client this breaks:

- every cluster name, including the headscale Service the client logs in to, so the client cannot reconnect after the headscale server restarts;
- in DaemonSet mode the same, because the kubelet gives a `hostNetwork` pod its own `/etc/resolv.conf` too (`dnsPolicy: ClusterFirstWithHostNet`). The chart does not mount the node's `/etc/resolv.conf` or D-Bus, so tailscaled changes only that per-pod file. In kind the node's own `/etc/resolv.conf` stayed unchanged.

No workload uses the client's resolver: other pods keep cluster DNS, and in DaemonSet mode the node (kubelet, container runtime) keeps its own. MagicDNS in the client only helps the client process itself, so the chart turns it off.

Pushing a split-DNS route for `cluster.local` from headscale (`dns.nameservers.split`) is not a substitute. It applies to the whole tailnet, so every laptop and phone would send `cluster.local` queries to the kube-dns IP, which they usually cannot reach, and the client would still lose its cluster search domains.

Set `client.acceptDns: true` only if the client itself must resolve MagicDNS names. Set `"unset"` to pass no flag, in which case tailscale keeps whatever preference is stored in the client state (`true` on a first login).

**Default changed:** earlier chart releases defaulted to `"unset"`, which meant `true` for a new client. After upgrading, the restarted client applies `--accept-dns=false` to its stored state and its pod resolves cluster names again. To keep the old behaviour, set `client.acceptDns: true`.

### Client readiness

The client pod is Ready only while tailscaled holds a live session with the control server: `tailscale status --json` must report `BackendState: Running` **and** `Self.Online: true`. `BackendState` alone stays `Running` while the client cannot reach headscale, so a disconnected client used to stay `1/1 Ready`.

The probe runs every 10s and allows 6 failures, so a client turns NotReady after about a minute without a control connection. A headscale restart (typically 10–30s) does not flip it. A client that turns NotReady recovers on its own once the server is back. There is no liveness probe: restarting the client does not bring an unreachable server back, and during a long server outage it would put every client into CrashLoopBackOff.

### Firewall mode and extra environment (`client.firewallMode`, `client.extraEnv`)

tailscaled programs netfilter (the `ts-*` chains that do SNAT and forwarding for
subnet routes and exit nodes). The `tailscale/tailscale` image links `iptables` to
`iptables-legacy`; on hosts whose kernel has no legacy xtables (for example **Talos
Linux**), tailscaled then logs `iptables -t filter -N ts-input ... exit status 3`
and creates no chains. Routes still show as approved and primary, but traffic from
the tailnet to the advertised subnets is dropped. Set `client.firewallMode:
nftables` (which sets `TS_DEBUG_FIREWALL_MODE`) to fix this; `auto` and `iptables`
are also accepted, and leaving it empty keeps tailscale's default.

`client.extraEnv` adds any other environment variables to the tailscale container,
in both Deployment and DaemonSet mode:

```yaml
client:
  firewallMode: nftables
  extraEnv:
    - name: TS_DEBUG_MTU
      value: "1280"
```

## Client-only mode (join an external headscale)

Set `server.enabled=false` to deploy *only* the Tailscale client and join an
external headscale (for example, a central headscale reached over the internet).
All server-side resources are skipped. ACLs and subnet-route approval live on the
remote headscale and are managed by its administrator. The Tailscale Kubernetes
operator does not work with headscale, so this mode is the supported way to join
external clusters.

```yaml
server:
  enabled: false
client:
  enabled: true
  daemonset: true
  loginServer: https://headscale.example.com
  # Provide a preauth key minted on the remote headscale, either inline:
  authKey: tskey-auth-xxxxxxxxxxxx
  # ...or by referencing an existing Secret:
  # authKeySecret:
  #   name: my-headscale-authkey
  #   key: authkey
  # For a self-signed / private-CA remote, mount its CA (empty = system bundle):
  # caSecretName: remote-headscale-ca
```

A publicly-trusted remote certificate (e.g. Let's Encrypt) needs no extra
configuration — the client's system CA bundle already trusts it. Only set
`caSecretName` when the remote headscale uses a self-signed or private-CA
certificate.

### Creating the preauth key

Mint **one** key on the remote headscale and share it across the whole cluster —
you do **not** need a key per node. In DaemonSet mode every node runs
`tailscale up` with the same key, so it must be **reusable**. Give it a long
expiration so future and replacement nodes keep enrolling (headscale has no true
"never"; the in-cluster path of this chart uses `87600h` ≈ 10 years).

Run on the remote headscale (server side):

```bash
# Create a user/namespace to own the nodes (once)
headscale users create k8s-ext

# Look up its numeric id
headscale users list

# Create a reusable, long-lived, tagged preauth key for that user
headscale preauthkeys create -u <user-id> --reusable --expiration 87600h --tags tag:k8s-ext
```

Then put the printed key in the chart (inline `client.authKey`, or a Secret
referenced by `client.authKeySecret`).

**Why `--tags` matters — node-key expiry is separate from key expiry.** Even with
a long-lived *key*, each enrolled *node* gets a node key that expires on the
server's default schedule (commonly 180 days), after which the node is logged out
and must re-authenticate. **Tagged nodes have key-expiry disabled**, so tagging the
key keeps the cluster enrolled indefinitely. It is also required if you advertise
routes, since route auto-approval keys off tags. The tag must be declared in the
remote headscale's ACL policy under `tagOwners`, for example:

```json
{
  "tagOwners": {
    "tag:k8s-ext": ["k8s-ext"]
  }
}
```

Do **not** use `--ephemeral`: ephemeral nodes are removed when they go offline,
which is wrong for long-lived cluster nodes. The chart persists each node's
tailscale state in a `<release>-client-state-<nodeName>` Secret, so a node that
survives a pod restart reuses its state without re-authenticating; only brand-new
nodes consume the key.

## TLS for In-Cluster Client

Tailscale v1.78+ has a [known issue](https://github.com/tailscale/tailscale/issues/15008) where reconnects force HTTPS even when the login server was specified with HTTP. This breaks the in-cluster client that connects to headscale over the cluster network. The chart provides TLS support to work around this, with three modes depending on your setup.

### Mode A: With Ingress (sidecar TLS)

When `ingress.enabled=true` and `client.enabled=true`, the chart adds an nginx TLS sidecar to the headscale server pod. The sidecar auto-generates a self-signed certificate and listens on port 443, proxying to headscale on port 8080. The client uses TOFU (trust on first use) to trust the sidecar certificate.

External clients connect through the ingress as before. The sidecar only serves the in-cluster client.

```yaml
ingress:
  enabled: true
  hosts:
    - host: headscale.example.com
      paths:
        - path: /
          pathType: ImplementationSpecific
tls:
  secretName: headscale-tls  # optional: also configures ingress TLS
client:
  enabled: true
```

### Mode B: Without Ingress (native TLS)

When `ingress.enabled=false` and `tls.secretName` is set, headscale serves TLS natively using the certificate from the secret. The client trusts the CA by mounting `ca.crt` from the same secret (works with cert-manager private CAs and public CAs).

```yaml
ingress:
  enabled: false
tls:
  secretName: headscale-tls  # must contain tls.crt, tls.key, optionally ca.crt
client:
  enabled: true
```

With cert-manager:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: headscale-tls
spec:
  secretName: headscale-tls
  issuerRef:
    name: my-ca-issuer
    kind: ClusterIssuer
  dnsNames:
    - headscale.default.svc.cluster.local
```

### Mode C: No TLS (legacy)

When `tls.secretName` is empty and no ingress is enabled, everything stays HTTP. This is the default.

With current tailscale versions the trigger is a second control-server dial within two minutes of the first: for an `http://` login server on a DNS name, tailscaled then dials only port 443, over TLS, where nothing listens in this mode. Every failed retry restarts the two minutes, so without a workaround the client never reconnects after the server was away (a headscale restart or upgrade, or a client that starts before the server). tailscale skips the port 443 fallback entirely when the `http://` URL holds a private IP address, so in this mode the client logs in to `http://<Service ClusterIP>:<service.port>` instead of the Service name:

- The startup script reads the ClusterIP from the `<FULLNAME>_SERVICE_HOST` variable the kubelet sets (or resolves `<fullname>.<namespace>.svc` if service links are off) before tailscaled starts. The control connection then does not depend on DNS either.
- The ClusterIP must be a private address (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` or `fc00::/7`), because that is what tailscale checks. If your Service CIDR is outside these ranges (some clusters use `100.64.0.0/10`), the script logs a warning and keeps the DNS URL, and reconnects can get stuck as before. Use Mode A or B there.
- A client whose state is logged in to another URL (an older chart version used `http://<fullname>:8080`, or the Service was recreated with a new ClusterIP) logs in again with `tailscale up --force-reauth` and the authkey. headscale keeps the node, its name and its IPs.
- If the Service is recreated while the client runs, the client keeps dialing the old IP until its pod restarts.
- On a pod restart the client already has its state, so the chart applies settings with `tailscale set` instead of logging in again with `tailscale up --authkey`.

The same applies in client-only mode (`server.enabled=false`) when `client.loginServer` is an `http://` URL on a Kubernetes Service name (a host ending in `.svc` or containing `.svc.`): the client dials that Service's ClusterIP. A client-only client that is already logged in with the URL as written (for example by an older chart version) keeps that login, because moving it would need a re-login with your authkey, which may be single-use or expired. Such a client stays affected by the port 443 fallback; to move it, delete its `<fullname>-client-state[-<node>]` Secret and provide a valid authkey. Any other `http://` DNS name is used as given and is still affected by the port 443 fallback; use `https://` or a private IP address for such servers.

The control protocol itself is Noise-encrypted, but the client fetches the server's Noise key over plain HTTP, so Mode A or B is still recommended in production.

### TLS Decision Logic

| `ingress.enabled` | `tls.secretName` | `client.enabled` | Result |
|---|---|---|---|
| true | set | true | Ingress uses secret for external TLS. Sidecar handles internal TLS. Client uses TOFU. |
| true | unset | true | Ingress HTTP-only. Sidecar handles internal TLS. Client uses TOFU. |
| false | set | true | Headscale serves TLS natively. Client trusts `ca.crt` from secret. |
| false | unset | true | Plain HTTP. Client dials the Service ClusterIP (see Mode C). |
| any | any | false | No client deployed. TLS config only affects external access. |

## Persistence

Headscale requires persistence to store its database and noise private key. This chart configures a PersistentVolumeClaim (PVC) to ensure that Headscale's data is not lost across pod restarts or redeployments.

By default, persistence is enabled with a 1Gi volume. You can configure the size, access modes, and storage class through the `persistence` section in `values.yaml`. Set `persistence.existingClaim` to reuse a pre-created PVC. Data is stored at `/var/lib/headscale` inside the container and this mount path is fixed by the chart.

## Ingress

The chart provides an option to expose the Headscale service via an Ingress resource. This allows you to access your Headscale instance from outside the Kubernetes cluster using a domain name.

You can enable Ingress by setting `ingress.enabled` to `true` in `values.yaml`. You can also configure the Ingress class, hosts, TLS settings, and annotations to customize its behavior for your environment.

Important: the Headscale `server_url` must match the external hostname clients use (typically your Ingress host). This chart auto-populates `config.server_url` from the first `ingress.hosts[].host` when `ingress.enabled` is true and `config.server_url` is empty. If you set `config.server_url` explicitly, ensure it matches your Ingress hostname and scheme (https when TLS is enabled), otherwise clients may fail to connect with noise/decrypt errors.

WebSockets must be supported by your ingress for Headscale to work correctly. For ingress-nginx, the chart defaults include annotations enabling WebSockets and long-lived timeouts:

```yaml
ingress:
  annotations:
    nginx.ingress.kubernetes.io/enable-websocket: "true"
    nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"
    nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"
```
If you use another ingress controller, configure equivalent settings to allow WebSocket upgrades and long read/send timeouts.

## Extra DNS Records

Headscale can serve additional MagicDNS entries by pointing `dns.extra_records_path` at a JSON file. The chart wires this up through `extraDnsRecords`, letting you either supply records inline or reference an existing ConfigMap.

- Set `extraDnsRecords.enabled=true` to mount a JSON file and set `dns.extra_records_path`.
- When `extraDnsRecords.configMap.create=true` (default), the chart renders the list under `extraDnsRecords.records` into a ConfigMap.
- To reuse an existing ConfigMap, set `extraDnsRecords.configMap.create=false` and provide the `name`/`key` that contain your JSON payload.

Inline example:

```yaml
extraDnsRecords:
  enabled: true
  path: /etc/headscale/extra-dns-records.json
  records:
    - name: grafana.internal.example.com
      type: A
      value: 100.64.0.10
    - name: prometheus.internal.example.com
      type: A
      value: 100.64.0.10
```

Referencing an existing ConfigMap:

```yaml
extraDnsRecords:
  enabled: true
  configMap:
    create: false
    name: shared-dns-records
    key: records.json
  path: /etc/headscale/extra-dns-records.json
```

## Headscale UI

This chart can optionally deploy the community Headscale UI (`gurucomputing/headscale-ui`).

- Enable by setting `ui.enabled` to `true`.
- A separate `Service` named `<release>-headscale-ui` is created on port `ui.service.port` (default 80).
- When `ingress.enabled=true`, the UI is exposed on the same hostname as Headscale under a subpath (default `/web`). The UI has its own `Ingress` resource that targets the same host as the main ingress, with its path set from `ui.ingress.path`.
- `HEADSCALE_URL` defaults to the external scheme+host from the main Ingress when Ingress is enabled; otherwise it falls back to the internal cluster service. You can override via `ui.headscaleUrl`.
- Optional UI persistence creates a PVC and mounts it at `ui.persistence.mountPath`. Set `ui.persistence.existingClaim` to reuse a pre-created PVC.

Example snippet:

```yaml
ingress:
  enabled: true
  hosts:
    - host: headscale.example.com
      paths:
        - path: /
          pathType: ImplementationSpecific

ui:
  enabled: true
  # Optional override; by default uses https://headscale.example.com when TLS is enabled
  # headscaleUrl: "https://headscale.example.com"
  ingress:
  path: /web
  pathType: ImplementationSpecific
  persistence:
    enabled: true
    mountPath: /var/lib/headscale-ui
    size: 5Gi
```

## Local Testing with kind

For a quick local smoke test you can use [kind](https://kind.sigs.k8s.io). The repository provides `hack/kind-smoke.sh`, which spins up a temporary kind cluster, installs the chart (with sample extra DNS records), verifies readiness, and tears everything down by default.

```console
$ hack/kind-smoke.sh
```

Use `hack/kind-smoke.sh --keep` to retain the cluster for further inspection.

Pass `--with-client` if you also want to deploy the optional Tailscale sidecar and verify the init container flow:

```console
$ hack/kind-smoke.sh --with-client
```

## Disruption Budgets

Every workload deployed by the chart (server, UI, and optional client) now includes a PodDisruptionBudget to describe how voluntary disruptions should be handled. By default each budget sets `maxUnavailable: 1`, which lets Kubernetes evict the single replica when needed (e.g., for node drains) without blocking cluster operations. You can toggle or adjust these budgets through `podDisruptionBudget`, `ui.podDisruptionBudget`, and `client.podDisruptionBudget` in `values.yaml`. Set `enabled: false` to skip creating a budget or provide your own `minAvailable`/`maxUnavailable` values to better match your topology.

## Upgrading to headscale 0.29

This chart now ships headscale `v0.29.9`; earlier releases shipped `v0.28.0`.

**Headscale now enforces a strict upgrade path**: skipping a minor version is
refused, and so is downgrading. Coming from a chart release that shipped
headscale 0.27 or earlier, upgrade one minor at a time — install the chart
version that ships the next headscale minor, let it start once so the database
migrates, then move on.

Breaking changes to check in your own values before upgrading:

- `config.randomize_client_port` was **removed** from the server config;
  headscale refuses to start when it is still set. The toggle now lives in the
  policy file as a top-level `randomizeClientPort` field, so move it to
  `policy.content` (and enable `policy.enabled` if you have no policy yet).
- `config.oidc.expiry` was removed. Use `config.node.expiry`, which applies to
  every registration method, not just OIDC.
- `config.ephemeral_node_inactivity_timeout` is deprecated in favour of
  `config.node.ephemeral.inactivity_timeout`.
- Wildcard `*` in ACL sources and destinations now resolves to the tailnet
  ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) instead of all IPs. Policies
  that really meant "any IP" need `autogroup:danger-all` as a source or
  explicit CIDRs as destinations.
- MagicDNS names change for nodes whose previous name carried a random hash
  suffix (`laptop-abc12xyz`); collisions now get a numeric suffix (`laptop-1`).

Also worth setting when running behind the ingress: headscale 0.29 only honours
`X-Forwarded-For` / `X-Real-IP` / `True-Client-IP` from CIDRs listed in
`config.trusted_proxies` (empty by default). Add your ingress controller's pod
CIDR there if you want real client IPs in the logs.

Patch releases within 0.29 (`v0.29.3` → `v0.29.9`) need no values changes, but note:

- `v0.29.7` is a security release. Upstream also asks you to upgrade your
  Tailscale clients to v1.104.4 or newer, especially if you use Tailscale SSH;
  that fix runs in `tailscaled`, not in headscale.
- Since `v0.29.4`, an invalid `config.oidc.issuer` or a missing
  `config.oidc.client_id` / `client_secret` makes headscale refuse to start
  instead of failing at login time.
- `v0.29.9` is built with Go 1.27.5, fixing vulnerabilities in `net/http`,
  `encoding/json` and `mime`.
- Since `v0.29.7`, metrics are served only on `config.metrics_listen_addr`
  (headscale's default `127.0.0.1:9090`), no longer through the Noise protocol.

## Installing the Chart

To install the chart with the release name `my-release`:

```console
$ helm repo add foo-bar http://charts.foo-bar.com
$ helm install my-release foo-bar/headscale
```

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| client.acceptDns | bool | <code>false</code> | tailscale --accept-dns for the in-cluster client. Defaults to false: with true, tailscaled points the client pod's /etc/resolv.conf at MagicDNS (100.100.100.100), which forwards to headscale's global nameservers, so *.svc.cluster.local names stop resolving in the client, including the headscale Service it logs in to. Set true only if the client itself must resolve MagicDNS names. "unset" passes no flag, so tailscale keeps the stored preference (true on a first login). |
| client.acceptRoutes | string | <code>"unset"</code> | Override accept-routes flag. When true, the client accepts subnet routes advertised by other nodes on the tailnet. Defaults to tailscale's built-in default (false) when left as "unset". |
| client.advertiseRoutes | list | <code>[]</code> | Routes to advertise to the Tailscale network. When configured, IP forwarding is enabled and the client acts as a subnet router. WARNING: Using 0.0.0.0/0 or ::/0 (exit node mode) will also expose all Kubernetes pods and services to clients using this exit node. |
| client.authKey | string | <code>""</code> | Inline preauth key for external mode. The chart creates a Secret from it. Mutually exclusive with authKeySecret. Only valid when server.enabled=false. |
| client.authKeySecret | object | <code>{"key":<wbr>"authkey",<wbr>"name":<wbr>""}</code> | Reference an existing Secret holding the preauth key (external mode). Mutually exclusive with authKey. Only valid when server.enabled=false. |
| client.caSecretName | string | <code>""</code> | Optional Secret containing a ca.crt to trust the external headscale's TLS certificate (self-signed / private CA). Empty = rely on the system CA bundle (covers Let's Encrypt and other public CAs). Only valid when server.enabled=false. |
| client.daemonset | bool | <code>false</code> | Run the client as a DaemonSet with hostNetwork, giving every node direct tailnet connectivity. Useful when nodes need to reach tailnet IPs directly (e.g. pulling images from a private registry on the tailnet). WARNING: DaemonSet mode uses hostNetwork and runs privileged on every node, modifying the host network stack. Keep client.acceptDns false (the default): with true, tailscale rewrites the client pod's own /etc/resolv.conf (the kubelet gives hostNetwork pods their own copy) and cluster names stop resolving in the client. |
| client.enabled | bool | <code>true</code> | Enable or disable the tailscale client container. |
| client.exitNode | bool | <code>false</code> | Enable exit node functionality. When set to true, the client will advertise itself as an exit node. This requires advertiseRoutes to include at least 0.0.0.0/0 and/or ::/0. |
| client.extraEnv | list | <code>[]</code> | Extra environment variables for the tailscale container (list of EnvVar, valueFrom allowed). Applies to both the Deployment and the DaemonSet. |
| client.firewallMode | string | <code>""</code> | Netfilter backend for tailscaled (sets TS_DEBUG_FIREWALL_MODE). One of "auto", "iptables", "nftables"; empty leaves tailscale's default. Set "nftables" on hosts whose kernel lacks legacy xtables (e.g. Talos), where the image's default iptables-legacy fails to create the ts-* chains and subnet routing silently breaks. |
| client.image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| client.image.repository | string | <code>"tailscale/<wbr>tailscale"</code> |  |
| client.image.tag | string | <code>"stable"</code> |  |
| client.internalTls | object | <code>{"image":<wbr>{"pullPolicy":<wbr>"IfNotPresent",<wbr>"repository":<wbr>"nginx",<wbr>"tag":<wbr>"alpine"}}</code> | TLS sidecar settings for internal client connectivity. Auto-enabled when both client and ingress are active. |
| client.job.cronjob.enabled | bool | <code>false</code> |  |
| client.job.cronjob.schedule | string | <code>"0 3 1 * *"</code> |  |
| client.job.image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| client.job.image.repository | string | <code>"alpine/<wbr>k8s"</code> |  |
| client.job.image.tag | string | <code>"1.30.2"</code> |  |
| client.loginServer | string | <code>""</code> | URL of an EXTERNAL headscale to join (client-only mode). Required when server.enabled=false; FORBIDDEN when server.enabled=true. Include the scheme, e.g. https://headscale.example.com |
| client.podDisruptionBudget | object | <code>{"enabled":<wbr>true,<wbr>"maxUnavailable":<wbr>1}</code> | Pod disruption budget settings for the optional client deployment. |
| client.preauthKeyExpiration | string | <code>"87600h"</code> | Expiration for the client preauthkey. Headscale defaults to 1h when omitted, which causes the in-cluster client to lose connectivity once the key expires. Set to a long duration to keep the client connected across restarts. The key management job is idempotent and only creates a new key when no valid one exists. |
| config.database.sqlite.path | string | <code>"/<wbr>var/<wbr>lib/<wbr>headscale/<wbr>db.sqlite"</code> |  |
| config.database.type | string | <code>"sqlite"</code> |  |
| config.derp.urls[0] | string | <code>"https:<wbr>/<wbr>/<wbr>controlplane.tailscale.com/<wbr>derpmap/<wbr>default"</code> |  |
| config.dns.base_domain | string | <code>"headscale.local"</code> |  |
| config.dns.magic_dns | bool | <code>true</code> |  |
| config.dns.nameservers.global[0] | string | <code>"1.1.1.1"</code> |  |
| config.dns.nameservers.global[1] | string | <code>"8.8.8.8"</code> |  |
| config.dns.override_local_dns | bool | <code>true</code> |  |
| config.listen_addr | string | <code>"0.0.0.0:<wbr>8080"</code> |  |
| config.noise.private_key_path | string | <code>"/<wbr>var/<wbr>lib/<wbr>headscale/<wbr>noise_private.key"</code> |  |
| config.prefixes.v4 | string | <code>"100.64.0.0/<wbr>10"</code> |  |
| config.prefixes.v6 | string | <code>"fd7a:<wbr>115c:<wbr>a1e0:<wbr>:<wbr>/<wbr>48"</code> |  |
| config.server_url | string | <code>""</code> |  |
| configMap.create | bool | <code>true</code> |  |
| derpMap.configMap.create | bool | <code>true</code> |  |
| derpMap.configMap.key | string | <code>"derp-map.yaml"</code> |  |
| derpMap.configMap.name | string | <code>""</code> |  |
| derpMap.content | object | <code>{}</code> |  |
| derpMap.enabled | bool | <code>false</code> |  |
| derpMap.path | string | <code>"/<wbr>etc/<wbr>headscale/<wbr>derp-map.yaml"</code> |  |
| extraDnsRecords.configMap.create | bool | <code>true</code> |  |
| extraDnsRecords.configMap.key | string | <code>"extra-dns-records.json"</code> |  |
| extraDnsRecords.configMap.name | string | <code>""</code> |  |
| extraDnsRecords.enabled | bool | <code>false</code> |  |
| extraDnsRecords.path | string | <code>"/<wbr>etc/<wbr>headscale/<wbr>extra-dns-records.json"</code> |  |
| extraDnsRecords.records | list | <code>[]</code> |  |
| extraVolumeMounts | list | <code>[]</code> |  |
| extraVolumes | list | <code>[]</code> |  |
| forbiddenNodeNames.enabled | bool | <code>false</code> |  |
| forbiddenNodeNames.job.image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| forbiddenNodeNames.job.image.repository | string | <code>"alpine/<wbr>k8s"</code> |  |
| forbiddenNodeNames.job.image.tag | string | <code>"1.30.2"</code> |  |
| forbiddenNodeNames.names[0] | string | <code>"localhost"</code> |  |
| forbiddenNodeNames.schedule | string | <code>"*/<wbr>15 * * * *"</code> |  |
| fullnameOverride | string | <code>""</code> |  |
| image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| image.repository | string | <code>"headscale/<wbr>headscale"</code> |  |
| image.tag | string | <code>"v0.29.9"</code> |  |
| imagePullSecrets | list | <code>[]</code> |  |
| ingress.annotations | object | <code>{}</code> |  |
| ingress.className | string | <code>"nginx"</code> |  |
| ingress.enabled | bool | <code>false</code> |  |
| ingress.hosts[0].host | string | <code>"headscale.local"</code> |  |
| ingress.hosts[0].paths[0].path | string | <code>"/<wbr>"</code> |  |
| ingress.hosts[0].paths[0].pathType | string | <code>"ImplementationSpecific"</code> |  |
| ingress.tls | list | <code>[]</code> |  |
| livenessProbe.failureThreshold | int | <code>3</code> |  |
| livenessProbe.httpGet.path | string | <code>"/<wbr>health"</code> |  |
| livenessProbe.httpGet.port | string | <code>"http"</code> |  |
| livenessProbe.initialDelaySeconds | int | <code>10</code> |  |
| livenessProbe.periodSeconds | int | <code>5</code> |  |
| livenessProbe.timeoutSeconds | int | <code>3</code> |  |
| nameOverride | string | <code>""</code> |  |
| persistence.accessModes[0] | string | <code>"ReadWriteOnce"</code> |  |
| persistence.enabled | bool | <code>true</code> |  |
| persistence.existingClaim | string | <code>""</code> |  |
| persistence.size | string | <code>"1Gi"</code> |  |
| persistence.storageClassName | string | <code>""</code> |  |
| podAnnotations | object | <code>{}</code> |  |
| podDisruptionBudget.enabled | bool | <code>true</code> |  |
| podDisruptionBudget.maxUnavailable | int | <code>1</code> |  |
| podLabels | object | <code>{}</code> |  |
| podSecurityContext.fsGroup | int | <code>1000</code> |  |
| policy.configMap.create | bool | <code>true</code> |  |
| policy.configMap.key | string | <code>"policy.json"</code> |  |
| policy.configMap.name | string | <code>""</code> |  |
| policy.content | object | <code>{}</code> |  |
| policy.enabled | bool | <code>false</code> |  |
| policy.hotReload.enabled | bool | <code>false</code> |  |
| policy.hotReload.image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| policy.hotReload.image.repository | string | <code>"kiwigrid/<wbr>k8s-sidecar"</code> |  |
| policy.hotReload.image.tag | string | <code>"1.30.3"</code> |  |
| policy.path | string | <code>"/<wbr>etc/<wbr>headscale/<wbr>policy.json"</code> |  |
| readinessProbe.failureThreshold | int | <code>3</code> |  |
| readinessProbe.httpGet.path | string | <code>"/<wbr>health"</code> |  |
| readinessProbe.httpGet.port | string | <code>"http"</code> |  |
| readinessProbe.initialDelaySeconds | int | <code>10</code> |  |
| readinessProbe.periodSeconds | int | <code>5</code> |  |
| readinessProbe.timeoutSeconds | int | <code>3</code> |  |
| resources | object | <code>{}</code> |  |
| runtime.socketDir | string | <code>"/<wbr>var/<wbr>run/<wbr>headscale"</code> |  |
| securityContext.allowPrivilegeEscalation | bool | <code>false</code> |  |
| securityContext.capabilities.drop[0] | string | <code>"ALL"</code> |  |
| securityContext.readOnlyRootFilesystem | bool | <code>false</code> |  |
| securityContext.runAsGroup | int | <code>1000</code> |  |
| securityContext.runAsNonRoot | bool | <code>true</code> |  |
| securityContext.runAsUser | int | <code>1000</code> |  |
| server.enabled | bool | <code>true</code> |  |
| service.port | int | <code>8080</code> |  |
| service.type | string | <code>"ClusterIP"</code> |  |
| serviceAccount.annotations | object | <code>{}</code> |  |
| serviceAccount.create | bool | <code>true</code> |  |
| serviceAccount.name | string | <code>""</code> |  |
| tls.secretName | string | <code>""</code> | Name of a Kubernetes TLS Secret (must contain tls.crt, tls.key, optionally ca.crt). |
| ui.configMap.create | bool | <code>true</code> |  |
| ui.configMap.data | object | <code>{}</code> |  |
| ui.configMap.enabled | bool | <code>false</code> |  |
| ui.configMap.key | string | <code>"config.yaml"</code> |  |
| ui.configMap.name | string | <code>""</code> |  |
| ui.configMap.path | string | <code>"/<wbr>app/<wbr>config.yaml"</code> |  |
| ui.containerPort | int | <code>8080</code> |  |
| ui.enabled | bool | <code>false</code> |  |
| ui.extraEnv | list | <code>[]</code> |  |
| ui.headscaleUrl | string | <code>""</code> |  |
| ui.headscaleUrlEnvName | string | <code>"HEADSCALE_URL"</code> |  |
| ui.image.pullPolicy | string | <code>"IfNotPresent"</code> |  |
| ui.image.repository | string | <code>"ghcr.io/<wbr>gurucomputing/<wbr>headscale-ui"</code> |  |
| ui.image.tag | string | <code>"latest"</code> |  |
| ui.ingress.annotations | object | <code>{}</code> |  |
| ui.ingress.host | string | <code>""</code> |  |
| ui.ingress.path | string | <code>"/<wbr>web"</code> |  |
| ui.ingress.pathType | string | <code>"ImplementationSpecific"</code> |  |
| ui.ingress.tls | list | <code>[]</code> |  |
| ui.persistence.accessModes[0] | string | <code>"ReadWriteOnce"</code> |  |
| ui.persistence.enabled | bool | <code>false</code> |  |
| ui.persistence.existingClaim | string | <code>""</code> |  |
| ui.persistence.mountPath | string | <code>"/<wbr>var/<wbr>lib/<wbr>headscale-ui"</code> |  |
| ui.persistence.size | string | <code>"1Gi"</code> |  |
| ui.persistence.storageClassName | string | <code>""</code> |  |
| ui.podDisruptionBudget.enabled | bool | <code>true</code> |  |
| ui.podDisruptionBudget.maxUnavailable | int | <code>1</code> |  |
| ui.service.port | int | <code>8080</code> |  |
| ui.service.type | string | <code>"ClusterIP"</code> |  |

----------------------------------------------
Autogenerated from chart metadata using [helm-docs v1.16.1](https://github.com/norwoodj/helm-docs/releases/v1.16.1)
