#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# proxy-toggle.sh — Deploy nginx, Envoy, Traefik, HAProxy or Caddy as the live reverse proxy
# -----------------------------------------------------------------------------
# All proxies use hostNetwork and the same ports on the same node, so only one
# is live at a time. The others stay deployed with 0 replicas.
#
# Needs kubectl, openssl, the certificate files in certs/ and, for nginx and
# Caddy, docker or podman plus SSH access to the node.
#
# "preview" runs one of them (except nginx) next to the live proxy with every
# port shifted by +10000 (443 -> 10443), without touching live traffic.
# -----------------------------------------------------------------------------

ENVOY_IMAGE="envoyproxy/envoy:distroless-v1.40.2"
TRAEFIK_IMAGE="docker.io/library/traefik:v3.8.3"
HAPROXY_IMAGE="docker.io/library/haproxy:3.5.1-alpine"
WORKER_NODE="debian-k8s-worker-01"
NAMESPACE="default"
PREVIEWABLE=(envoy traefik haproxy caddy)
PROXIES=(nginx "${PREVIEWABLE[@]}")
NGINX="nginx-reverse-proxy"   # Deployments are named <proxy>-reverse-proxy
CHECK="proxy-config-check"
PREVIEW_OFFSET=10000
CERTS=(certs/{bhenning,brianhenning}.{fullchain,privkey}.pem)

cd "$(dirname "$0")"

# --- helpers -----------------------------------------------------------------

info() { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

k() { kubectl -n "$NAMESPACE" "$@"; }

usage() {
  cat <<EOF
Usage: $0 <command>

  status            Show which proxy is live and whether each domain responds
  nginx             Deploy the current nginx config and make nginx live
  envoy             Deploy the current Envoy config and make Envoy live
  traefik           Deploy the current Traefik config and make Traefik live
  haproxy           Deploy the current HAProxy config and make HAProxy live
  caddy             Deploy the current Caddy config and make Caddy live

  preview <proxy>   Run envoy, traefik, haproxy or caddy next to the live proxy,
                    on ports +$PREVIEW_OFFSET
  compare           Compare responses from the live proxy and the preview
  preview-stop      Remove the preview

Making a proxy live also removes the preview once the switch succeeds.
EOF
}

app_of() { echo "$1-reverse-proxy"; }

indent() { sed "s/^/$(printf '%*s' "$1" '')/"; }

# Prints the desired replica count, or 0 if the deployment does not exist.
replicas() {
  local out
  out=$(k get deployment "$1" --ignore-not-found -o jsonpath='{.spec.replicas}') \
    || die "Cannot read deployment $1"
  echo "${out:-0}"
}

# Prints the proxies that are scaled up, optionally ignoring one.
live_proxies() {
  local p n
  for p in "${PROXIES[@]}"; do
    [[ "$p" != "${1:-}" ]] || continue
    n=$(replicas "$(app_of "$p")") || exit 1
    [[ "$n" -eq 0 ]] || echo "$p"
  done
}

# Prints which proxy the preview runs, or nothing.
preview_proxy() {
  local p n
  for p in "${PREVIEWABLE[@]}"; do
    n=$(replicas "$(app_of "$p")-preview") || exit 1
    [[ "$n" -eq 0 ]] || echo "$p"
  done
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
  local f cert key
  for f in "${CERTS[@]}"; do [[ -f "$f" ]] || die "Missing $f"; done
  # HAProxy accepts a key that does not match its certificate, and then fails
  # every connection
  for f in certs/*.fullchain.pem; do
    cert=$(openssl x509 -in "$f" -noout -pubkey) || die "Cannot read $f"
    key=$(openssl pkey -in "${f/fullchain/privkey}" -pubout) || die "Cannot read ${f/fullchain/privkey}"
    [[ "$cert" == "$key" ]] || die "${f/fullchain/privkey} does not belong to $f"
  done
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

# --- envoy, traefik, haproxy and caddy resources -----------------------------

# render_config <file> <port offset>
render_config() {
  awk -v off="$2" '
    /[0-9]+ # listen$/ {
      match($0, /[0-9]+ # listen$/)
      print substr($0, 1, RSTART - 1) (substr($0, RSTART) + off); next
    }
    { print }' "$1"
}

# HAProxy needs no "# listen" marker: the port is on the "bind" line.
# render_haproxy <port offset>
render_haproxy() {
  awk -v off="$1" '
    /^ *bind / && match($0, /:[0-9]+/) {
      $0 = substr($0, 1, RSTART) (substr($0, RSTART + 1, RLENGTH - 1) + off) substr($0, RSTART + RLENGTH)
    }
    { print }' haproxy/haproxy.cfg
}

# Caddy has no marker either, because "caddy fmt" moves comments: the ports are on
# the "https_port" line and on the lines that open a ":<port>" block.
# render_caddy <port offset>
render_caddy() {
  awk -v off="$1" '
    /^[ \t]*(https_port |(http:\/\/)?:)[0-9]+( [{])?$/ {
      match($0, /[0-9]+/)
      $0 = substr($0, 1, RSTART - 1) (substr($0, RSTART, RLENGTH) + off) substr($0, RSTART + RLENGTH)
    }
    { print }' caddy/Caddyfile
}

# Prints the whole config of a proxy, to detect changes.
# config_text <proxy> <port offset>
config_text() {
  case "$1" in
    envoy)
      render_config envoy/envoy.yaml "$2" ;;
    traefik)
      render_config traefik/traefik.yaml "$2"
      render_config traefik/dynamic.yaml "$2"
      cat traefik/errorpage/.traefik.yml traefik/errorpage/errorpage.go ;;
    haproxy)
      render_haproxy "$2"
      cat haproxy/certs.list haproxy/error.html ;;
    caddy)
      render_caddy "$2"
      cat caddy/error.html ;;
  esac
}

# listen_ports <proxy> <port offset>
listen_ports() {
  case "$1" in
    envoy)   grep -oE '[0-9]+ # listen$' envoy/envoy.yaml ;;
    traefik) grep -oE '[0-9]+ # listen$' traefik/traefik.yaml ;;
    haproxy) sed -nE 's/^ *bind [^ ]*:([0-9]+).*/\1/p' haproxy/haproxy.cfg ;;
    caddy)   sed -nE 's/^[[:blank:]]*(https_port |(http:\/\/)?:)([0-9]+)( \{)?$/\3/p' caddy/Caddyfile ;;
  esac | awk -v off="$2" '{print $1 + off}'
}

