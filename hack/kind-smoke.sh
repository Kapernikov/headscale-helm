#!/usr/bin/env bash

# Simple local smoke test for the headscale Helm chart using kind.
# The script creates a temporary kind cluster (unless one already exists),
# installs the chart with extra DNS records and a static DERP map enabled,
# and verifies that headscale renders them correctly. The cluster is deleted
# on success unless --keep is supplied or the cluster pre-existed.

set -euo pipefail

ROOT_DIR=$(
  cd -- "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1
  pwd -P
)

CLUSTER_NAME="headscale-kind"
KEEP_CLUSTER=0
WITH_CLIENT=0
WITH_CLIENT_DAEMONSET=0
WITH_TLS=0
WITH_TLS_SIDECAR=0
WITH_HOT_RELOAD=0
WITH_EXTERNAL_CLIENT=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --cluster-name NAME   Override kind cluster name (default: ${CLUSTER_NAME})
  --keep                Do not delete the cluster after the test finishes
  --with-client         Enable the optional Tailscale client with advertiseRoutes
  --with-client-daemonset  Enable client in DaemonSet mode with hostNetwork
  --with-tls            Enable TLS Mode B (native TLS, no ingress) with self-signed cert
  --with-tls-sidecar    Enable TLS Mode A (ingress + nginx sidecar) with TOFU
  --with-hot-reload     Enable policy hot-reload sidecar (k8s-sidecar)
  --with-external-client   Deploy a server release, then a separate client-only release that joins it
  -h, --help            Show this help message

Environment variables:
  KIND_CLUSTER_NAME     Alternative way to set --cluster-name
  KEEP_CLUSTER          When set to 1, behaves like --keep
  WITH_CLIENT           When set to 1, behaves like --with-client
  WITH_CLIENT_DAEMONSET When set to 1, behaves like --with-client-daemonset
  WITH_TLS              When set to 1, behaves like --with-tls
  WITH_TLS_SIDECAR      When set to 1, behaves like --with-tls-sidecar
  WITH_HOT_RELOAD       When set to 1, behaves like --with-hot-reload
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cluster-name)
      [[ $# -ge 2 ]] || { echo "Missing value for --cluster-name" >&2; exit 1; }
      CLUSTER_NAME="$2"
      shift 2
      ;;
    --keep)
      KEEP_CLUSTER=1
      shift
      ;;
    --with-client)
      WITH_CLIENT=1
      shift
      ;;
    --with-client-daemonset)
      WITH_CLIENT_DAEMONSET=1
      shift
      ;;
    --with-tls)
      WITH_TLS=1
      shift
      ;;
    --with-tls-sidecar)
      WITH_TLS_SIDECAR=1
      shift
      ;;
    --with-hot-reload)
      WITH_HOT_RELOAD=1
      shift
      ;;
    --with-external-client)
      WITH_EXTERNAL_CLIENT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

CLUSTER_NAME=${KIND_CLUSTER_NAME:-$CLUSTER_NAME}
if [[ ${KEEP_CLUSTER:-0} -eq 1 ]]; then
  KEEP_CLUSTER=1
fi
if [[ ${WITH_CLIENT:-0} -eq 1 ]]; then
  WITH_CLIENT=1
fi
if [[ ${WITH_CLIENT_DAEMONSET:-0} -eq 1 ]]; then
  WITH_CLIENT_DAEMONSET=1
fi
if [[ ${WITH_TLS:-0} -eq 1 ]]; then
  WITH_TLS=1
fi
if [[ ${WITH_TLS_SIDECAR:-0} -eq 1 ]]; then
  WITH_TLS_SIDECAR=1
fi
if [[ ${WITH_HOT_RELOAD:-0} -eq 1 ]]; then
  WITH_HOT_RELOAD=1
fi
if [[ ${WITH_EXTERNAL_CLIENT:-0} -eq 1 ]]; then
  WITH_EXTERNAL_CLIENT=1
fi

REQUIRED_BINS=(kind kubectl helm jq)
if [[ $WITH_TLS -eq 1 ]]; then
  REQUIRED_BINS+=(openssl)
fi
for bin in "${REQUIRED_BINS[@]}"; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "Missing dependency: $bin" >&2
    exit 1
  fi
done

CREATED_CLUSTER=0
if kind get clusters | grep -qx "$CLUSTER_NAME"; then
  echo "[kind] Reusing existing cluster '$CLUSTER_NAME'"
else
  echo "[kind] Creating cluster '$CLUSTER_NAME'"
  kind create cluster --name "$CLUSTER_NAME" --wait 90s
  CREATED_CLUSTER=1
fi

KUBECTL_CONTEXT="kind-${CLUSTER_NAME}"
kubectl config use-context "$KUBECTL_CONTEXT" >/dev/null

TMP_VALUES=$(mktemp)
TMP_TLS_DIR=$(mktemp -d)
cleanup() {
  rm -f "$TMP_VALUES"
  rm -rf "$TMP_TLS_DIR"
  if [[ $CREATED_CLUSTER -eq 1 && $KEEP_CLUSTER -eq 0 ]]; then
    echo "[kind] Deleting cluster '$CLUSTER_NAME'"
    kind delete cluster --name "$CLUSTER_NAME"
  elif [[ $KEEP_CLUSTER -eq 1 ]]; then
    echo "[kind] Cluster '$CLUSTER_NAME' retained (--keep set)"
  else
    echo "[kind] Cluster '$CLUSTER_NAME' pre-existed; leaving untouched"
  fi
}
trap cleanup EXIT

# Regression check for issue #40: restart the client workload once it has logged
# in, so the new pod starts from the existing kube state Secret, and require that
# it becomes Ready and online again. Restarting with stored state made tailscaled
# dial control twice within two minutes, after which it only tried port 443 and
# hung forever against a plain-HTTP server.
assert_client_survives_restart() {
  local ns=$1 workload=$2
  echo "[verify:restart] Waiting for the client state Secret in '$ns'"
  local found=0
  for _ in $(seq 1 40); do
    if kubectl get secrets -n "$ns" -o name | grep -q 'secret/headscale-client-state'; then
      found=1
      break
    fi
    sleep 3
  done
  if [[ $found -ne 1 ]]; then
    echo "[ERROR] No client state Secret in '$ns'; cannot test a restart with existing state" >&2
    exit 1
  fi

  echo "[verify:restart] Restarting $workload in '$ns'"
  kubectl rollout restart "$workload" -n "$ns"
  if ! kubectl rollout status "$workload" -n "$ns" --timeout=3m; then
    echo "[ERROR] $workload did not become Ready again after a restart (issue #40)" >&2
    kubectl get pods -n "$ns" -l app.kubernetes.io/component=client >&2 || true
    local pod
    for pod in $(kubectl get pods -n "$ns" -l app.kubernetes.io/component=client -o name); do
      kubectl logs "$pod" -n "$ns" -c tailscale --tail=15 >&2 2>/dev/null || true
    done
    exit 1
  fi

  local pod online=""
  pod=$(kubectl get pods -n "$ns" -l app.kubernetes.io/component=client -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null)][0].metadata.name')
  for _ in $(seq 1 30); do
    online=$(kubectl exec -n "$ns" "$pod" -c tailscale -- \
      tailscale --socket=/var/run/tailscale/tailscaled.sock status --json 2>/dev/null |
      jq -r '.Self.Online' 2>/dev/null || true)
    [[ "$online" == "true" ]] && break
    sleep 2
  done
  if [[ "$online" != "true" ]]; then
    echo "[ERROR] Restarted client $pod is not online (Self.Online=$online)" >&2
    kubectl logs "$pod" -n "$ns" -c tailscale --tail=20 >&2 2>/dev/null || true
    exit 1
  fi
  echo "[verify:restart] Restarted client $pod is Ready and online"
}

