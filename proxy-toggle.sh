#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# proxy-toggle.sh — Switch the live reverse proxy between nginx and Envoy
# -----------------------------------------------------------------------------
# Both proxies use hostNetwork and the same ports on the same node, so only one
# is live at a time. The other one stays deployed with 0 replicas.
#
# "preview" runs Envoy next to the live proxy with every port shifted by +10000
# (443 -> 10443), without touching live traffic.
# -----------------------------------------------------------------------------

ENVOY_IMAGE="envoyproxy/envoy:distroless-v1.40.2"
WORKER_NODE="debian-k8s-worker-01"
NAMESPACE="default"
NGINX="nginx-reverse-proxy"
ENVOY="envoy-reverse-proxy"
PREVIEW="envoy-reverse-proxy-preview"
CHECK="envoy-config-check"
PREVIEW_OFFSET=10000
CERTS=(bhenning.fullchain.pem bhenning.privkey.pem brianhenning.fullchain.pem brianhenning.privkey.pem)

cd "$(dirname "$0")"

# --- helpers -----------------------------------------------------------------

info() { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

k() { kubectl -n "$NAMESPACE" "$@"; }

usage() {
  cat <<EOF
Usage: $0 <command>

  status         Show which proxy is live
  preview        Run Envoy next to the live proxy on ports +$PREVIEW_OFFSET
  compare        Compare responses from the live proxy and the preview
  preview-stop   Remove the preview
  envoy          Make Envoy live (or redeploy it after a config or cert change)
  nginx          Make nginx live
EOF
}

# Prints the desired replica count, or 0 if the deployment does not exist.
replicas() {
  local out
  out=$(k get deployment "$1" --ignore-not-found -o jsonpath='{.spec.replicas}') \
    || die "Cannot read deployment $1"
  echo "${out:-0}"
}

node_ip() {
  kubectl get node "$WORKER_NODE" \
    -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'
}

# Scales to 0 and waits until the pods are gone, so their ports are free. The
# short grace period stops open WebSockets from prolonging the outage.
stop_app() {
  k scale deployment "$1" --replicas=0 >/dev/null \
    && k rollout status "deployment/$1" --timeout=30s >/dev/null \
    && k delete pod -l "app=$1" --grace-period=5 --ignore-not-found --timeout=60s >/dev/null
}

start_app() {
  k scale deployment "$1" --replicas=1 >/dev/null \
    && k rollout status "deployment/$1" --timeout=90s
}

# Points the nginx-reverse-proxy ClusterIP service at the live proxy.
point_service() {
  if [[ -n "$(k get service "$NGINX" --ignore-not-found -o name)" ]]; then
    k patch service "$NGINX" --type merge -p "{\"spec\":{\"selector\":{\"app\":\"$1\"}}}" >/dev/null
  fi
}

# --- envoy resources ---------------------------------------------------------

# render_config <port offset>
render_config() {
  awk -v off="$1" '
    /port_value: [0-9]+ # listen$/ {
      match($0, /[0-9]+ # listen$/)
      print substr($0, 1, RSTART - 1) (substr($0, RSTART) + off); next
    }
    { print }' envoy/envoy.yaml
}

# apply_secret <app>
apply_secret() {
  local args=() f
  for f in "${CERTS[@]}"; do
    [[ -f "$f" ]] || die "Missing $f"
    args+=("--from-file=$f")
  done
  # Server-side apply, so the keys are not copied into an annotation
  k create secret generic "$1-tls" "${args[@]}" --dry-run=client -o yaml \
    | k apply --server-side --force-conflicts -f - >/dev/null
}

# apply_config <app> <port offset>
apply_config() {
  render_config "$2" \
    | k create configmap "$1-config" --from-file=envoy.yaml=/dev/stdin --dry-run=client -o yaml \
    | k apply -f - >/dev/null
}

# pod_spec <app> <extra args, as JSON array items> <extra container fields>
pod_spec() {
  cat <<EOF
hostNetwork: true
dnsPolicy: ClusterFirstWithHostNet
automountServiceAccountToken: false
terminationGracePeriodSeconds: 10
nodeSelector:
  kubernetes.io/hostname: $WORKER_NODE
securityContext:
  # Root is needed to bind ports below 1024 on the host; all other
  # capabilities are dropped below.
  runAsUser: 0
  runAsGroup: 0
  seccompProfile: {type: RuntimeDefault}
containers:
- name: envoy
  image: $ENVOY_IMAGE
  imagePullPolicy: IfNotPresent
  command: ["/usr/local/bin/envoy"]
  # Hot restart uses a socket in the host network namespace, which would stop the
  # preview and the live Envoy from running at the same time.
  args: ["-c", "/etc/envoy/envoy.yaml", "--concurrency", "2", "--disable-hot-restart"$2]
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: [ALL]
      add: [NET_BIND_SERVICE]
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {cpu: "1", memory: 512Mi}
  volumeMounts:
  - {name: config, mountPath: /etc/envoy/envoy.yaml, subPath: envoy.yaml, readOnly: true}
  - {name: certs, mountPath: /etc/envoy/certs, readOnly: true}
$3
volumes:
- name: config
  configMap: {name: $1-config}
- name: certs
  secret: {secretName: $1-tls, defaultMode: 0400}
EOF
}

indent() { sed "s/^/$(printf '%*s' "$1" '')/"; }

# Pulls the image onto the node and validates the config there, before any
# traffic is affected. Uses its own copy of the config and certificates, so a
# rejected config never replaces the one a running proxy would restart with.
# validate_on_node <port offset>
cleanup_check() {
  k delete pod,configmap,secret "$CHECK" "$CHECK-config" "$CHECK-tls" --ignore-not-found >/dev/null
}

validate_on_node() {
  local phase="" i
  info "Validating the Envoy config on $WORKER_NODE..."
  cleanup_check
  apply_secret "$CHECK"
  apply_config "$CHECK" "$1"
  {
    cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $CHECK
spec:
  restartPolicy: Never
EOF
    pod_spec "$CHECK" ', "--mode", "validate"' "" | indent 2
  } | k apply -f - >/dev/null
  for ((i = 0; i < 90; i++)); do
    phase=$(k get pod "$CHECK" -o jsonpath='{.status.phase}')
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    sleep 2
  done
  if [[ "$phase" != Succeeded ]]; then
    k logs "$CHECK" --tail=20 >&2 || true
    k get pod "$CHECK" -o wide >&2 || true
    cleanup_check
    die "Envoy config check did not pass (phase: ${phase:-unknown}). Live traffic was not changed."
  fi
  cleanup_check
}

# apply_deployment <app> <port offset> <replicas>
apply_deployment() {
  local app=$1 offset=$2 count=$3 hash ports="" probes p
  # Restarts the pod when the config or certificates change
  hash=$({ render_config "$offset"; cat "${CERTS[@]}"; } | sha256sum | cut -c1-16)
  # Declaring the ports lets the scheduler refuse a second pod that needs them
  while read -r p; do ports+="  - {containerPort: $p, protocol: TCP}"$'\n'; done \
    < <(awk '/port_value: [0-9]+ # listen$/ {print $2}' envoy/envoy.yaml \
        | awk -v off="$offset" '{print $1 + off}')
  probes="  ports:
$ports  readinessProbe:
    tcpSocket: {port: $((443 + offset))}
    periodSeconds: 5
    timeoutSeconds: 5
  livenessProbe:
    tcpSocket: {port: $((443 + offset))}
    initialDelaySeconds: 10
    periodSeconds: 30
    timeoutSeconds: 5"
  {
    cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $app
  labels: {app: $app}
spec:
  replicas: $count
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: $app}
  template:
    metadata:
      labels: {app: $app}
      annotations: {config-hash: "$hash"}
    spec:
EOF
    pod_spec "$app" "" "$probes" | indent 6
  } | k apply -f - >/dev/null
}