# apply_secret <app>
apply_secret() {
  local args=() f
  for f in "${CERTS[@]}"; do args+=("--from-file=$f"); done
  # Server-side apply, so the keys are not copied into an annotation
  k create secret generic "$1-tls" "${args[@]}" --dry-run=client -o yaml \
    | k apply --server-side --force-conflicts -f - >/dev/null
}

# apply_config <proxy> <app> <port offset>
apply_config() {
  local dir manifest
  dir=$(mktemp -d)
  case "$1" in
    envoy)
      render_config envoy/envoy.yaml "$3" > "$dir/envoy.yaml" ;;
    traefik)
      render_config traefik/traefik.yaml "$3" > "$dir/traefik.yaml"
      render_config traefik/dynamic.yaml "$3" > "$dir/dynamic.yaml"
      cp traefik/errorpage/.traefik.yml "$dir/plugin.yml"
      cp traefik/errorpage/errorpage.go "$dir/errorpage.go" ;;
    haproxy)
      render_haproxy "$3" > "$dir/haproxy.cfg"
      cp haproxy/certs.list haproxy/error.html "$dir/" ;;
    caddy)
      render_caddy "$3" > "$dir/Caddyfile"
      cp caddy/error.html "$dir/" ;;
  esac
  manifest=$(k create configmap "$2-config" --from-file="$dir" --dry-run=client -o yaml)
  rm -rf "$dir"
  k apply -f - <<<"$manifest" >/dev/null
}