# With accept-dns, tailscaled points the client's /etc/resolv.conf at MagicDNS,
# whose upstreams answer NXDOMAIN for cluster names. The chart defaults to
# --accept-dns=false; require that cluster names still resolve in every client
# pod once it is up, by short name (search domains) and as an FQDN.
assert_client_cluster_dns() {
  local ns=$1 pod corp
  for pod in $(kubectl get pods -n "$ns" -l app.kubernetes.io/component=client -o json |
    jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name'); do
    corp=$(kubectl exec -n "$ns" "$pod" -c tailscale -- \
      tailscale --socket=/var/run/tailscale/tailscaled.sock debug prefs 2>/dev/null |
      jq -r '.CorpDNS' 2>/dev/null || true)
    if [[ "$corp" != "false" ]]; then
      echo "[ERROR] client $pod has CorpDNS=$corp; expected accept-dns=false" >&2
      exit 1
    fi
    local name
    for name in kubernetes.default.svc kubernetes.default.svc.cluster.local; do
      if ! kubectl exec -n "$ns" "$pod" -c tailscale -- getent hosts "$name" >/dev/null 2>&1; then
        echo "[ERROR] client $pod cannot resolve $name; its resolv.conf:" >&2
        kubectl exec -n "$ns" "$pod" -c tailscale -- cat /etc/resolv.conf >&2 || true
        exit 1
      fi
    done
    echo "[verify:dns] client $pod resolves cluster names (CorpDNS=false)"
  done
}

# Wait until every running client pod in $1 reports Self.Online=true, for up to
# $2 seconds. Prints the pods that never came online and returns 1 on timeout.
wait_clients_online() {
  local ns=$1 timeout=$2 deadline pods pod online pending
  deadline=$((SECONDS + timeout))
  while :; do
    pending=""
    pods=$(kubectl get pods -n "$ns" -l app.kubernetes.io/component=client -o json |
      jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name')
    for pod in $pods; do
      online=$(kubectl exec -n "$ns" "$pod" -c tailscale -- \
        tailscale --socket=/var/run/tailscale/tailscaled.sock status --json 2>/dev/null |
        jq -r '.Self.Online' 2>/dev/null || true)
      [[ "$online" == "true" ]] || pending+=" $pod"
    done
    if [[ -n "$pods" && -z "$pending" ]]; then
      return 0
    fi
    if (( SECONDS >= deadline )); then
      for pod in ${pending:-$pods}; do
        echo "[ERROR] client $pod in '$ns' is not online; last log lines:" >&2
        kubectl logs "$pod" -n "$ns" -c tailscale --tail=15 >&2 2>/dev/null || true
      done
      return 1
    fi
    sleep 5
  done
}

# Restart the headscale server in $2 and require the clients in $1 to come back
# online. With a plain-HTTP login server on a DNS name, the client's reconnect
# dials within two minutes of each other are forced to port 443 (TLS), where
# nothing listens, and the client never recovers (tailscale/tailscale#15008).
assert_client_survives_server_restart() {
  local ns=$1 server_ns=$2
  echo "[verify:server-restart] Waiting for the clients in '$ns' to be online"
  if ! wait_clients_online "$ns" 120; then
    echo "[ERROR] clients in '$ns' were not online before the server restart" >&2
    exit 1
  fi
  local before after started
  before=$(client_ready_transitions "$ns")
  started=$SECONDS
  echo "[verify:server-restart] Restarting deployment/headscale in '$server_ns'"
  kubectl rollout restart deployment/headscale -n "$server_ns"
  kubectl rollout status deployment/headscale -n "$server_ns" --timeout=3m
  if ! wait_clients_online "$ns" 180; then
    echo "[ERROR] clients in '$ns' did not reconnect after the headscale server restarted" >&2
    exit 1
  fi
  echo "[verify:server-restart] Clients in '$ns' are online again $((SECONDS - started))s after the server restart"
  # The readiness probe tolerates about a minute offline; a short server
  # restart must not have flipped any client pod to NotReady and back.
  after=$(client_ready_transitions "$ns")
  if [[ "$before" != "$after" ]]; then
    echo "[ERROR] a client pod changed readiness during a $((SECONDS - started))s server restart (flapping):" >&2
    echo "[ERROR]   before: $before" >&2
    echo "[ERROR]   after:  $after" >&2
    exit 1
  fi
  echo "[verify:server-restart] Client pods stayed Ready during the restart"
}

# Print "<pod>=<Ready lastTransitionTime>" for the running client pods in $1.
client_ready_transitions() {
  kubectl get pods -n "$1" -l app.kubernetes.io/component=client -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null) |
      "\(.metadata.name)=\((.status.conditions // [])[] | select(.type == "Ready") | .lastTransitionTime)"] | sort | join(" ")'
}

