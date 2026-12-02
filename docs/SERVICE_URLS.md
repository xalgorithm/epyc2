# Main Cluster Service URLs

Services exposed by the main kubeadm cluster (control plane bumblebee, 192.168.0.32). Verified 2026-12-02.

All web apps go through the nginx ingress controller at **192.168.0.35** and are routed by hostname. They use plain HTTP and have no TLS.

## Name resolution

The `.home` names are not in DNS. Add these lines to `/etc/hosts` (`sudo nano /etc/hosts`):

```
192.168.0.35  automate.home immich.home prowlarr.home radarr.home sabnzbd.home mylar.home
192.168.0.35  grafana.home prometheus.home loki.home mimir.home nest.home
```

## Web applications

| Service | URL | Namespace | Notes |
|---|---|---|---|
| n8n (automation) | http://automate.home | automation | Workflow editor |
| Immich (photos) | http://immich.home | immich | Mobile app server URL is the same |
| Prowlarr | http://prowlarr.home | media | Login page |
| Radarr | http://radarr.home | media | Login page |
| SABnzbd | http://sabnzbd.home | media | |
| Mylar (comics) | http://mylar.home | media | Reinstalled 2026-12-02 |
| Grafana | http://grafana.home | monitoring | Admin login is set in `terraform/monitoring.tf` |
| Prometheus | http://prometheus.home | monitoring | Opens at /graph |
| Nest data API | http://nest.home/docs | nest | API docs; `/` returns 404 |

## APIs and data sources

| Service | URL | Notes |
|---|---|---|
| Loki | http://loki.home | Health check at `/ready`; `/` returns 404 |
| Mimir | http://mimir.home | Health check at `/ready`. Prometheus-compatible API at `/prometheus`, which needs an `X-Scope-OrgID` header |

## Non-HTTP endpoints

| Service | Address | Protocol | Use |
|---|---|---|---|
| Container registry | `192.168.0.32:30500` (any node IP works) | HTTP, insecure | `docker push 192.168.0.32:30500/<image>` with the registry listed under insecure registries. Holds `nest-data` |
| syslog-ng | `192.168.0.36:514` | UDP and TCP | Syslog target for OPNsense and other devices |
| Promtail syslog | `192.168.0.36:1514` | TCP | RFC5424 syslog into Loki |
| Kubernetes API | `https://192.168.0.32:6443` | HTTPS | `kubectl --context energon` |

## Internal-only services

These are ClusterIP services, reachable only from inside the cluster or with `kubectl port-forward`:

| Service | Port | Example |
|---|---|---|
| immich-postgres | 5432 | `kubectl --context energon -n immich port-forward svc/immich-postgres 5432` |
| immich-redis | 6379 | |
| nest-postgres | 5432 | `kubectl --context energon -n nest port-forward svc/nest-postgres 5432` |
| proxmox-exporter | 9221 | metrics |
| node-exporter / kube-state-metrics | 9100 / 8080 | metrics |
| backup-metrics | 8080 | metrics |

## Leftovers

- A Traefik NodePort on 30080 and 30443 is running but routes nothing. Every request returns 404. It appears to be left over from an earlier K3s setup.