# envoy_container <extra args, as JSON array items>
envoy_container() {
  cat <<EOF
- name: envoy
  image: $ENVOY_IMAGE
  imagePullPolicy: IfNotPresent
  command: ["/usr/local/bin/envoy"]
  # Hot restart uses a socket in the host network namespace, which would stop the
  # preview and the live Envoy from running at the same time.
  args: ["-c", "/etc/envoy/envoy.yaml", "--concurrency", "2", "--disable-hot-restart"$1]
  volumeMounts:
  - {name: config, mountPath: /etc/envoy/envoy.yaml, subPath: envoy.yaml, readOnly: true}
  - {name: certs, mountPath: /etc/envoy/certs, readOnly: true}
EOF
}

# Prints the container without its command, which the caller adds.
traefik_container() {
  cat <<EOF
- name: traefik
  image: $TRAEFIK_IMAGE
  imagePullPolicy: IfNotPresent
  volumeMounts:
  - {name: config, mountPath: /etc/traefik/traefik.yaml, subPath: traefik.yaml, readOnly: true}
  - {name: config, mountPath: /etc/traefik/dynamic.yaml, subPath: dynamic.yaml, readOnly: true}
  - {name: config, mountPath: /plugins-local/src/local/errorpage/.traefik.yml, subPath: plugin.yml, readOnly: true}
  - {name: config, mountPath: /plugins-local/src/local/errorpage/errorpage.go, subPath: errorpage.go, readOnly: true}
  - {name: certs, mountPath: /etc/traefik/certs, readOnly: true}
EOF
}

# haproxy_container <extra args, as JSON array items>
haproxy_container() {
  cat <<EOF
- name: haproxy
  image: $HAPROXY_IMAGE
  imagePullPolicy: IfNotPresent
  command: [haproxy, -db, -f, /etc/haproxy/haproxy.cfg$1]
  volumeMounts:
  - {name: config, mountPath: /etc/haproxy/haproxy.cfg, subPath: haproxy.cfg, readOnly: true}
  - {name: config, mountPath: /etc/haproxy/certs.list, subPath: certs.list, readOnly: true}
  - {name: config, mountPath: /etc/haproxy/error.html, subPath: error.html, readOnly: true}
  - {name: certs, mountPath: /etc/haproxy/certs, readOnly: true}
EOF
}

# caddy_container <caddy command>
caddy_container() {
  cat <<EOF
- name: caddy
  image: $(caddy_image)
  imagePullPolicy: Never
  command: [caddy, $1, --config, /etc/caddy/Caddyfile]
  # Caddy wants a writable data directory, although nothing here needs keeping
  env:
  - {name: XDG_DATA_HOME, value: /dev/shm}
  volumeMounts:
  - {name: config, mountPath: /etc/caddy/Caddyfile, subPath: Caddyfile, readOnly: true}
  - {name: config, mountPath: /etc/caddy/error.html, subPath: error.html, readOnly: true}
  - {name: certs, mountPath: /etc/caddy/certs, readOnly: true}
EOF
}

# Prints a pod spec; the container (stdin) gets the shared security settings.
# pod_spec <app> <host network: true|false>
pod_spec() {
  local dns=ClusterFirst
  [[ "$2" == false ]] || dns=ClusterFirstWithHostNet
  cat <<EOF
hostNetwork: $2
dnsPolicy: $dns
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
volumes:
- name: config
  configMap: {name: $1-config}
- name: certs
  secret: {secretName: $1-tls, defaultMode: 0400}
containers:
EOF
  cat
  cat <<EOF
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: [ALL]
      add: [NET_BIND_SERVICE]
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {cpu: "1", memory: 512Mi}
EOF
}