# Wait up to $3 seconds for every running client pod in $1 to have Ready=$2.
wait_clients_ready() {
  local ns=$1 want=$2 timeout=$3 deadline states
  deadline=$((SECONDS + timeout))
  while :; do
    states=$(kubectl get pods -n "$ns" -l app.kubernetes.io/component=client -o json |
      jq -r '[.items[] | select(.metadata.deletionTimestamp == null) |
        ((.status.conditions // [])[] | select(.type == "Ready") | .status)] | unique | join(",")')
    [[ "$states" == "$want" ]] && return 0
    (( SECONDS >= deadline )) && return 1
    sleep 5
  done
}

# The client readiness probe must follow the control connection: with the
# server gone, BackendState stays Running but Self.Online turns false. Scale the
# server in $2 to 0 and require the clients in $1 to turn NotReady, then bring
# it back and require them Ready and online again.
assert_client_readiness_tracks_server() {
  local ns=$1 server_ns=$2
  echo "[verify:readiness] Scaling deployment/headscale in '$server_ns' to 0"
  kubectl scale deployment/headscale -n "$server_ns" --replicas=0
  if ! wait_clients_ready "$ns" False 240; then
    echo "[ERROR] client pods in '$ns' stayed Ready with the headscale server down" >&2
    kubectl get pods -n "$ns" -l app.kubernetes.io/component=client >&2 || true
    kubectl scale deployment/headscale -n "$server_ns" --replicas=1
    exit 1
  fi
  echo "[verify:readiness] Client pods in '$ns' are NotReady while the server is down"
  kubectl scale deployment/headscale -n "$server_ns" --replicas=1
  kubectl rollout status deployment/headscale -n "$server_ns" --timeout=3m
  if ! wait_clients_ready "$ns" True 180 || ! wait_clients_online "$ns" 60; then
    echo "[ERROR] client pods in '$ns' did not become Ready and online after the server came back" >&2
    kubectl get pods -n "$ns" -l app.kubernetes.io/component=client >&2 || true
    exit 1
  fi
  echo "[verify:readiness] Client pods in '$ns' are Ready and online again"
}

# TLS flags imply client
if [[ $WITH_TLS -eq 1 || $WITH_TLS_SIDECAR -eq 1 ]]; then
  WITH_CLIENT=1
fi
# Hot-reload needs a policy ConfigMap; imply --with-client for advertiseRoutes
if [[ $WITH_HOT_RELOAD -eq 1 ]]; then
  WITH_CLIENT=1
fi

cat <<EOF >"$TMP_VALUES"
extraDnsRecords:
  enabled: true
  records:
    - name: smoke.internal.test
      type: A
      value: 100.64.0.42
derpMap:
  enabled: true
  content:
    regions:
      900:
        regionID: 900
        regionCode: smoke
        regionName: Smoke DERP
        nodes:
          - name: smoke-derp
            regionID: 900
            hostName: derp.smoke.test
EOF

if [[ $WITH_CLIENT_DAEMONSET -eq 1 ]]; then
  cat <<'EOF' >>"$TMP_VALUES"
client:
  enabled: true
  daemonset: true
EOF
elif [[ $WITH_CLIENT -eq 1 ]]; then
  cat <<'EOF' >>"$TMP_VALUES"
client:
  enabled: true
  advertiseRoutes:
    - "10.99.0.0/24"
EOF
else
  cat <<'EOF' >>"$TMP_VALUES"
client:
  enabled: false
EOF
fi

# TLS Mode B: generate a self-signed CA + server cert and create K8s TLS secret
if [[ $WITH_TLS -eq 1 ]]; then
  echo "[tls] Generating self-signed CA and server certificate"
  # CA
  openssl req -x509 -newkey rsa:2048 -keyout "$TMP_TLS_DIR/ca.key" -out "$TMP_TLS_DIR/ca.crt" \
    -days 365 -nodes -subj "/CN=headscale-smoke-ca" 2>/dev/null
  # Server cert signed by CA
  openssl req -newkey rsa:2048 -keyout "$TMP_TLS_DIR/tls.key" -out "$TMP_TLS_DIR/tls.csr" \
    -nodes -subj "/CN=headscale" \
    -addext "subjectAltName=DNS:headscale,DNS:headscale.headscale,DNS:headscale.headscale.svc,DNS:headscale.headscale.svc.cluster.local" 2>/dev/null
  openssl x509 -req -in "$TMP_TLS_DIR/tls.csr" -CA "$TMP_TLS_DIR/ca.crt" -CAkey "$TMP_TLS_DIR/ca.key" \
    -CAcreateserial -out "$TMP_TLS_DIR/tls.crt" -days 365 \
    -extfile <(printf "subjectAltName=DNS:headscale,DNS:headscale.headscale,DNS:headscale.headscale.svc,DNS:headscale.headscale.svc.cluster.local") 2>/dev/null

  echo "[tls] Creating headscale namespace and TLS secret"
  kubectl create namespace headscale 2>/dev/null || true
  kubectl delete secret headscale-tls -n headscale 2>/dev/null || true
  kubectl create secret generic headscale-tls -n headscale \
    --from-file=tls.crt="$TMP_TLS_DIR/tls.crt" \
    --from-file=tls.key="$TMP_TLS_DIR/tls.key" \
    --from-file=ca.crt="$TMP_TLS_DIR/ca.crt"

  cat <<'EOF' >>"$TMP_VALUES"
tls:
  secretName: headscale-tls
EOF
fi

# TLS Mode A: ingress + sidecar (no real ingress controller needed, tests sidecar + TOFU)
if [[ $WITH_TLS_SIDECAR -eq 1 ]]; then
  cat <<'EOF' >>"$TMP_VALUES"
ingress:
  enabled: true
  className: nginx
  hosts:
    - host: headscale.smoke.test
      paths:
        - path: /
          pathType: ImplementationSpecific
EOF
fi

if [[ $WITH_HOT_RELOAD -eq 1 ]]; then
  cat <<'EOF' >>"$TMP_VALUES"
policy:
  hotReload:
    enabled: true
EOF
fi

if helm status headscale -n headscale >/dev/null 2>&1; then
  echo "[helm] Existing headscale release detected; uninstalling"
  helm uninstall headscale -n headscale --wait || true
fi

echo "[helm] Installing headscale chart into namespace 'headscale'"
helm upgrade --install headscale "$ROOT_DIR/headscale" \
  --namespace headscale \
  --create-namespace \
  --wait \
  --timeout 10m \
  -f "$TMP_VALUES"

echo "[kubectl] Checking deployment readiness"
kubectl rollout status deployment/headscale -n headscale --timeout=2m

if [[ $WITH_CLIENT -eq 1 || $WITH_CLIENT_DAEMONSET -eq 1 ]]; then
  echo "[kubectl] Waiting for client auth secret (created by init container)"
  for _ in $(seq 1 40); do
    if kubectl get secret headscale-client-authkey -n headscale >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done
  if ! kubectl get secret headscale-client-authkey -n headscale >/dev/null 2>&1; then
    echo "[WARN] headscale-client-authkey secret not found; tailscale client login may fail"
  fi
  if [[ $WITH_CLIENT_DAEMONSET -eq 1 ]]; then
    echo "[kubectl] Checking client daemonset readiness"
    kubectl rollout status daemonset/headscale-client -n headscale --timeout=3m
  else
    echo "[kubectl] Checking client deployment readiness"
    kubectl rollout status deployment/headscale-client -n headscale --timeout=3m
  fi

  if [[ $WITH_CLIENT_DAEMONSET -eq 1 ]]; then
    assert_client_survives_restart headscale daemonset/headscale-client
  else
    assert_client_survives_restart headscale deployment/headscale-client
  fi
  assert_client_cluster_dns headscale
  assert_client_survives_server_restart headscale headscale
  assert_client_readiness_tracks_server headscale headscale
fi

echo "[verify] Ensuring extra_records_path is present in rendered config"
CONFIG_YAML=$(kubectl get configmap headscale -n headscale -o jsonpath='{.data.config\.yaml}')
if ! grep -q 'extra_records_path: /etc/headscale/extra-dns-records.json' <<<"$CONFIG_YAML"; then
  echo "[ERROR] extra_records_path entry missing in config.yaml" >&2
  exit 1
fi

echo "[verify] Ensuring extra DNS ConfigMap contains our record"
EXTRA_JSON=$(kubectl get configmap headscale-extra-dns -n headscale -o jsonpath='{.data.extra-dns-records\.json}')
if ! grep -q 'smoke.internal.test' <<<"$EXTRA_JSON"; then
  echo "[ERROR] Expected DNS record not found in headscale-extra-dns ConfigMap" >&2
  exit 1
fi

echo "[verify] Ensuring derp.paths is present in rendered config"
if ! grep -q 'paths:' <<<"$CONFIG_YAML"; then
  echo "[ERROR] derp.paths entry missing in config.yaml" >&2
  exit 1
fi
if ! grep -q '/etc/headscale/derp-map.yaml' <<<"$CONFIG_YAML"; then
  echo "[ERROR] DERP map path missing from config.yaml" >&2
  exit 1
fi

echo "[verify] Ensuring DERP map ConfigMap contains our region"
DERP_YAML=$(kubectl get configmap headscale-derp-map -n headscale -o jsonpath='{.data.derp-map\.yaml}')
if ! grep -q 'derp.smoke.test' <<<"$DERP_YAML"; then
  echo "[ERROR] Expected DERP node not found in headscale-derp-map ConfigMap" >&2
  exit 1
fi

echo "[verify] Ensuring DERP map contains 'regions:' key from values"
if ! grep -q '^regions:' <<<"$DERP_YAML"; then
  echo "[ERROR] DERP map is missing top-level 'regions:' key" >&2
  exit 1
fi

echo "[verify] Ensuring DERP map region keys are numeric (not quoted strings)"
if grep -qE "['\"]900['\"]:" <<<"$DERP_YAML"; then
  echo "[ERROR] DERP map region key 900 is quoted as a string instead of a bare integer" >&2
  exit 1
fi
if ! grep -qE '900:' <<<"$DERP_YAML"; then
  echo "[ERROR] DERP map region key 900 not found as an unquoted integer" >&2
  exit 1
fi

if [[ $WITH_CLIENT -eq 1 ]]; then
  echo "[verify] Ensuring client ServiceAccount exists"
  if ! kubectl get serviceaccount headscale-client -n headscale >/dev/null 2>&1; then
    echo "[ERROR] Client ServiceAccount 'headscale-client' not found" >&2
    exit 1
  fi

  echo "[verify] Ensuring client state secret is created by tailscaled"
  for _ in $(seq 1 20); do
    if kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done
  if ! kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
    echo "[WARN] Client state secret not found; tailscaled may not have written state yet"
  fi

  echo "[verify] Ensuring client pod includes tailscaled container"
  if ! kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].spec.containers[0].name}' | grep -q 'tailscale'; then
    echo "[ERROR] Tailscale container not found in client deployment" >&2
    exit 1
  fi

  echo "[verify] Ensuring policy ConfigMap exists with autoApprovers"
  POLICY_JSON=$(kubectl get configmap headscale-policy -n headscale -o jsonpath='{.data.policy\.json}')
  if ! grep -q 'autoApprovers' <<<"$POLICY_JSON"; then
    echo "[ERROR] autoApprovers not found in policy ConfigMap" >&2
    exit 1
  fi
  if ! grep -q '10.99.0.0/24' <<<"$POLICY_JSON"; then
    echo "[ERROR] Expected route 10.99.0.0/24 not found in policy ConfigMap" >&2
    exit 1
  fi
  if ! grep -q 'tag:in-cluster-client' <<<"$POLICY_JSON"; then
    echo "[ERROR] Expected tag:in-cluster-client not found in policy ConfigMap" >&2
    exit 1
  fi

  echo "[verify] Ensuring policy.path is set in headscale config"
  if [[ $WITH_HOT_RELOAD -eq 1 ]]; then
    EXPECTED_POLICY_PATH="/etc/headscale/policy/policy.json"
  else
    EXPECTED_POLICY_PATH="/etc/headscale/policy.json"
  fi
  if ! grep -q "path: $EXPECTED_POLICY_PATH" <<<"$CONFIG_YAML"; then
    echo "[ERROR] Expected policy.path '$EXPECTED_POLICY_PATH' not found in config.yaml" >&2
    exit 1
  fi
fi

if [[ $WITH_CLIENT_DAEMONSET -eq 1 ]]; then
  echo "[verify] Ensuring client runs as DaemonSet"
  if ! kubectl get daemonset headscale-client -n headscale >/dev/null 2>&1; then
    echo "[ERROR] Client DaemonSet 'headscale-client' not found" >&2
    exit 1
  fi

  echo "[verify] Ensuring client pods have hostNetwork enabled"
  HOST_NET=$(kubectl get daemonset headscale-client -n headscale -o jsonpath='{.spec.template.spec.hostNetwork}')
  if [[ "$HOST_NET" != "true" ]]; then
    echo "[ERROR] hostNetwork is not enabled on client DaemonSet" >&2
    exit 1
  fi

  echo "[verify] Ensuring client pods have dnsPolicy=ClusterFirstWithHostNet"
  DNS_POLICY=$(kubectl get daemonset headscale-client -n headscale -o jsonpath='{.spec.template.spec.dnsPolicy}')
  if [[ "$DNS_POLICY" != "ClusterFirstWithHostNet" ]]; then
    echo "[ERROR] dnsPolicy is '$DNS_POLICY' instead of ClusterFirstWithHostNet" >&2
    exit 1
  fi

  echo "[verify] Ensuring client pod includes tailscale container"
  if ! kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].spec.containers[0].name}' | grep -q 'tailscale'; then
    echo "[ERROR] Tailscale container not found in client daemonset" >&2
    exit 1
  fi
