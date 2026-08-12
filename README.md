# docker-cleanup-monitor

A Kubernetes DaemonSet that watches disk usage on **dockerd** nodes and runs
an aggressive `docker system prune` when a configurable threshold is
exceeded, with email reporting and an audit trail.

> **Runtime requirement:** this tool talks to `/var/run/docker.sock` and
> requires nodes running **Docker (dockerd)**, not containerd/CRI-O. Check
> with `kubectl get nodes -o wide` (CONTAINER-RUNTIME column) before
> deploying. On containerd nodes, prefer kubelet's built-in
> `imageGCHighThresholdPercent` / eviction settings, or ask for a
> `crictl`-based variant of this tool.

## Repo layout

```
docker-cleanup-monitor/
├── docker/                          # image source
│   ├── Dockerfile
│   └── cleanup.sh
├── charts/docker-cleanup-monitor/   # Helm chart - single source of truth
│   ├── Chart.yaml
│   ├── values.yaml                  # <-- edit THIS file to change any config
│   └── templates/
└── .github/workflows/               # CI: helm lint + image build/push
```

## Single source of truth

Every configurable value — image tag, thresholds, check interval, pruning
flags, node targeting, resource limits, email settings — lives in
[`charts/docker-cleanup-monitor/values.yaml`](charts/docker-cleanup-monitor/values.yaml).
Nothing is hardcoded in the templates. To change behavior, edit that one
file (or override it with `-f values-prod.yaml` / `--set key=value`) and
re-run `helm upgrade`.

## Quick start

```bash
# 1. Build & push the image (or let CI do it on push to main)
docker build -t ghcr.io/<org>/docker-cleanup-monitor:2.0 ./docker
docker push ghcr.io/<org>/docker-cleanup-monitor:2.0

# 2. Point values.yaml at your image
#    edit charts/docker-cleanup-monitor/values.yaml -> image.repository/tag

# 3. Create the SMTP secret out-of-band (never commit real creds)
kubectl create namespace docker-cleanup
kubectl create secret generic docker-cleanup-smtp -n docker-cleanup \
  --from-literal=SMTP_USER=you@gmail.com \
  --from-literal=SMTP_PASS='your-app-password'
#    then set secret.existingSecretName: "docker-cleanup-smtp" in values.yaml

# 4. Label the nodes that should run this (start with one)
kubectl label node <NODE_NAME> docker-cleanup/enabled=true

# 5. Install with dry-run on (default in values.yaml)
helm install docker-cleanup-monitor charts/docker-cleanup-monitor

# 6. Watch logs, confirm "[DRY RUN] Would execute..." lines appear
kubectl -n docker-cleanup logs -f -l app=docker-cleanup-monitor

# 7. Go live
#    edit values.yaml -> config.dryRun: false
helm upgrade docker-cleanup-monitor charts/docker-cleanup-monitor

# 8. Roll out to more nodes once stable
kubectl label node <NODE_NAME_2> docker-cleanup/enabled=true
```

## Stability features

- **Preflight check**: the container exits non-zero at startup if `docker`
  isn't reachable, instead of looping silently — you'll see
  `CrashLoopBackOff` immediately rather than a "healthy" pod doing nothing.
- **Log rotation**: `cleanup.log` and `audit.log` on the hostPath are
  rotated at `config.maxLogSizeKb` (default 10MB) so they can't grow
  unbounded and contribute to the same disk pressure this tool is meant to
  relieve.
- **Failure alerting**: after `config.maxConsecutiveFailures` failed
  disk-stat cycles, an alert email fires (if email is enabled) so a stuck
  node doesn't fail silently for days.
- **Graceful shutdown**: traps `SIGTERM`/`SIGINT` so rolling updates and
  node drains don't leave the process hanging until the grace period
  expires.

## Pushing to GitHub

```bash
cd docker-cleanup-monitor
git init
git add .
git commit -m "Initial commit: docker-cleanup-monitor Helm chart + image"
git branch -M main
git remote add origin https://github.com/<org>/docker-cleanup-monitor.git
git push -u origin main
```

The included workflow (`.github/workflows/build-and-lint.yaml`) will lint
the chart on every PR and build+push the image to GHCR on every push to
`main`. No secrets need to be added manually for the image build — it uses
the built-in `GITHUB_TOKEN`. SMTP credentials stay out of git entirely; they
live only in the cluster Secret you create in step 3 above.