# The checks use their own copy of the config and certificates, so a rejected
# config never replaces the one a running proxy would restart with.
# check_config <proxy> <port offset>
check_config() {
  info "Checking the $1 config on $WORKER_NODE..."
  cleanup_check
  apply_secret "$CHECK"
  case "$1" in
    envoy)
      apply_config envoy "$CHECK" "$2"
      envoy_container ', "--mode", "validate"' | pod_spec "$CHECK" true | run_check ;;
    haproxy)
      apply_config haproxy "$CHECK" "$2"
      haproxy_container ', -c' | pod_spec "$CHECK" true | run_check ;;
    caddy)
      apply_config caddy "$CHECK" "$2"
      caddy_container validate | pod_spec "$CHECK" true | run_check ;;
    traefik)
      # Traefik has no validate mode and keeps running with a broken config, so
      # start it outside the host network and look for errors.
      apply_config traefik "$CHECK" 0
      {
        traefik_container
        cat <<'EOF'
  command:
  - sh
  - -c
  - |
    traefik --configFile=/etc/traefik/traefik.yaml >/dev/shm/log 2>&1 &
    for i in $(seq 30); do
      sleep 1
      wget -qO- http://127.0.0.1:9901/api/http/routers/unknown-host@file 2>/dev/null \
        | grep -q '"status":"enabled"' && ready=1 && break
      kill -0 $! 2>/dev/null || break
    done
    sleep 1
    errors=$(grep -vE '"level":"(warn|info|debug)"' /dev/shm/log)
    [ -z "$errors" ] || { echo "$errors"; exit 1; }
    [ -n "$ready" ] || { echo "Traefik did not load dynamic.yaml"; exit 1; }
EOF
      } | pod_spec "$CHECK" false | run_check ;;
  esac
}

# apply_proxy <proxy, not nginx> <app> <port offset> <replicas>
apply_proxy() {
  local proxy=$1 app=$2 offset=$3 count=$4 hash p
  # Restarts the pod when the config or certificates change
  hash=$({ config_text "$proxy" "$offset"; cat "${CERTS[@]}"; } | sha256sum | cut -c1-16)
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
    {
      case "$proxy" in
        envoy)   envoy_container "" ;;
        haproxy) haproxy_container "" ;;
        caddy)   caddy_container run ;;
        traefik) traefik_container
                 echo '  command: [traefik, --configFile=/etc/traefik/traefik.yaml]' ;;
      esac
      # Declaring the ports lets the scheduler refuse a second pod that needs them
      echo "  ports:"
      for p in $(listen_ports "$proxy" "$offset"); do
        echo "  - {containerPort: $p, protocol: TCP}"
      done
      cat <<EOF
  readinessProbe:
    tcpSocket: {port: $((443 + offset))}
    periodSeconds: 5
    timeoutSeconds: 5
  livenessProbe:
    tcpSocket: {port: $((443 + offset))}
    initialDelaySeconds: 10
    periodSeconds: 30
    timeoutSeconds: 5
EOF
    } | pod_spec "$app" true | indent 6
  } | k apply -f - >/dev/null
}

# --- images built here -------------------------------------------------------

# The tag is a hash of everything in the image, so it changes only when the
# nginx files or certificates do.
nginx_image() {
  local hash
  hash=$(cat nginx/Dockerfile nginx/nginx.conf nginx/error-page.conf "${CERTS[@]}" | sha256sum | cut -c1-12)
  echo "docker.io/library/$NGINX:$hash"
}

# Contains only Caddy and its plugin; the config and certificates are mounted.
caddy_image() {
  echo "docker.io/library/caddy-reverse-proxy:$(sha256sum caddy/Dockerfile | cut -c1-12)"
}

# Builds the image and copies it to the node, unless the node already has it.
# ensure_image <nginx|caddy> <image>
ensure_image() {
  local proxy=$1 image=$2 found builder=docker context=.
  # nginx needs certs/ in its build context; Caddy must not get it
  [[ "$proxy" == nginx ]] || context=$proxy
  found=$(ssh -n "$WORKER_NODE" "sudo ctr -n k8s.io images ls -q name==$image") \
    || die "Cannot check images on $WORKER_NODE over SSH. Live traffic was not changed."
  if [[ -n "$found" ]]; then
    info "The $proxy image is unchanged since its last build"
    return
  fi
  command -v docker >/dev/null || builder=podman
  command -v "$builder" >/dev/null || die "docker or podman is required"
  info "Building $image..."
  "$builder" build --network=host -f "$proxy/Dockerfile" -t "$image" "$context" \
    || die "The $proxy build failed. Live traffic was not changed."
  info "Copying the image to $WORKER_NODE..."
  "$builder" save "$image" | ssh "$WORKER_NODE" "sudo ctr -n k8s.io images import -" \
    || die "Could not copy the image. Live traffic was not changed."
}

