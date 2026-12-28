#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# proxy-toggle.sh — Deploy nginx or Envoy and make it the live reverse proxy
# -----------------------------------------------------------------------------
# Both proxies use hostNetwork and the same ports on the same node, so only one
# is live at a time. The other one stays deployed with 0 replicas.
#
# Needs kubectl, the certificate files in the project root and, for nginx,
# docker or podman plus SSH access to the node.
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
  envoy          Deploy the current Envoy config and make Envoy live
  nginx          Deploy the current nginx config and make nginx live

"envoy" and "nginx" also remove the preview once the switch succeeds.
EOF
}

indent() { sed "s/^/$(printf '%*s' "$1" '')/"; }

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
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $NGINX
  labels: {app: $NGINX}
spec:
  type: ClusterIP
  selector: {app: $1}
  ports:
  - {name: https, port: 443, targetPort: 443, protocol: TCP}
EOF
}

require_certs() {
  local f
  for f in "${CERTS[@]}"; do [[ -f "$f" ]] || die "Missing $f"; done
}

# switch_live <from> <to>: stops one proxy and starts the other. Goes back to
# the first one if the second does not start.
switch_live() {
  # shellcheck disable=SC2064
  trap "warn 'Interrupted; switching back to $1'; restore $2 $1; exit 1" INT TERM
  info "Switching from $1 to $2..."
  if ! { stop_app "$1" && start_app "$2"; }; then
    k logs -l "app=$2" --tail=20 >&2 || true
    warn "$2 did not start; switching back to $1"
    restore "$2" "$1"
    die "The switch failed and $1 was restored."
  fi
  trap - INT TERM
}

# restore <failed> <previous>
restore() {
  stop_app "$1" || true
  start_app "$2" || die "$2 did not come back either. Check: kubectl get pods -l app=$2"
  point_service "$2"
}

# --- config check ------------------------------------------------------------

cleanup_check() {
  k delete pod,configmap,secret "$CHECK" "$CHECK-config" "$CHECK-tls" --ignore-not-found >/dev/null
}