fi

if [[ $WITH_CLIENT -eq 1 ]]; then
  echo "[verify] Testing init container idempotency with second helm upgrade"
  helm upgrade headscale "$ROOT_DIR/headscale" \
    --namespace headscale \
    -f "$TMP_VALUES" \
    --wait --timeout 5m

  echo "[verify] Checking ensure-authkey init container completed"
  CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
  INIT_STATUS=$(kubectl get pod "$CLIENT_POD" -n headscale -o jsonpath='{.status.initContainerStatuses[?(@.name=="ensure-authkey")].state.terminated.reason}')
  if [[ "$INIT_STATUS" == "Completed" ]]; then
    echo "[verify] ensure-authkey init container completed successfully"
  else
    echo "[ERROR] ensure-authkey init container did not complete (status: $INIT_STATUS)" >&2
    kubectl logs "$CLIENT_POD" -n headscale -c ensure-authkey --tail=20 2>/dev/null || true
    exit 1
  fi
  echo "[verify] Second helm upgrade completed (init container ran idempotently)"

  # Regression guard: the ensure-authkey init container must REUSE the existing
  # preauth key, not mint a fresh one on every run. A broken 'preauthkeys list'
  # check silently falls through to key creation, which sprawls one key per pod
  # start (and one per node in DaemonSet mode).
  echo "[verify] Ensuring re-running ensure-authkey reuses the existing preauth key"
  SERVER_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.name}')
  count_keys() {
    kubectl exec -n headscale "$SERVER_POD" -c headscale -- \
      headscale preauthkeys list -o json 2>/dev/null |
      jq '[(. // [])[] | select(.user.name == "headscale-system")] | length'
  }
  KEYS_BEFORE=$(count_keys)
  echo "[verify] preauth keys for 'headscale-system' before restart: $KEYS_BEFORE"

  # Recreate the client pod so ensure-authkey runs again from scratch.
  #
  # We wait on the init container to finish, but that is NOT the assertion -- see
  # the checks after this loop. An earlier version of this test waited only on the
  # init container and asserted only that the key COUNT had not grown, reasoning
  # that tailscaled registering was "unrelated to the key logic under test". That
  # reasoning is what let chart v0.5.1 ship broken: it reused a key perfectly
  # (count 1 -> 1, test green) while writing headscale's 27-character masked stub
  # into the secret, which tailscaled rejects with "key too short, expected at
  # least 77 chars after prefix". The count measured sprawl; nothing measured
  # whether the key still worked.
  OLD_CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
  kubectl delete pod "$OLD_CLIENT_POD" -n headscale --wait=true

  echo "[verify] Waiting for the replacement ensure-authkey init container to finish"
  INIT_DONE=0
  for _ in $(seq 1 40); do
    NEW_CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$NEW_CLIENT_POD" && "$NEW_CLIENT_POD" != "$OLD_CLIENT_POD" ]]; then
      REASON=$(kubectl get pod "$NEW_CLIENT_POD" -n headscale \
        -o jsonpath='{.status.initContainerStatuses[?(@.name=="ensure-authkey")].state.terminated.reason}' 2>/dev/null || true)
      if [[ "$REASON" == "Completed" ]]; then
        INIT_DONE=1
        break
      fi
    fi
    sleep 3
  done
  if [[ $INIT_DONE -ne 1 ]]; then
    echo "[ERROR] Replacement ensure-authkey init container did not complete" >&2
    kubectl logs "$NEW_CLIENT_POD" -n headscale -c ensure-authkey --tail=30 2>/dev/null || true
    exit 1
  fi
  kubectl logs "$NEW_CLIENT_POD" -n headscale -c ensure-authkey 2>/dev/null | sed 's/^/[verify]   /' || true

  KEYS_AFTER=$(count_keys)
  echo "[verify] preauth keys for 'headscale-system' after restart:  $KEYS_AFTER"
  if [[ "$KEYS_AFTER" -gt "$KEYS_BEFORE" ]]; then
    echo "[ERROR] ensure-authkey created a new preauth key instead of reusing the existing one" >&2
    echo "[ERROR] ($KEYS_BEFORE -> $KEYS_AFTER). This is preauth-key sprawl." >&2
    CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
    kubectl logs "$CLIENT_POD" -n headscale -c ensure-authkey --tail=30 2>/dev/null || true
    exit 1
  fi
  echo "[verify] Preauth key was reused (no sprawl)"

  # The assertion that actually matters: the stored key must be USABLE. headscale
  # >= 0.29 masks the secret portion in 'preauthkeys list', so any logic that
  # copies a listed value into the secret yields something syntactically a key and
  # functionally useless. Check the artefact directly.
  echo "[verify] Ensuring the stored authkey is a real key, not a masked stub"
  STORED_KEY=$(kubectl get secret headscale-client-authkey -n headscale \
    -o jsonpath='{.data.authkey}' 2>/dev/null | base64 -d 2>/dev/null || true)
  STORED_LEN=${#STORED_KEY}
  echo "[verify] stored authkey length: $STORED_LEN"
  if [[ -z "$STORED_KEY" ]]; then
    echo "[ERROR] secret headscale-client-authkey has no authkey" >&2
    exit 1
  fi
  if [[ "$STORED_KEY" == *'***' ]]; then
    echo "[ERROR] stored authkey is a MASKED stub; tailscaled cannot use it." >&2
    echo "[ERROR] This is the chart v0.5.1 failure." >&2
    exit 1
  fi
  if (( STORED_LEN < 60 )); then
    echo "[ERROR] stored authkey is only $STORED_LEN chars; a real key is ~88." >&2
    exit 1
  fi
  echo "[verify] Stored authkey looks usable"

  echo "[verify] Ensuring tailscaled did not reject the authkey"
  sleep 10
  TS_LOG=$(kubectl logs "$NEW_CLIENT_POD" -n headscale -c tailscale --tail=100 2>/dev/null || true)
  for pat in 'failed to parse auth-key' 'invalid pre auth key'; do
    if grep -q "$pat" <<<"$TS_LOG"; then
      echo "[ERROR] authkey rejected: $pat" >&2
      grep "$pat" <<<"$TS_LOG" | tail -3 | sed 's/^/[ERROR]   /' >&2
      exit 1
    fi
  done
  echo "[verify] tailscaled accepted the authkey"

  # The mint lock must not be left behind, or the next cold start waits out the
  # whole stale-lock TTL before it can proceed.
  # Checked explicitly because a missing permission is indistinguishable from a
  # cleanly released lock: both leave no Lease behind. The lease RBAC has to be on
  # the client ServiceAccount, which is what the initContainer runs as -- putting it
  # only on the -client-job SA leaves the init container spinning on Forbidden.
  echo "[verify] Ensuring the client ServiceAccount may manage the mint lock"
  for verb in create get delete; do
    if ! kubectl auth can-i "$verb" leases -n headscale \
      --as=system:serviceaccount:headscale:headscale-client >/dev/null 2>&1; then
      echo "[ERROR] ServiceAccount headscale-client cannot $verb leases;" >&2
      echo "[ERROR] the ensure-authkey mint lock would be silently forbidden." >&2
      exit 1
    fi
  done
  echo "[verify] Client ServiceAccount can manage the mint lock"

  echo "[verify] Ensuring the authkey mint lock was released"
  if kubectl get lease headscale-authkey-lock -n headscale >/dev/null 2>&1; then
    echo "[ERROR] Lease headscale-authkey-lock still exists after a successful run" >&2
    exit 1
  fi
  echo "[verify] Mint lock released"

  # Locking: two runs racing from a clean slate must mint exactly one key between
  # them, not one each. That is the fresh-install case, where no secret exists and
  # every client pod reaches the mint path together.
  echo "[verify] Ensuring concurrent ensure-authkey runs mint only one key"
  kubectl delete secret headscale-client-authkey -n headscale --ignore-not-found >/dev/null
  kubectl delete lease headscale-authkey-lock -n headscale --ignore-not-found >/dev/null
  RACE_BEFORE=$(count_keys)
  # --with-client deploys a Deployment; only --with-client-daemonset makes it a
  # DaemonSet. Ask for whichever this run actually created.
  if kubectl get daemonset headscale-client -n headscale >/dev/null 2>&1; then
    CLIENT_WORKLOAD="daemonset/headscale-client"
  else
    CLIENT_WORKLOAD="deployment/headscale-client"
  fi
  JOB_IMAGE=$(kubectl get "$CLIENT_WORKLOAD" -n headscale \
    -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="ensure-authkey")].image}')
  RACE_TMPL='{"spec":{"serviceAccountName":"headscale-client","containers":[{"name":"r","image":"__IMG__","command":["/scripts/ensure-client-key.sh"],"env":[{"name":"POD_NAME","value":"__NAME__"}],"volumeMounts":[{"name":"s","mountPath":"/scripts","readOnly":true}]}],"volumes":[{"name":"s","configMap":{"name":"headscale-client-job-script","defaultMode":493}}]}}'
  for n in 1 2; do
    OV=${RACE_TMPL//__IMG__/$JOB_IMAGE}
    OV=${OV//__NAME__/authkey-race-$n}
    kubectl run "authkey-race-$n" -n headscale --restart=Never --image="$JOB_IMAGE" \
      --overrides="$OV" >/dev/null 2>&1 &
  done
  wait
  for n in 1 2; do
    kubectl wait --for=jsonpath='{.status.phase}'=Succeeded "pod/authkey-race-$n" \
      -n headscale --timeout=180s >/dev/null 2>&1 || true
    echo "[verify]   --- authkey-race-$n ---"
    kubectl logs "authkey-race-$n" -n headscale 2>/dev/null | sed 's/^/[verify]     /' || true
  done
  RACE_AFTER=$(count_keys)
  MINTED=$((RACE_AFTER - RACE_BEFORE))
  echo "[verify] keys before race: $RACE_BEFORE, after: $RACE_AFTER (minted $MINTED)"
  kubectl delete pod authkey-race-1 authkey-race-2 -n headscale --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if (( MINTED > 1 )); then
    echo "[ERROR] Two concurrent runs minted $MINTED keys; the lock did not serialise them." >&2
    exit 1
  fi
  if (( MINTED < 1 )); then
    echo "[ERROR] Expected exactly one key minted after deleting the secret, got $MINTED." >&2
    exit 1
  fi
  echo "[verify] Lock serialised the concurrent runs (exactly one key minted)"
fi

if [[ $WITH_TLS -eq 1 ]]; then
  echo "[verify:tls] Ensuring headscale config has native TLS settings"
  CONFIG_YAML=$(kubectl get configmap headscale -n headscale -o jsonpath='{.data.config\.yaml}')
  if ! grep -q 'tls_cert_path: /etc/headscale/tls/tls.crt' <<<"$CONFIG_YAML"; then
    echo "[ERROR] tls_cert_path not found in config.yaml" >&2
    exit 1
  fi
  if ! grep -q 'tls_key_path: /etc/headscale/tls/tls.key' <<<"$CONFIG_YAML"; then
    echo "[ERROR] tls_key_path not found in config.yaml" >&2
    exit 1
  fi
  if ! grep -q 'listen_addr: 0.0.0.0:443' <<<"$CONFIG_YAML"; then
    echo "[ERROR] listen_addr not set to 0.0.0.0:443 in config.yaml" >&2
    exit 1
  fi

  echo "[verify:tls] Ensuring service exposes port 443"
  SVC_PORT=$(kubectl get svc headscale -n headscale -o jsonpath='{.spec.ports[0].port}')
  if [[ "$SVC_PORT" != "443" ]]; then
    echo "[ERROR] Service port is $SVC_PORT instead of 443" >&2
    exit 1
  fi

  echo "[verify:tls] Ensuring headscale is serving TLS on port 443"
  # Port-forward and check TLS handshake
  kubectl port-forward svc/headscale -n headscale 18443:443 &
  PF_PID=$!
  sleep 3
  if echo | openssl s_client -connect 127.0.0.1:18443 -servername headscale 2>/dev/null | openssl x509 -noout 2>/dev/null; then
    echo "[verify:tls] TLS handshake successful on port 443"
  else
    echo "[ERROR] TLS handshake failed on port 443" >&2
    kill $PF_PID 2>/dev/null || true
    exit 1
  fi
  kill $PF_PID 2>/dev/null || true

  echo "[verify:tls] Checking client logs for CA trust message"
  CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
  CLIENT_LOGS=$(kubectl logs "$CLIENT_POD" -n headscale -c tailscale 2>/dev/null || true)
  if grep -q 'Trusting CA from TLS secret' <<<"$CLIENT_LOGS"; then
    echo "[verify:tls] Client correctly trusts CA from TLS secret"
  else
    echo "[WARN] Client CA trust message not found in logs (may still be starting)"
    echo "[verify:tls] Client logs:"
    echo "$CLIENT_LOGS" | tail -20
  fi

  echo "[verify:tls] Checking client logs for successful HTTPS login"
  if grep -q 'login-server=https://' <<<"$CLIENT_LOGS"; then
    echo "[verify:tls] Client is using HTTPS login-server URL"
  else
    echo "[WARN] HTTPS login-server URL not found in client logs"
  fi

  echo "[verify:tls] Waiting for client state secret (proves successful TLS connection)"
  for _ in $(seq 1 30); do
    if kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
      echo "[verify:tls] Client state secret found — TLS connection successful!"
      break
    fi
    sleep 5
  done
  if ! kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
    echo "[WARN] Client state secret not found; TLS connection may not have completed yet"
    echo "[verify:tls] Dumping client pod logs for debugging:"
    kubectl logs "$CLIENT_POD" -n headscale --tail=30 2>/dev/null || true
  fi
fi

if [[ $WITH_TLS_SIDECAR -eq 1 ]]; then
  echo "[verify:tls-sidecar] Ensuring server pod has tls-sidecar container"
  SERVER_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.name}')
  CONTAINERS=$(kubectl get pod "$SERVER_POD" -n headscale -o jsonpath='{.spec.containers[*].name}')
  if echo "$CONTAINERS" | grep -q 'tls-sidecar'; then
    echo "[verify:tls-sidecar] TLS sidecar container present"
  else
    echo "[ERROR] tls-sidecar container not found in server pod (containers: $CONTAINERS)" >&2
    exit 1
  fi

  echo "[verify:tls-sidecar] Ensuring init container generated certs"
  INIT_CONTAINERS=$(kubectl get pod "$SERVER_POD" -n headscale -o jsonpath='{.spec.initContainers[*].name}')
  if echo "$INIT_CONTAINERS" | grep -q 'generate-internal-tls'; then
    echo "[verify:tls-sidecar] Init container 'generate-internal-tls' present"
  else
    echo "[ERROR] generate-internal-tls init container not found" >&2
    exit 1
  fi

  echo "[verify:tls-sidecar] Ensuring service exposes both ports 8080 and 443"
  SVC_PORTS=$(kubectl get svc headscale -n headscale -o jsonpath='{.spec.ports[*].port}')
  if echo "$SVC_PORTS" | grep -q '8080' && echo "$SVC_PORTS" | grep -q '443'; then
    echo "[verify:tls-sidecar] Service exposes both 8080 and 443"
  else
    echo "[ERROR] Service ports are '$SVC_PORTS' — expected both 8080 and 443" >&2
    exit 1
  fi

  echo "[verify:tls-sidecar] Ensuring sidecar is serving TLS on port 443"
  kubectl port-forward svc/headscale -n headscale 18443:443 &
  PF_PID=$!
  sleep 3
  if echo | openssl s_client -connect 127.0.0.1:18443 -servername headscale 2>/dev/null | openssl x509 -noout 2>/dev/null; then
    echo "[verify:tls-sidecar] TLS handshake successful on sidecar port 443"
  else
    echo "[ERROR] TLS handshake failed on sidecar port 443" >&2
    kill $PF_PID 2>/dev/null || true
    exit 1
  fi
  kill $PF_PID 2>/dev/null || true

  echo "[verify:tls-sidecar] Checking that sidecar proxies to headscale (health check via HTTPS)"
  kubectl port-forward svc/headscale -n headscale 18443:443 &
  PF_PID=$!
  sleep 2
  HTTP_CODE=$(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1:18443/health || true)
  kill $PF_PID 2>/dev/null || true
  if [[ "$HTTP_CODE" == "200" ]]; then
    echo "[verify:tls-sidecar] Health check via HTTPS sidecar returned 200"
  else
    echo "[WARN] Health check via HTTPS returned $HTTP_CODE (headscale may still be starting)"
  fi

  echo "[verify:tls-sidecar] Ensuring client pod has tofu-cert-fetch init container"
  CLIENT_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
  CLIENT_INIT=$(kubectl get pod "$CLIENT_POD" -n headscale -o jsonpath='{.spec.initContainers[*].name}')
  if echo "$CLIENT_INIT" | grep -q 'tofu-cert-fetch'; then
    echo "[verify:tls-sidecar] Client init container 'tofu-cert-fetch' present"
  else
    echo "[ERROR] tofu-cert-fetch init container not found on client pod" >&2
    exit 1
  fi

  echo "[verify:tls-sidecar] Checking that init container completed successfully"
  INIT_STATUS=$(kubectl get pod "$CLIENT_POD" -n headscale -o jsonpath='{.status.initContainerStatuses[0].state.terminated.reason}')
  if [[ "$INIT_STATUS" == "Completed" ]]; then
    echo "[verify:tls-sidecar] Init container completed — cert was fetched"
  else
    echo "[ERROR] tofu-cert-fetch init container did not complete (status: $INIT_STATUS)" >&2
    kubectl logs "$CLIENT_POD" -n headscale -c tofu-cert-fetch --tail=20 2>/dev/null || true
    exit 1
  fi

  echo "[verify:tls-sidecar] Checking client logs for TOFU trust message"
  CLIENT_LOGS=$(kubectl logs "$CLIENT_POD" -n headscale -c tailscale 2>/dev/null || true)
  if grep -q 'Trusting sidecar TLS certificate (TOFU)' <<<"$CLIENT_LOGS"; then
    echo "[verify:tls-sidecar] Client correctly trusted sidecar cert via TOFU"
  else
    echo "[ERROR] TOFU trust message not found in client logs — cert may not have been mounted" >&2
    echo "[verify:tls-sidecar] Client logs:"
    echo "$CLIENT_LOGS" | tail -20
    exit 1
  fi

  echo "[verify:tls-sidecar] Waiting for client state secret (proves successful TOFU+TLS connection)"
  for _ in $(seq 1 30); do
    if kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
      echo "[verify:tls-sidecar] Client state secret found — TOFU TLS connection successful!"
      break
    fi
    sleep 5
  done
  if ! kubectl get secret headscale-client-state -n headscale >/dev/null 2>&1; then
    echo "[WARN] Client state secret not found; TOFU TLS connection may not have completed yet"
    echo "[verify:tls-sidecar] Dumping client pod logs for debugging:"
    kubectl logs "$CLIENT_POD" -n headscale --tail=30 2>/dev/null || true
  fi
fi

if [[ $WITH_HOT_RELOAD -eq 1 ]]; then
  echo "[verify:hot-reload] Ensuring policy-sync sidecar is running in server pod"
  SERVER_POD=$(kubectl get pods -n headscale -l app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.name}')
  INIT_CONTAINERS=$(kubectl get pod "$SERVER_POD" -n headscale -o jsonpath='{.spec.initContainers[*].name}')
  if echo "$INIT_CONTAINERS" | grep -q 'policy-sync'; then
    echo "[verify:hot-reload] policy-sync sidecar container present"
  else
    echo "[ERROR] policy-sync sidecar not found in server pod (initContainers: $INIT_CONTAINERS)" >&2
    exit 1
  fi

  echo "[verify:hot-reload] Ensuring policy-watcher RBAC resources exist"
  if ! kubectl get role headscale-policy-watcher -n headscale >/dev/null 2>&1; then
    echo "[ERROR] Role 'headscale-policy-watcher' not found" >&2
    exit 1
  fi
  if ! kubectl get rolebinding headscale-policy-watcher -n headscale >/dev/null 2>&1; then
    echo "[ERROR] RoleBinding 'headscale-policy-watcher' not found" >&2
    exit 1
  fi

  echo "[verify:hot-reload] Ensuring policy ConfigMap has headscale-policy label"
  POLICY_LABEL=$(kubectl get configmap headscale-policy -n headscale -o jsonpath='{.metadata.labels.headscale-policy}')
  if [[ "$POLICY_LABEL" != "true" ]]; then
    echo "[ERROR] Policy ConfigMap missing headscale-policy=true label (got: '$POLICY_LABEL')" >&2
    exit 1
  fi

  echo "[verify:hot-reload] Ensuring headscale config uses directory-based policy path"
  CONFIG_YAML=$(kubectl get configmap headscale -n headscale -o jsonpath='{.data.config\.yaml}')
  if ! grep -q 'path: /etc/headscale/policy/policy.json' <<<"$CONFIG_YAML"; then
    echo "[ERROR] policy.path should be /etc/headscale/policy/policy.json for hot-reload mode" >&2
    echo "[ERROR] Got: $(grep 'path:' <<<"$CONFIG_YAML" | head -3)" >&2
    exit 1
  fi

  echo "[verify:hot-reload] Ensuring policy volume is emptyDir (not ConfigMap)"
  VOLUME_TYPE=$(kubectl get pod "$SERVER_POD" -n headscale -o jsonpath='{.spec.volumes[?(@.name=="policy")].emptyDir}')
  if [[ -z "$VOLUME_TYPE" ]]; then
    echo "[ERROR] policy volume is not emptyDir — sidecar won't be able to write" >&2
    exit 1
  fi

  echo "[verify:hot-reload] Waiting for policy-sync sidecar to populate policy file"
  for _ in $(seq 1 30); do
    if kubectl exec "$SERVER_POD" -n headscale -c policy-sync -- test -f /etc/headscale/policy/policy.json 2>/dev/null; then
      echo "[verify:hot-reload] Policy file found at /etc/headscale/policy/policy.json"
      break
    fi
    sleep 2
  done
  if ! kubectl exec "$SERVER_POD" -n headscale -c policy-sync -- test -f /etc/headscale/policy/policy.json 2>/dev/null; then
    echo "[ERROR] policy-sync sidecar did not populate /etc/headscale/policy/policy.json" >&2
    kubectl logs "$SERVER_POD" -n headscale -c policy-sync --tail=20 2>/dev/null || true
    exit 1
  fi
fi

if [[ $WITH_EXTERNAL_CLIENT -eq 1 ]]; then
  echo "[external] Testing client-only mode against a separate server release"
  SRV_NS=hs-server
  CLI_NS=hs-client
  # Use release name "headscale" in each namespace so the chart fullname is
  # predictably "headscale" (release name must contain the chart name).

  # Release A: server only (no client)
  cat <<'EOF' >"$TMP_VALUES.srv"
server:
  enabled: true
client:
  enabled: false
EOF
  echo "[external] Installing server release in namespace $SRV_NS"
  helm upgrade --install headscale "$ROOT_DIR/headscale" \
    --namespace "$SRV_NS" --create-namespace --wait --timeout 5m \
    -f "$TMP_VALUES.srv"
  kubectl rollout status deployment/headscale -n "$SRV_NS" --timeout=2m

  # Mint a real preauth key on the server (mirrors a remote admin handing one over)
  echo "[external] Creating user + preauth key on the server"
  SRV_POD=$(kubectl get pods -n "$SRV_NS" -l app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.name}')
  kubectl exec -n "$SRV_NS" "$SRV_POD" -c headscale -- headscale users create ext-test >/dev/null 2>&1 || true
  EXT_USER_ID=$(kubectl exec -n "$SRV_NS" "$SRV_POD" -c headscale -- headscale users list -o json \
    | jq -r '.[] | select(.name=="ext-test") | .id' | head -n1)
  EXT_KEY=$(kubectl exec -n "$SRV_NS" "$SRV_POD" -c headscale -- \
    headscale preauthkeys create -u "$EXT_USER_ID" --reusable --expiration 24h -o json | jq -r '.key')
  if [[ -z "$EXT_KEY" || "$EXT_KEY" == "null" ]]; then
    echo "[ERROR] Failed to mint preauth key on server" >&2
    exit 1
  fi

  # Hand the key to the client namespace as a Secret (the admin-provides-key flow)
  kubectl create namespace "$CLI_NS" 2>/dev/null || true
  kubectl create secret generic remote-authkey -n "$CLI_NS" \
    --from-literal=authkey="$EXT_KEY" --dry-run=client -o yaml | kubectl apply -f -

  # Release B: client only, joining release A via cross-namespace Service DNS
  cat <<EOF >"$TMP_VALUES.cli"
server:
  enabled: false
client:
  enabled: true
  daemonset: true
  loginServer: http://headscale.${SRV_NS}.svc.cluster.local:8080
  authKeySecret:
    name: remote-authkey
    key: authkey
EOF
  echo "[external] Installing client-only release in namespace $CLI_NS"
  helm upgrade --install headscale "$ROOT_DIR/headscale" \
    --namespace "$CLI_NS" --create-namespace --wait --timeout 5m \
    -f "$TMP_VALUES.cli"

  echo "[external:verify] Ensuring NO server resources exist in client namespace"
  if kubectl get deployment headscale -n "$CLI_NS" >/dev/null 2>&1; then
    echo "[ERROR] Unexpected server Deployment 'headscale' in client-only namespace" >&2
    exit 1
  fi
  if kubectl get configmap headscale -n "$CLI_NS" >/dev/null 2>&1; then
    echo "[ERROR] Unexpected server ConfigMap 'headscale' in client-only namespace" >&2
    exit 1
  fi

  echo "[external:verify] Ensuring client DaemonSet is present and ready"
  kubectl rollout status daemonset/headscale-client -n "$CLI_NS" --timeout=3m

  echo "[external:verify] Waiting for client state secret (proves control-plane connection to external server)"
  CONNECTED=0
  for _ in $(seq 1 40); do
    if kubectl get secrets -n "$CLI_NS" -o name | grep -q 'headscale-client-state'; then
      CONNECTED=1
      break
    fi
    sleep 5
  done
  if [[ $CONNECTED -eq 1 ]]; then
    echo "[external:verify] Client state secret found — external join successful!"
  else
    echo "[ERROR] Client did not establish state with external server" >&2
    CLI_POD=$(kubectl get pods -n "$CLI_NS" -l app.kubernetes.io/component=client -o jsonpath='{.items[0].metadata.name}')
    kubectl logs "$CLI_POD" -n "$CLI_NS" --tail=30 2>/dev/null || true
    exit 1
  fi

  assert_client_survives_restart "$CLI_NS" daemonset/headscale-client
  assert_client_cluster_dns "$CLI_NS"
  assert_client_survives_server_restart "$CLI_NS" "$SRV_NS"
  assert_client_readiness_tracks_server "$CLI_NS" "$SRV_NS"

  # A client that starts while headscale is unreachable retries on its own; with
  # a plain-HTTP DNS URL those retries are forced to port 443 and never reach the
  # server once it is back. Keep the server away for longer than tailscaled's
  # two-minute window, then require the client to connect.
  echo "[external:verify] Starting the client while the server is scaled to 0"
  kubectl scale deployment/headscale -n "$SRV_NS" --replicas=0
  kubectl wait --for=delete pod -l app.kubernetes.io/component=server -n "$SRV_NS" --timeout=2m 2>/dev/null || true
  kubectl delete pod -n "$CLI_NS" -l app.kubernetes.io/component=client --wait=true
  echo "[external:verify] Keeping the server down for 150s"
  sleep 150
  kubectl scale deployment/headscale -n "$SRV_NS" --replicas=1
  kubectl rollout status deployment/headscale -n "$SRV_NS" --timeout=3m
  if ! wait_clients_online "$CLI_NS" 180; then
    echo "[ERROR] a client started while the server was down did not connect once it was back" >&2
    exit 1
  fi
  echo "[external:verify] Client connected after the server came back"
  SRV_POD=$(kubectl get pods -n "$SRV_NS" -l app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.name}')

  echo "[external:verify] Confirming the server sees the joined node"
  if kubectl exec -n "$SRV_NS" "$SRV_POD" -c headscale -- headscale nodes list -o json | jq -e 'length >= 1' >/dev/null; then
    echo "[external:verify] Server reports >=1 registered node"
  else
    echo "[WARN] Server node list empty (node may still be registering)"
  fi

  echo "[external] Cleaning up external-mode releases"
  helm uninstall headscale -n "$CLI_NS" --wait 2>/dev/null || true
  helm uninstall headscale -n "$SRV_NS" --wait 2>/dev/null || true
  rm -f "$TMP_VALUES.srv" "$TMP_VALUES.cli"
fi

echo "[success] Headscale chart smoke test completed"