# --- nginx resources ---------------------------------------------------------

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

# Every hostname the proxies serve.
all_hosts() {
  grep 'domains:' envoy/envoy.yaml | grep -oE '[a-z0-9]+\.(bhenning|brianhenning)\.com'
}

# Requests / from every host and writes each status code to <dir>/<host>.<name>,
# or 000 if there was no answer.
# probe_hosts <dir> <node ip> <name>=<port>...
probe_hosts() {
  local dir=$1 ip=$2 host target
  shift 2
  for host in $(all_hosts); do
    for target in "$@"; do
      curl -sk -m 10 -o /dev/null -w '%{http_code}' \
        --connect-to "::$ip:${target#*=}" "https://$host/" > "$dir/$host.${target%=*}" &
      # At most 16 requests at a time
      while (( $(jobs -rp | wc -l) >= 16 )); do wait -n || true; done
    done
  done
  wait
}

# Sets the color variables, which stay empty when the output is not a terminal.
set_colors() {
  red="" yellow="" green="" reset=""
  if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    red=$'\e[1;31m' yellow=$'\e[33m' green=$'\e[32m' reset=$'\e[0m'
  fi
}

# Shows whether each service responds through the live proxy.
show_domains() {
  local tmp ip service domain code text color up=0 down=0
  local red yellow green reset
  set_colors
  ip=$(node_ip)
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  probe_hosts "$tmp" "$ip" live=443
  printf '\n%-14s %-18s %s\n' SERVICE bhenning.com brianhenning.com
  for service in $(all_hosts | cut -d. -f1 | sort -u); do
    printf '%-14s' "$service"
    for domain in bhenning brianhenning; do
      code=$(<"$tmp/$service.$domain.com.live")
      case "$code" in
        000)     color=$red    text="no answer" down=$((down + 1)) ;;
        50[234]) color=$yellow text="down ($code)" down=$((down + 1)) ;;
        *)       color=$green  text="up ($code)" up=$((up + 1)) ;;
      esac
      # Pad before coloring, so the columns stay aligned
      printf ' %s%-18s%s' "$color" "$text" "$reset"
    done
    printf '\n'
  done
  printf '\n%d up, %d down\n' "$up" "$down"
}

cmd_status() {
  local live preview apps
  live=$(live_proxies)
  preview=$(preview_proxy)
  case "$live" in
    "")      warn "No proxy is running" ;;
    *$'\n'*) warn "More than one proxy is scaled up: ${live//$'\n'/, }. Run '$0 <proxy>' to pick one" ;;
    *)       echo "Live: $live" ;;
  esac
  if [[ -n "$preview" ]]; then echo "Preview: $preview, https on $(node_ip):$((443 + PREVIEW_OFFSET))"; fi
  apps=$(printf ',%s-reverse-proxy' "${PROXIES[@]}")$(printf ',%s-reverse-proxy-preview' "${PREVIEWABLE[@]}")
  k get pods -o wide -l "app in (${apps#,})"
  if [[ -n "$live" ]]; then show_domains; fi
}

# cmd_preview <proxy, not nginx>
cmd_preview() {
  local app other
  case "${1:-}" in
    envoy|traefik|haproxy|caddy) ;;
    *) die "Choose what to preview: $0 preview <envoy|traefik|haproxy|caddy>" ;;
  esac
  app="$(app_of "$1")-preview"
  require_certs
  [[ "$1" != caddy ]] || ensure_image caddy "$(caddy_image)"
  check_config "$1" "$PREVIEW_OFFSET"
  # Previews all use the same ports, so remove any other one
  for other in "${PREVIEWABLE[@]}"; do
    [[ "$other" == "$1" ]] || remove_preview "$other" >/dev/null
  done
  apply_secret "$app"
  apply_config "$1" "$app" "$PREVIEW_OFFSET"
  apply_proxy "$1" "$app" "$PREVIEW_OFFSET" 1
  k rollout status "deployment/$app" --timeout=90s
  info "The $1 preview is running. Compare it with the live proxy: $0 compare"
  info "Or try one service:"
  info "  curl -k --connect-to ::$(node_ip):$((443 + PREVIEW_OFFSET)) https://finance.bhenning.com/"
}