# --- commands ----------------------------------------------------------------

cmd_status() {
  local n e p
  n=$(replicas "$NGINX"); e=$(replicas "$ENVOY"); p=$(replicas "$PREVIEW")
  if   [[ "$n" -gt 0 && "$e" -gt 0 ]]; then warn "Both proxies are scaled up; run '$0 nginx' or '$0 envoy'"
  elif [[ "$e" -gt 0 ]]; then echo "Live: envoy"
  elif [[ "$n" -gt 0 ]]; then echo "Live: nginx"
  else warn "Neither proxy is running"; fi
  if [[ "$p" -gt 0 ]]; then echo "Preview: https on $(node_ip):$((443 + PREVIEW_OFFSET))"; fi
  k get pods -l "app in ($NGINX,$ENVOY,$PREVIEW)" -o wide
}

cmd_preview() {
  validate_on_node "$PREVIEW_OFFSET"
  apply_secret "$PREVIEW"
  apply_config "$PREVIEW" "$PREVIEW_OFFSET"
  apply_deployment "$PREVIEW" "$PREVIEW_OFFSET" 1
  k rollout status "deployment/$PREVIEW" --timeout=90s
  info "Preview is running. Compare it with the live proxy: $0 compare"
  info "Or try one service:"
  info "  curl -k --connect-to ::$(node_ip):$((443 + PREVIEW_OFFSET)) https://finance.bhenning.com/"
}

cmd_preview_stop() {
  k delete deployment "$PREVIEW" --ignore-not-found
  k delete configmap "$PREVIEW-config" --ignore-not-found
  k delete secret "$PREVIEW-tls" --ignore-not-found
}

