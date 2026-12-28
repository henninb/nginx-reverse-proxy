# Nginx Reverse Proxy

Nginx reverse proxy that terminates TLS for `*.bhenning.com` and `*.brianhenning.com` and routes
traffic to internal services. It runs on Kubernetes with `hostNetwork: true`, binding directly to
port 443 on the node. The live proxy can be [switched](#switch-between-proxies) between nginx, Envoy, Traefik,
HAProxy and Caddy.

- TLS termination, with the certificate selected by SNI
- HTTP reverse proxying, plus TCP stream proxying
- One script, `proxy-toggle.sh`, to deploy and switch proxies on Kubernetes

## Prerequisites

- For nginx and Caddy only: `docker` or `podman`, and SSH access to `debian-k8s-worker-01`
- `kubectl` configured for the cluster, and `openssl`
- Certificate files in `certs/` (ignored by git):
  - `bhenning.fullchain.pem`, `bhenning.privkey.pem`
  - `brianhenning.fullchain.pem`, `brianhenning.privkey.pem`

## Deploy to Kubernetes

```bash
./proxy-toggle.sh nginx
```

This deploys the nginx config in this repository and makes nginx live. It builds the image with the
config and certificates baked in, copies it to the node over SSH, and checks the config there before
touching live traffic. If nothing changed since the last build, the build is skipped. No registry is
needed. To run another proxy instead, see [below](#switch-between-proxies).

| Setting | Value |
|---|---|
| Node | `debian-k8s-worker-01` |
| Replicas | 1, `Recreate` strategy |
| Resources | 128Mi-256Mi memory, 100m-200m CPU |
| Liveness probe | tcpSocket 443, 10s initial delay, 30s period |
| Readiness probe | tcpSocket 443, 5s initial delay, 10s period |

> **Do not add iptables NAT redirects (443 to 30443) when using `hostNetwork`.** They break direct
> port binding.

### Verify and troubleshoot

```bash
kubectl get pods -l app=nginx-reverse-proxy -o wide
kubectl logs -l app=nginx-reverse-proxy -f
kubectl exec -it deployment/nginx-reverse-proxy -- nginx -t
kubectl exec -it deployment/nginx-reverse-proxy -- /bin/sh
curl -k https://192.168.10.12:443
```

Requests for the bare IP or an unknown hostname go to pfSense, because nginx uses the first server
block when no `default_server` is set.

### Remove

```bash
kubectl delete deployment,service nginx-reverse-proxy
kubectl delete configmap nginx-config --ignore-not-found   # From older deployments

# The other proxies, if deployed
./proxy-toggle.sh preview-stop
for p in envoy traefik haproxy caddy; do
  kubectl delete deployment "$p-reverse-proxy" --ignore-not-found
  kubectl delete configmap "$p-reverse-proxy-config" --ignore-not-found
  kubectl delete secret "$p-reverse-proxy-tls" --ignore-not-found
done
```

## Switch between proxies

Envoy v1.40.2, Traefik v3.8.3, HAProxy 3.5.1 and Caddy 2.11.9 are set up as replacements for nginx, with the same
hostnames, routes and TCP streams. All of them need the same ports on `debian-k8s-worker-01`, so only one
is live at a time.
The others stay deployed with 0 replicas.

```bash
./proxy-toggle.sh status            # Which proxy is live, and whether each domain responds
./proxy-toggle.sh nginx             # Deploy the current nginx config and make it live
./proxy-toggle.sh envoy             # Deploy the current Envoy config and make it live
./proxy-toggle.sh traefik           # Deploy the current Traefik config and make it live
./proxy-toggle.sh haproxy           # Deploy the current HAProxy config and make it live
./proxy-toggle.sh caddy             # Deploy the current Caddy config and make it live

./proxy-toggle.sh preview haproxy   # Run HAProxy beside the live proxy, on ports +10000 (443 -> 10443)
./proxy-toggle.sh preview traefik   # The same for Traefik
./proxy-toggle.sh preview caddy     # The same for Caddy
./proxy-toggle.sh preview envoy     # The same for Envoy; only one preview runs at a time
./proxy-toggle.sh compare           # Compare status codes from the live proxy and the preview
./proxy-toggle.sh preview-stop      # Remove the preview
```

Switching interrupts traffic for a few seconds and drops open connections. The new
config is checked on the node first, each key must match its certificate, and the previous proxy is restored automatically if the new one does
not start. A successful switch also removes the preview; a failed one leaves it running.

- **Changing services:** make the change in `nginx/nginx.conf`, `envoy/envoy.yaml`,
  `traefik/dynamic.yaml`, `haproxy/haproxy.cfg` and `caddy/Caddyfile`. Keep the `# listen` comments in the Envoy and Traefik files; the preview uses them.
- **Apply config or certificate changes:** run `./proxy-toggle.sh` with the name of the live proxy again.
  It always deploys what is in this repository, committed or not.
- **Error page:** shown for errors the proxy generates itself. The HTML is in `nginx/nginx.conf`
  (`$error_page_html`), `envoy/envoy.yaml` (`local_reply_config`), `traefik/dynamic.yaml`
  (`error-page-html`), `haproxy/error.html` and `caddy/error.html`. For Envoy and HAProxy, write a literal `%` as `%%`. New nginx server blocks need
  `include /etc/nginx/error-page.conf;`.
- **Upgrade a proxy:** change `ENVOY_IMAGE`, `TRAEFIK_IMAGE` or `HAPROXY_IMAGE` in `proxy-toggle.sh`. For
  nginx, change `nginx/Dockerfile`. For Caddy, change both version numbers in `caddy/Dockerfile`.
- **Logs:** `kubectl logs -l app=envoy-reverse-proxy -f`, with the name of the proxy in place of `envoy`
- **Status pages:** run `kubectl port-forward deployment/envoy-reverse-proxy 9901` (or `traefik-`,
  `haproxy-`), then open `http://localhost:9901`. For Traefik, open `http://localhost:9901/dashboard/`.
  They listen only on the node's loopback address. Caddy has no status page, only metrics at
  `http://localhost:9901/metrics`.

### Traefik files

| File | Contents |
|---|---|
| `traefik/traefik.yaml` | Ports, logging and client timeouts |
| `traefik/dynamic.yaml` | Routes, services, certificates and the error page HTML |
| `traefik/errorpage/` | Small plugin that serves the error page, which Traefik cannot do itself |

### HAProxy files

| File | Contents |
|---|---|
| `haproxy/haproxy.cfg` | Ports, routes, services and timeouts |
| `haproxy/certs.list` | Certificates, and which hostnames are HTTP/1.1 only |
| `haproxy/error.html` | Error page |

### Caddy files

| File | Contents |
|---|---|
| `caddy/Caddyfile` | Ports, routes, services, certificates and timeouts |
| `caddy/error.html` | Error page |
| `caddy/Dockerfile` | Builds Caddy with the `caddy-l4` plugin, which the TCP streams need |

The image is built and copied to the node like the nginx one, but only when the Dockerfile changes.
The config and certificates are mounted. Automatic certificates are off; Caddy uses the files in
`certs/`.

### Differences

| Behavior | nginx | Envoy | Traefik | HAProxy | Caddy |
|---|---|---|---|---|---|
| Unknown hostname or bare IP | pfSense | 404 | 404 | 404 | 404 |
| Backend unreachable | 502 | 503 | 502 | 503 | 502 |
| Request body limit | 1 MB, except Immich (50 GB) | None | None | None | None |
| Time limit for a whole request upload | None | None | 60 s, except Forgejo, Immich and Proxmox | None | None |
| Error page is sent to | Every client | Browsers | Browsers | Every client | Every client |
| 502, 503 and 504 pages sent by a service | Passed through | Passed through | Replaced by the error page in browsers | Passed through | Passed through |
| `X-Forwarded-For` sent by the client | Kept, client address added | Kept, client address added | Replaced by the client address | Kept, client address added | Replaced by the client address |
| Paths containing `/../` or `/./` | Resolved | Resolved | Resolved | Refused with 400 | Refused with 400 |
| Certificates of public backends | Not verified | Verified | Verified | Verified | Verified |
| DNS unavailable at startup | Does not start | Starts; affected services return 503 | Starts; affected services return 502 | Starts; affected services return 503 | Starts; affected services return 502 |
| Request headers with `_` in the name | Kept | Kept | Kept | Kept | Dropped |
| Time limit for connecting to a TCP stream backend | 5 s | 5 s | 5 s | 5 s | None (system default) |

## Services

Each name is served under both `bhenning.com` and `brianhenning.com`.

| Name | Backend |
|---|---|
| `bookkeeper` | `vercel.bhenning.com` |
| `calendar` | `calendar-app.default.svc.cluster.local:8000` |
| `ddwrt` | `192.168.10.2:443` |
| `ecobee` | `ecobee-manager.default.svc.cluster.local:8080` |
| `finance` | `192.168.10.10:8443` |
| `forgejo` | `192.168.10.10:80` |
| `frigate` | `192.168.7.175:8971` |
| `hdhomerun` | `192.168.10.60:80` |
| `immich` | `192.168.10.10:2283` |
| `influxdb` | `192.168.10.10:8086` |
| `jellyfin` | `192.168.7.175:8096` |
| `keylight` | `192.168.4.23:9123` |
| `netlify` | `nextjs-website-alpha-weld.vercel.app`, with finance API routes |
| `pfsense` | `192.168.10.1:8006` |
| `proxmox` | `192.168.10.5:8006` |
| `switch0` | `192.168.10.30:80` |
| `switch1` | `192.168.10.31:80` |
| `vercel` | `nextjs-website-alpha-weld.vercel.app`, with finance API routes |

### TCP streams

| Port | Service | Backend |
|---|---|---|
| 554 | Office camera | `192.168.7.247:554` |
| 555 | East camera | `192.168.7.219:554` |
| 556 | West camera | `192.168.7.224:554` |
| 557 | Front door camera | `192.168.4.29:19443` |
| 2222 | Forgejo SSH | `192.168.10.10:2222` |
| 5004 (TLS) | HDHomeRun stream | `192.168.10.60:5004` |
| 5432 | PostgreSQL | `192.168.10.10:5432` |
| 9100 | Printer | `192.168.4.22:9100` |

### DNS resolution

External backends use a variable in `proxy_pass` so nginx re-resolves them at runtime. The `vercel`
and `netlify` servers use the local resolver (`192.168.10.1`). `bookkeeper` must use `1.1.1.1`,
because local DNS resolves `vercel.bhenning.com` back to this proxy. Traefik cannot choose a DNS server
per service, so it uses Cloudflare's own name for the site, `vercel.bhenning.com.cdn.cloudflare.net`.

### External sites

- `bh-site5.netlify.app`
- `nextjs-website.pages.dev`
- `nextjs-website-alpha-weld.vercel.app`

## Certificates

```bash
./scripts/cert-expire-status.sh                # Expiry of both certificates
./scripts/check-cert-expiry.sh                 # Expiry and certificate/key match for certs/
```

Certificates are baked into the nginx image by `proxy-toggle.sh`, and stored in a Kubernetes
secret for the other proxies. After renewing them, redeploy whichever proxies you
use.

## Related

- [Proxmox proxy notes](PROXMOX-PROXY-BUG.md): why the Proxmox server block overrides headers and injects CSS
- `~/ansible/debian-k8/playbooks/README-nginx-reverse-proxy.md`: Ansible deployment