# Runs a pod spec (stdin) that only checks a config on the node, before any
# traffic is affected.
run_check() {
  local phase="" waiting="" i
  {
    cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $CHECK
spec:
  restartPolicy: Never
EOF
    indent 2
  } | k apply -f - >/dev/null
  for ((i = 0; i < 90; i++)); do
    phase=$(k get pod "$CHECK" -o jsonpath='{.status.phase}')
    waiting=$(k get pod "$CHECK" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}')
    [[ "$phase" == Succeeded || "$phase" == Failed || "$waiting" == ErrImageNeverPull ]] && break
    sleep 2
  done
  if [[ "$phase" != Succeeded ]]; then
    k logs "$CHECK" --tail=20 >&2 || true
    k get pod "$CHECK" -o wide >&2 || true
    cleanup_check
    die "The config check did not pass (${waiting:-${phase:-unknown}}). Live traffic was not changed."
  fi
  cleanup_check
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
  for f in "${CERTS[@]}"; do args+=("--from-file=$f"); done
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

# Uses its own copy of the config and certificates, so a rejected config never
# replaces the one a running proxy would restart with.
# check_envoy <port offset>
check_envoy() {
  info "Checking the Envoy config on $WORKER_NODE..."
  cleanup_check
  apply_secret "$CHECK"
  apply_config "$CHECK" "$1"
  pod_spec "$CHECK" ', "--mode", "validate"' "" | run_check
}

# apply_envoy <app> <port offset> <replicas>
apply_envoy() {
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

# --- nginx resources ---------------------------------------------------------

# The tag is a hash of everything in the image, so it changes only when the
# nginx files or certificates do.
nginx_image() {
  local hash
  hash=$(cat nginx/Dockerfile nginx/nginx.conf nginx/error-page.conf "${CERTS[@]}" | sha256sum | cut -c1-12)
  echo "docker.io/library/$NGINX:$hash"
}

# Builds the image and copies it to the node, unless the node already has it.
ensure_nginx_image() {
  local image=$1 found builder=docker
  found=$(ssh -n "$WORKER_NODE" "sudo ctr -n k8s.io images ls -q name==$image") \
    || die "Cannot check images on $WORKER_NODE over SSH. Live traffic was not changed."
  if [[ -n "$found" ]]; then
    info "nginx is unchanged since its last build"
    return
  fi
  command -v docker >/dev/null || builder=podman
  command -v "$builder" >/dev/null || die "docker or podman is required"
  info "Building $image..."
  "$builder" build --network=host -f nginx/Dockerfile -t "$image" . \
    || die "The nginx build failed. Live traffic was not changed."
  info "Copying the image to $WORKER_NODE..."
  "$builder" save "$image" | ssh "$WORKER_NODE" "sudo ctr -n k8s.io images import -" \
    || die "Could not copy the image. Live traffic was not changed."
}

check_nginx() {
  info "Checking the nginx config on $WORKER_NODE..."
  cleanup_check
  run_check <<EOF
automountServiceAccountToken: false
nodeSelector:
  kubernetes.io/hostname: $WORKER_NODE
containers:
- name: nginx
  image: $1
  imagePullPolicy: Never
  command: [nginx, -t]
  securityContext: {allowPrivilegeEscalation: false}
EOF
}

# apply_nginx <image> <replicas>
apply_nginx() {
  k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $NGINX
  labels: {app: $NGINX}
spec:
  replicas: $2
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: $NGINX}
  template:
    metadata:
      labels: {app: $NGINX}
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      nodeSelector:
        kubernetes.io/hostname: $WORKER_NODE
      tolerations:
      - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
      containers:
      - name: $NGINX
        image: $1
        imagePullPolicy: Never
        command: ["nginx"]
        args: ["-g", "daemon off;"]
        ports:
        - {name: https, containerPort: 443, protocol: TCP}
        securityContext: {allowPrivilegeEscalation: false}
        resources:
          requests: {cpu: 100m, memory: 128Mi}
          limits: {cpu: 200m, memory: 256Mi}
        livenessProbe:
          tcpSocket: {port: 443}
          initialDelaySeconds: 10
          periodSeconds: 30
          timeoutSeconds: 5
          failureThreshold: 3
        readinessProbe:
          tcpSocket: {port: 443}
          initialDelaySeconds: 5
          periodSeconds: 10
          timeoutSeconds: 5
EOF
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
  require_certs
  check_envoy "$PREVIEW_OFFSET"
  apply_secret "$PREVIEW"
  apply_config "$PREVIEW" "$PREVIEW_OFFSET"
  apply_envoy "$PREVIEW" "$PREVIEW_OFFSET" 1
  k rollout status "deployment/$PREVIEW" --timeout=90s
  info "Preview is running. Compare it with the live proxy: $0 compare"
  info "Or try one service:"
  info "  curl -k --connect-to ::$(node_ip):$((443 + PREVIEW_OFFSET)) https://finance.bhenning.com/"
}

cmd_preview_stop() {
  k delete deployment "$PREVIEW" --ignore-not-found \
    && k delete configmap "$PREVIEW-config" --ignore-not-found \
    && k delete secret "$PREVIEW-tls" --ignore-not-found
}

# Removes the preview after a successful switch. The switch itself is already
# done, so a problem here is only a warning.
retire_preview() {
  [[ -n "$(k get deployment "$PREVIEW" --ignore-not-found -o name)" ]] || return 0
  info "Removing the preview..."
  cmd_preview_stop >/dev/null || warn "Could not remove the preview. Try: $0 preview-stop"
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
  local envoy_live nginx_live
  envoy_live=$(replicas "$ENVOY"); nginx_live=$(replicas "$NGINX")
  require_certs
  check_envoy 0
  apply_secret "$ENVOY"
  apply_config "$ENVOY" 0
  if [[ "$envoy_live" -eq 0 && "$nginx_live" -gt 0 ]]; then
    apply_envoy "$ENVOY" 0 0
    switch_live "$NGINX" "$ENVOY"
  else
    [[ "$nginx_live" -eq 0 ]] || stop_app "$NGINX"
    apply_envoy "$ENVOY" 0 1
    k rollout status "deployment/$ENVOY" --timeout=90s \
      || die "Envoy did not become ready. To use nginx instead: $0 nginx"
  fi
  point_service "$ENVOY"
  retire_preview
  info "Envoy is live. To go back: $0 nginx"
}

cmd_nginx() {
  local envoy_live nginx_live image
  envoy_live=$(replicas "$ENVOY"); nginx_live=$(replicas "$NGINX")
  require_certs
  image=$(nginx_image)
  ensure_nginx_image "$image"
  check_nginx "$image"
  if [[ "$nginx_live" -eq 0 && "$envoy_live" -gt 0 ]]; then
    apply_nginx "$image" 0
    switch_live "$ENVOY" "$NGINX"
  else
    [[ "$envoy_live" -eq 0 ]] || stop_app "$ENVOY"
    apply_nginx "$image" 1
    k rollout status "deployment/$NGINX" --timeout=90s \
      || die "nginx did not become ready. To use Envoy instead: $0 envoy"
  fi
  point_service "$NGINX"
  retire_preview
  info "nginx is live. To switch: $0 envoy"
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