cmd_compare() {
  local ip tmp host live preview rc=0
  [[ "$(replicas "$PREVIEW")" -gt 0 ]] || die "The preview is not running. Start it with: $0 preview"
  ip=$(node_ip)
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  probe() { curl -sk -m 10 -o /dev/null -w '%{http_code}' --connect-to "::$ip:$2" "https://$1/" || true; }
  local hosts
  hosts=$(grep -oE '[a-z0-9]+\.(bhenning|brianhenning)\.com' <(grep 'domains:' envoy/envoy.yaml))
  for host in $hosts; do
    probe "$host" 443 > "$tmp/$host.live" &
    probe "$host" $((443 + PREVIEW_OFFSET)) > "$tmp/$host.preview" &
    # At most 16 requests at a time
    while (( $(jobs -rp | wc -l) >= 16 )); do wait -n || true; done
  done
  wait
  local red="" yellow="" green="" reset="" color note same=0 down=0 differ=0
  if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    red=$'\e[1;31m' yellow=$'\e[33m' green=$'\e[32m' reset=$'\e[0m'
  fi
  printf '%-32s %-6s %s\n' HOST LIVE PREVIEW
  for host in $hosts; do
    live=$(<"$tmp/$host.live"); preview=$(<"$tmp/$host.preview")
    color="" note=""
    case "$live $preview" in
      # An unreachable backend is 502 from nginx and 503 from Envoy
      "502 503"|"503 502"|"502 502"|"503 503")
        color=$yellow note="  backend down" down=$((down + 1)) ;;
      "000 000")
        color=$red note="  <-- no answer from either" differ=$((differ + 1)) rc=1 ;;
      "$live $live")
        same=$((same + 1)) ;;
      *)
        color=$red note="  <-- differs" differ=$((differ + 1)) rc=1 ;;
    esac
    printf '%s%-32s %-6s %s%s%s\n' "$color" "$host" "$live" "$preview" "$note" "${color:+$reset}"
  done
  color=$green; [[ "$rc" -eq 0 ]] || color=$red
  printf '\n%s%d match, %d down in both, %d need attention%s\n' \
    "$color" "$same" "$down" "$differ" "${color:+$reset}"
  return "$rc"
}

cmd_envoy() {
  local was_live
  was_live=$(replicas "$ENVOY")
  [[ "$was_live" -gt 0 || -n "$(k get deployment "$NGINX" --ignore-not-found -o name)" ]] \
    || die "nginx is not deployed, so there would be nothing to roll back to. Run ./run-k8.sh first."
  validate_on_node 0
  apply_secret "$ENVOY"
  apply_config "$ENVOY" 0

  if [[ "$was_live" -gt 0 ]]; then
    info "Envoy is already live; applying the current config"
    apply_deployment "$ENVOY" 0 1
    k rollout status "deployment/$ENVOY" --timeout=90s \
      || die "Envoy did not become ready. To go back to nginx: $0 nginx"
  else
    apply_deployment "$ENVOY" 0 0
    trap 'warn "Interrupted; switching back to nginx"; rollback; exit 1' INT TERM
    info "Switching from nginx to Envoy..."
    if ! { stop_app "$NGINX" && start_app "$ENVOY"; }; then
      k logs -l "app=$ENVOY" --tail=20 >&2 || true
      warn "Envoy did not start; switching back to nginx"
      rollback
      die "The switch failed and nginx was restored."
    fi
    trap - INT TERM
  fi
  point_service "$ENVOY"
  info "Envoy is live. To go back: $0 nginx"
}

rollback() {
  stop_app "$ENVOY" || true
  start_app "$NGINX" || die "nginx did not come back either. Check: kubectl get pods -l app=$NGINX"
  point_service "$NGINX"
}

cmd_nginx() {
  [[ -n "$(k get deployment "$NGINX" --ignore-not-found -o name)" ]] \
    || die "nginx is not deployed. Run ./run-k8.sh first."
  if [[ -n "$(k get deployment "$ENVOY" --ignore-not-found -o name)" ]]; then
    info "Stopping Envoy..."
    stop_app "$ENVOY"
  fi
  start_app "$NGINX"
  point_service "$NGINX"
  info "nginx is live"
}

# --- main --------------------------------------------------------------------

command -v kubectl >/dev/null || die "'kubectl' is required but not found in PATH"

case "${1:-}" in
  status)       cmd_status ;;
  preview)      cmd_preview ;;
  preview-stop) cmd_preview_stop ;;
  compare)      cmd_compare ;;
  envoy)        cmd_envoy ;;
  nginx)        cmd_nginx ;;
  *)            usage; exit 1 ;;
esac
