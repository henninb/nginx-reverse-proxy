# Nginx Reverse Proxy

Nginx reverse proxy that terminates TLS for `*.bhenning.com` and `*.brianhenning.com` and routes
traffic to internal services. It runs on Kubernetes with `hostNetwork: true`, binding directly to
port 443 on the node. A Docker deployment is also available. On Kubernetes, the live proxy can be
switched between nginx and [Envoy](#switch-between-nginx-and-envoy).

- TLS termination, with the certificate selected by SNI
- HTTP reverse proxying, plus TCP stream proxying
- One script, `proxy-toggle.sh`, to deploy and switch proxies on Kubernetes

## Prerequisites

- `docker` or `podman`
- `kubectl` configured for the cluster, and SSH access to `debian-k8s-worker-01` (Kubernetes only)
- Certificate files in the project root (ignored by git):
  - `bhenning.fullchain.pem`, `bhenning.privkey.pem`
  - `brianhenning.fullchain.pem`, `brianhenning.privkey.pem`

## Deploy to Kubernetes

```bash
./proxy-toggle.sh nginx
```

This deploys the nginx config in this repository and makes nginx live. It builds the image with the
config and certificates baked in, copies it to the node over SSH, and checks the config there before
touching live traffic. If nothing changed since the last build, the build is skipped. No registry is
needed. To run Envoy instead, see [below](#switch-between-nginx-and-envoy).

| Setting | Value |
|---|---|
| Node | `debian-k8s-worker-01` |
| Replicas | 1, `Recreate` strategy |
| Resources | 128Mi-256Mi memory, 100m-200m CPU |
| Liveness probe | tcpSocket 443, 10s initial delay, 30s period |
| Readiness probe | tcpSocket 443, 5s initial delay, 10s period |

To deploy through the in-cluster registry instead, use `./deploy-with-local-registry.sh`. It uses
`k8s/deployment.yaml`, which pins the pod to `debian-k8s-worker-02`.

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

# Envoy, if deployed
./proxy-toggle.sh preview-stop
kubectl delete deployment envoy-reverse-proxy
kubectl delete configmap envoy-reverse-proxy-config
kubectl delete secret envoy-reverse-proxy-tls
```

### Older manifests

`k8s/deploy.sh`, `k8s/cleanup.sh` and `k8s/kustomization.yaml` reference `k8s/service.yaml`, which is
not in the repository, so they fail as written. `k8s/ingress.yaml` also expects the
`nginx-reverse-proxy-service` that file would define.

## Switch between nginx and Envoy

Envoy v1.40.2 is set up as a replacement for nginx, with the same hostnames, routes and TCP streams.
Both need the same ports on `debian-k8s-worker-01`, so only one is live at a time. The other stays
deployed with 0 replicas.

```bash
./proxy-toggle.sh status         # Which proxy is live
./proxy-toggle.sh preview        # Run Envoy beside the live proxy, on ports +10000 (443 -> 10443)
./proxy-toggle.sh compare        # Compare status codes from the live proxy and the preview
./proxy-toggle.sh preview-stop   # Remove the preview
./proxy-toggle.sh envoy          # Deploy the current Envoy config and make it live
./proxy-toggle.sh nginx          # Deploy the current nginx config and make it live
```

Switching interrupts traffic for a few seconds and drops open connections. The new
config is checked on the node first, and the previous proxy is restored automatically if the new one does
not start. A successful switch also removes the preview; a failed one leaves it running.

- **Config:** `envoy/envoy.yaml`. Keep the `# listen` comment on listening ports; the preview uses it.
  Changes to services must be made in both `nginx/nginx.conf` and `envoy/envoy.yaml`.
- **Apply config or certificate changes:** run `./proxy-toggle.sh nginx` or `./proxy-toggle.sh envoy`
  again. Both always deploy what is in this repository, committed or not.
- **Error page:** shown for errors the proxy generates itself. The HTML is in both `nginx/nginx.conf`
  (`$error_page_html`) and `envoy/envoy.yaml` (`local_reply_config`, where a literal `%` is `%%`).
  New nginx server blocks need `include /etc/nginx/error-page.conf;`.
- **Upgrade Envoy:** change `ENVOY_IMAGE` in `proxy-toggle.sh`.
- **Logs:** `kubectl logs -l app=envoy-reverse-proxy -f`
- **Admin interface:** `kubectl port-forward deployment/envoy-reverse-proxy 9901`, then open
  `http://localhost:9901`. It listens only on the node's loopback address.

Envoy differs from nginx in these ways:

| Behavior | nginx | Envoy |
|---|---|---|
| Unknown hostname or bare IP | pfSense | 404 |
| Backend unreachable | 502 | 503 |
| Request body limit | 1 MB, except Immich (50 GB) | None |
| Certificates of public backends | Not verified | Verified |
| DNS unavailable at startup | Does not start | Starts; affected services return 503 |

## Deploy with Docker

```bash
# Validate the certificates, then build and run on the remote Docker host (192.168.10.10)
./run-docker.sh

# Or run locally
docker compose -f nginx/docker-compose.yml up -d --build
```

Both publish port 443 only, not the stream ports. The `calendar` and `ecobee` upstreams use
cluster-internal hostnames, which nginx must resolve at startup, so remove them from `nginx/nginx.conf`
when running outside Kubernetes.

```bash
ssh debian-dockerserver 'docker logs nginx-reverse-proxy'
ssh debian-dockerserver 'docker exec nginx-reverse-proxy nginx -t'
ssh debian-dockerserver 'docker exec nginx-reverse-proxy nginx -s reload'
```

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
because local DNS resolves `vercel.bhenning.com` back to this proxy.

### External sites

- `bh-site5.netlify.app`
- `nextjs-website.pages.dev`
- `nextjs-website-alpha-weld.vercel.app`

## Certificates

```bash
./cert-expire-status.sh                        # Expiry of both certificates
sh scripts/check-cert-expiry.sh <path> [...]   # Expiry and certificate/key match
```

Certificates are baked into the nginx image by `proxy-toggle.sh` and `run-docker.sh`, and stored in a
Kubernetes secret by `proxy-toggle.sh` for Envoy. After renewing them, redeploy whichever proxies you
use.

`k8s/create-secrets.sh` writes private keys, base64-encoded but not encrypted, to
`k8s/ssl-private-keys-secret.yaml`. The generated secret files are ignored by git; keep them that way.

## Related

- [Proxmox proxy notes](PROXMOX-PROXY-BUG.md): why the Proxmox server block overrides headers and injects CSS
- [Exposing port 443 on Talos](k8s/EXPOSE-PORT-443.md): options for the earlier NodePort setup
- `~/ansible/debian-k8/playbooks/README-nginx-reverse-proxy.md`: Ansible deployment