# remove_preview <proxy, not nginx>
remove_preview() {
  local app
  app="$(app_of "$1")-preview"
  k delete deployment "$app" --ignore-not-found \
    && k delete configmap "$app-config" --ignore-not-found \
    && k delete secret "$app-tls" --ignore-not-found
}

cmd_preview_stop() {
  local p
  for p in "${PREVIEWABLE[@]}"; do remove_preview "$p" || return 1; done
}

# Removes the preview after a successful switch. The switch itself is already
# done, so a problem here is only a warning.
retire_preview() {
  [[ -n "$(preview_proxy)" ]] || return 0
  info "Removing the preview..."
  cmd_preview_stop >/dev/null || warn "Could not remove the preview. Try: $0 preview-stop"
}

cmd_compare() {
  local ip tmp host live preview rc=0
  [[ -n "$(preview_proxy)" ]] || die "The preview is not running. Start it with: $0 preview <envoy|traefik|haproxy|caddy>"
  ip=$(node_ip)
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  probe_hosts "$tmp" "$ip" live=443 "preview=$((443 + PREVIEW_OFFSET))"
  local red yellow green reset color note same=0 down=0 differ=0
  set_colors
  printf '%-32s %-6s %s\n' HOST LIVE PREVIEW
  for host in $(all_hosts); do
    live=$(<"$tmp/$host.live"); preview=$(<"$tmp/$host.preview")
    color="" note=""
    case "$live $preview" in
      # An unreachable backend is 502, 503 or 504, depending on the proxy
      50[234]" "50[234])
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

# deploy <proxy> <replicas> <nginx image>
deploy() {
  if [[ "$1" == nginx ]]; then apply_nginx "$3" "$2"
  else apply_proxy "$1" "$(app_of "$1")" 0 "$2"; fi
}

# make_live <proxy>
make_live() {
  local proxy=$1 app image="" others previous p
  app=$(app_of "$proxy")
  others=$(live_proxies "$proxy")
  previous=${others%%$'\n'*}
  require_certs
  if [[ "$proxy" == nginx ]]; then
    image=$(nginx_image)
    ensure_image nginx "$image"
    check_nginx "$image"
  else
    [[ "$proxy" != caddy ]] || ensure_image caddy "$(caddy_image)"
    check_config "$proxy" 0
    apply_secret "$app"
    apply_config "$proxy" "$app" 0
  fi
  if [[ -n "$previous" && "$(replicas "$app")" -eq 0 ]]; then
    for p in $others; do [[ "$p" == "$previous" ]] || stop_app "$(app_of "$p")"; done
    deploy "$proxy" 0 "$image"
    switch_live "$(app_of "$previous")" "$app"
  else
    for p in $others; do stop_app "$(app_of "$p")"; done
    deploy "$proxy" 1 "$image"
    k rollout status "deployment/$app" --timeout=90s \
      || die "$proxy did not become ready. To use another proxy, run $0 with its name"
  fi
  point_service "$app"
  retire_preview
  info "$proxy is live.${previous:+ To go back: $0 $previous}"
}

# --- main --------------------------------------------------------------------

for tool in kubectl openssl; do
  command -v "$tool" >/dev/null || die "'$tool' is required but not found in PATH"
done

case "${1:-}" in
  status)       cmd_status ;;
  preview)      cmd_preview "${2:-}" ;;
  preview-stop) cmd_preview_stop ;;
  compare)      cmd_compare ;;
  nginx|envoy|traefik|haproxy|caddy)
                make_live "$1" ;;
  *)            usage; exit 1 ;;
esac
