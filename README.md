# horizon-infrastructure

Local stack, CI workflows, Helm chart, observability and SLOs for **Horizon Social Network**.

## Local stack (Docker Compose, S1-09)

One command starts the gateway, the api, MongoDB, Redis and Prometheus (and the web app once it exists).

```bash
make up          # pull images from GHCR, start, wait until healthy
make up-local    # build api/web from ../horizon-backend and ../horizon-web instead
make test        # smoke tests through the gateway
make logs | make ps | make down
make clean       # also deletes the MongoDB/Redis volumes of this stack
```

No `make` (e.g. Windows)? Every target works with `bash scripts/stack.sh <target>` (Git Bash).

`make up-local` expects the repositories **side by side**, in the same parent folder:

```text
horizon/
├── horizon-infrastructure/   ← you are here
├── horizon-backend/
└── horizon-web/
```

Elsewhere? Set `BACKEND_DIR` and `WEB_DIR` in `.env`. If `make up` fails with a 403 from GHCR, the
images are not public yet: use `make up-local`.

The first run creates `.env` from `.env.example` with a random `JWT_SECRET`. `.env` is git-ignored.

| URL | Goes to |
| --- | --- |
| http://localhost:8080/ | web (Next.js), profile `web` |
| http://localhost:8080/api/... | api, with `/api` stripped (`/api/health` → `/health`) |
| http://localhost:8080/ws | api WebSocket (S3) |
| http://localhost:9090/targets | Prometheus (S2-09): scrapes the api, the gateway and itself |
| http://localhost:3001 | Grafana: the "Horizon: API overview and SLOs" dashboard (no login to view) |

Only the gateway, Prometheus and Grafana publish a port, all on `127.0.0.1`. **If 8080 is already used** (Jenkins, another proxy...), set
`GATEWAY_PORT=8081` (or any free port) in `.env`, then `make down && make up`: otherwise the
gateway cannot bind and `make test` stops with "gateway container is not running". Debug the data
stores with `docker compose exec mongo mongosh` or `docker compose exec redis redis-cli`.

### Prometheus (S2-09)

`compose/prometheus/prometheus.yml` scrapes every 15 s: `api` (`api:8000/metrics`, directly, not
through `/api`), `worker` (`worker:9101`, the fan-out metrics), `gateway` (Traefik metrics) and `prometheus`. Open http://localhost:9090/targets:
the targets should be **UP** within 15 s of `make up`; `make test` fails if `api` or `worker` is not. Data
is kept 7 days in the `prometheus-data` volume (`make clean` deletes it). If 9090 is taken, set
`PROMETHEUS_PORT` in `.env`.

### Grafana dashboard and failure drill (demo)

`compose/grafana/` provisions Grafana with Prometheus as its data source and one dashboard,
"Horizon: API overview and SLOs": is the api up, availability against the 99.5 % SLO, p95 latency
against 500 ms, the error budget left for sign-in, traffic by status and route, sign-ins by result,
and the gateway. It reads the same series as the SLO drafts in `slo/`. Viewing needs no login; to edit
(the dashboard is provisioned, so save changes to `charts/horizon/dashboards/horizon-overview.json`, shared with the cluster), sign in as
`admin` with `GRAFANA_ADMIN_PASSWORD` (default `horizon-local`, local use only). If 3001 is taken,
set `GRAFANA_PORT` in `.env`.

The "Feed: reads, fan-out and delivery" row covers the feed journey (S3): feed reads served from Redis
or rebuilt from MongoDB (`feed_read_total`), GET /feed p95 against the 500 ms of `slo/feed.yml`, the
share of feed pages under 500 ms and of live deliveries under 2 s (objectives 95 % and 99 %), fan-out
runs by result (`gave_up` in red: a post that missed its feeds after every retry), fan-out duration, feeds written
per post, and post-to-feed delivery p95 against 2 s (`feed_delivery_seconds`). The fan-out series are
summed over the api and the worker, so they read the same in `inline` and `celery` mode.

Two scripts make the graphs move for a demo:

```bash
bash scripts/demo-traffic.sh 300     # steady traffic through the gateway (terminal 1)
bash scripts/demo-failure.sh redis   # terminal 2: stops Redis 60 s, prints /health/ready, restarts it
```

While Redis is down `/health/ready` answers 503, sign-in answers 503 (the sessions store is down),
the "5xx per second" and availability panels move, and everything returns to 200 once Redis is back.

The gateway is Traefik with the same routes as the Kubernetes Ingress, so the refresh cookie
path (`/api/auth`) and same-origin calls behave like in the cluster.

### Feed fan-out worker (S3-02)

`worker` runs the backend image as a Celery worker (`celery -A app.worker worker --pool solo`),
decision 2 of the decisions log. `POST /posts` stores the post, queues its id on Redis (the broker)
and answers 201; the worker then writes the post into the Redis feed of its author and of each
accepted connection. Its metrics (`feed_fanout_runs_total`, `feed_fanout_duration_seconds`,
`feed_fanout_feeds`) are on `worker:9101` for Prometheus.

- **Logs:** `docker compose logs -f worker` shows one `Task feed.fan_out[...] succeeded` line per post.
- **Worker stopped:** posts are still created; their ids wait in the Redis list `celery` and the
  feeds catch up as soon as the worker is back (`docker compose start worker`).
- **Fallback:** `FANOUT_MODE=inline` in `.env`, then `make down && make up`: the api runs the
  fan-out itself and the `feed_fanout_*` series come from the `api` job. The `worker` container
  keeps running but receives nothing.
- **More throughput:** `docker compose up -d --scale worker=3`, not a bigger pool.

`make up-local` builds the worker from the same `BACKEND_DIR` as the api (one image).

### Using a local build of one service

```bash
# .env
BACKEND_DIR=../horizon-backend   # any checkout or branch
COMPOSE_PROFILES=web             # once horizon-web has a Dockerfile (S1-10)
```

then `make up-local`. `make up` pulls the `:main` images that the reusable workflows (below) push
to GHCR once backend and web call them.

### Sign in with Google

Off until `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` are set in `.env` (never commit them);
while off, the web app hides the Google button. The OAuth client is a "Web application" client in
Google Cloud Console. Its authorized redirect URIs must include
`http://localhost:<GATEWAY_PORT>/api/auth/google/callback` for every port the team uses
(`8080` by default, so a teammate on `GATEWAY_PORT=8088` needs the `8088` one added).
`GOOGLE_REDIRECT_URI` follows `GATEWAY_PORT` unless set. Only verified `horizon-tech.tn` and
`horizon-university.tn` accounts can sign in. After changing `.env`: `make down && make up-local`.

### Smoke tests

`scripts/smoke-test.sh` checks, through the gateway: api liveness and readiness (MongoDB + Redis),
prefix stripping, `/metrics`, a protected route returning 401, login rejecting an unknown user,
`/` once the web app runs, the fan-out worker being healthy, and the Prometheus `api` and `worker` targets being up. It refuses to run if this stack's `gateway` container is not up
(set `BASE_URL` to test another gateway).

## Kubernetes: the Helm chart (S4-06)

`charts/horizon` deploys the same system as the Compose stack: web, api and the Celery worker as
Deployments, MongoDB and Redis as StatefulSets with a volume each, and a Traefik Ingress with the
gateway's routes (`/` to web, `/api` to the api with the prefix stripped, `/ws` to the api).

```bash
# Once per cluster: Traefik as the ingress controller (namespace traefik, the chart's default)
helm repo add traefik https://traefik.github.io/charts
helm upgrade --install traefik traefik/traefik -n traefik --create-namespace
# The images are private on GHCR: a pull secret, then the release
kubectl create namespace horizon
kubectl -n horizon create secret docker-registry ghcr --docker-server=ghcr.io \
  --docker-username=<github user> --docker-password=<token with read:packages>
helm upgrade --install horizon charts/horizon -n horizon \
  --set 'imagePullSecrets[0].name=ghcr' --set publicUrl=https://<host>
bash scripts/k8s-smoke-test.sh https://<host> horizon
```

On a local kind cluster, load locally built images instead of the pull secret
(`kind load docker-image ...`, then `--set images.api.repository=... --set images.pullPolicy=Never`).

Settings carried over from Compose, and why:

- **Secrets.** `JWT_SECRET` is generated on install and kept on every upgrade (a new one would sign
  everyone out); set `secrets.jwtSecret` or `secrets.existingSecret` to manage it yourself.
  Without either, the first `helm upgrade` after the install restarts the api and the worker once even
  with nothing changed (the install renders the secret twice, so their checksum annotation differs from
  the stored one); from then on upgrades are stable.
- **`api.forwardedAllowIps` (default `*`) with a NetworkPolicy.** Only pods of the ingress controller's
  namespace (`ingress.controllerNamespace`) reach the api, so no other pod can forge `X-Forwarded-For`
  and dodge the per-IP rate limit. Add the monitoring namespace to `networkPolicy.extraNamespaces`
  when Prometheus scrapes the api (S4-09). The CNI must enforce NetworkPolicies (kind's does).
- **Stopping cleanly.** The api waits `api.preStopSeconds` (5 s) before it stops, as Kubernetes may
  still route to it for a moment after SIGTERM; the grace period stays 30 s. The worker finishes its
  task on SIGTERM and needs no wait.
- `REFRESH_COOKIE_PATH=/api/auth` matches the Ingress prefix; `api.fanoutMode: celery` deploys the
  worker (`inline` leaves it out); the rate limits stay at their defaults.

Probes: the api is ready only while MongoDB and Redis answer (`/health/ready`) and alive on `/health`;
the worker is ready once it answers a Celery ping. The api and the worker run as uid 10001 with a
read-only root filesystem, like in Compose; the web runs as non-root but writable (Next.js writes its
cache), as in Compose too.

### Monitoring on the cluster (S4-09)

kube-prometheus-stack (Prometheus Operator, Prometheus, Grafana, kube-state-metrics, node-exporter)
in the namespace `monitoring`, with `k8s/monitoring/kube-prometheus-stack.values.yaml`:

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack -n monitoring \
  --create-namespace -f k8s/monitoring/kube-prometheus-stack.values.yaml --set grafana.adminPassword=<password>
# Horizon scraped and its dashboards loaded (on an existing release: --reset-then-reuse-values)
helm upgrade --install horizon charts/horizon -n horizon --set monitoring.enabled=true ...
# The gateway panel: let Traefik's chart create its ServiceMonitor
helm upgrade traefik traefik/traefik -n traefik --reuse-values --set metrics.prometheus.serviceMonitor.enabled=true
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80   # http://localhost:3000
```

With `monitoring.enabled=true` the chart adds a ServiceMonitor for the api and a PodMonitor for the
worker, relabelled `job="api"` and `job="worker"` like in Compose, so the same queries, dashboards and
SLO specs work on both; the api's NetworkPolicy lets the `monitoring` namespace in. Dashboards are code:
every `charts/horizon/dashboards/*.json` becomes a ConfigMap the Grafana sidecar loads.
"Horizon: API overview and SLOs" is the Compose dashboard (Compose mounts the same file);
"Horizon: platform (Kubernetes)" shows ready replicas, restarts, CPU, memory, volume use and scrape
targets per workload (volume use needs a storage driver that reports kubelet volume stats; kind's
local-path does not). Alertmanager stays off until S5-03.

### Service mesh: Istio (S4-12)

[ADR 0002](https://github.com/Horizon-Social-Network-M2-SRE/horizon-documentation/blob/main/docs/adr/0002-istio-service-mesh.md):
istiod only (minimal profile), sidecars on web, api and worker, **mTLS STRICT** between them,
MongoDB and Redis outside the mesh, Traefik stays the ingress.

```bash
# Istio 1.32: the charts come in the release archive (the Helm repo index is empty and the old
# gcr.io chart registry is gone, Dec 2026); the images come from docker.io/istio.
gh release download 1.32.2 -R istio/istio -p 'istio-1.32.2-linux-amd64.tar.gz*'
sha256sum -c istio-1.32.2-linux-amd64.tar.gz.sha256 && tar xzf istio-1.32.2-linux-amd64.tar.gz
C=istio-1.32.2/manifests/charts
helm upgrade --install istio-base $C/base -n istio-system --create-namespace --wait
helm upgrade --install istiod $C/istio-control/istio-discovery -n istio-system -f k8s/istio/istiod.values.yaml --wait
# Traefik gets a sidecar for its outbound traffic, so it talks mTLS to web and api
helm upgrade traefik traefik/traefik -n traefik --reuse-values -f k8s/istio/traefik-sidecar.values.yaml
helm upgrade --install horizon charts/horizon -n horizon --set mesh.enabled=true ...   # existing release: --reset-then-reuse-values
istio-1.32.2/bin/istioctl x describe pod <api pod> -n horizon   # "Workload mTLS mode: STRICT"
```

With `mesh.enabled=true` the chart labels the web, api and worker pods for injection (MongoDB and
Redis explicitly not) and adds a `PeerAuthentication` in STRICT mode. Two Traefik annotations on
the web and api Services make Traefik send to the Service address with that address as Host. Without
them Traefik's sidecar does not recognise the Service, passes the request through in plain text,
and the api and web reset it (503 `upstream connect error ... connection termination`).
With monitoring on, Prometheus scrapes the metrics the sidecar merges on port 15020 (the app's
own plus `istio_requests_total` and `istio_request_duration_milliseconds`), still as `job="api"`
and `job="worker"`, plus `job="web"` for the traffic to the web pages. The NetworkPolicy lets the
`monitoring` namespace reach that port. The "Service mesh" row of "Horizon: platform (Kubernetes)"
shows the share of requests in mTLS, requests between services and the mesh p95 latency.

Measured on kind: about 30 MiB and 2 to 3 mCPU per sidecar at demo traffic, 40 MiB for istiod;
GET /feed p95 unchanged (47.5 ms); the failure drill (S4-11) gives the same results in the mesh.
A pod without a sidecar cannot call the api any more (connection reset).

## Operations: runbooks and post-mortems

What to do when something breaks on the stack, and what we learned when it did.

| | |
| --- | --- |
| [runbooks/redis-down.md](runbooks/redis-down.md) | Redis is down: sign-in answers 503. How to recognise it, check, recover and confirm, and what not to do |
| [postmortems/2026-12-16-redis-drill.md](postmortems/2026-12-16-redis-drill.md) | The Redis failure drill of the Sprint 2 demo (draft until the demo): timeline, error budget used, action items |

A post-mortem is blameless and ends with action items that have an owner. Write one for every real
outage, and for every drill whose lessons we want to keep.

## CI

`.github/workflows/compose.yml` validates the Compose files and scripts, then starts the stack
from `horizon-backend` `main` and runs the smoke tests. The job fails if the backend has no Dockerfile.

`.github/workflows/reusable-ci.yml` runs actionlint on every workflow, then calls the reusable
workflows of the same commit against the apps in `tests/fixtures/` (they never push an image).

## Reusable CI workflows (S1-02)

Every code repository gets the same checks by calling one workflow instead of copying a pipeline.

| Workflow | Jobs (check names: `<caller job> / <job>`) |
| --- | --- |
| `python-ci.yml` | `lint` (ruff check + format), `test` (pytest, optional MongoDB/Redis), `secrets` (gitleaks), `image` |
| `node-ci.yml` | `lint`, `test`, `build` (npm scripts), `secrets` (gitleaks), `image` |

`image` builds the Dockerfile, scans it with Trivy and, **only on a push to the default branch and
after every other job passed**, pushes the scanned image as
`ghcr.io/horizon-social-network-m2-sre/<repo>:sha-<commit>` and `:main`. Pull requests build and
scan, never push. The workflow outputs `image`, `tag` and `digest` for later deployment steps.

### Calling them

```yaml
# horizon-backend/.github/workflows/ci.yml
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  ci:
    uses: Horizon-Social-Network-M2-SRE/horizon-infrastructure/.github/workflows/python-ci.yml@main
    permissions:
      contents: read
      packages: write   # always required: the image job asks for it, even when it does not push
    with:
      mongo-image: mongo:7
      redis-image: redis:7
```

```yaml
# horizon-web/.github/workflows/web-ci.yml (same on/permissions)
jobs:
  ci:
    uses: Horizon-Social-Network-M2-SRE/horizon-infrastructure/.github/workflows/node-ci.yml@main
    permissions:
      contents: read
      packages: write
```

### Inputs

| Input | Workflow | Default | Purpose |
| --- | --- | --- | --- |
| `working-directory` | both | `.` | Folder with `pyproject.toml`/`package.json` and the Dockerfile |
| `python-version` | python | `3.13` | |
| `install-command` | python | `pip install -e '.[dev]'` | Installs the project and pytest |
| `ruff-version` | python | `0.17.6` | ruff release; the rules come from the repository's `[tool.ruff]` |
| `ruff-format` | python | `true` | Also run `ruff format --check` |
| `pytest-args` | python | `-ra` | |
| `mongo-image`, `redis-image` | python | empty (no service) | Start the service and export `TEST_MONGODB_URI` (`mongodb://localhost:27017`), `TEST_REDIS_URL` (`redis://localhost:6379/15`) and `REQUIRE_SERVICES=1`. The image must ship `mongosh` / `redis-cli` for the health check |
| `node-version` | node | `22` | |
| `lint-script`, `build-script` | node | `lint`, `build` | npm scripts; must exist; empty skips the job |
| `test-script` | node | `test` | Warns instead of failing while the script does not exist |
| `image` | both | `true` | Build and scan an image |
| `image-name` | both | repository name | Under `ghcr.io/<owner>/` |
| `dockerfile` | both | `Dockerfile` | Relative to `working-directory` |
| `push` | both | `true` | Push on the default branch |
| `trivy-severity` | both | `CRITICAL,HIGH` | Fails on these when a fixed version exists |

### Security choices

- Trivy fails on fixable `CRITICAL`/`HIGH` vulnerabilities only. Accept one with a reason in a
  `.trivyignore` next to the Dockerfile; fix the rest (often by removing `npm`/`pip` from the
  runtime stage, which nothing uses at run time).
- gitleaks scans the whole history (a secret removed later is still leaked). Allow-list a false
  positive by fingerprint in `.gitleaksignore`; rotate a real one.
- Only `actions/*` actions are used. Trivy, gitleaks and actionlint run from images pinned by version
  and digest, and the image pushed is the image scanned (no rebuild).
- Callers pin `@main`: a change here reaches every repository at once, so it is tested by
  `reusable-ci.yml` first and reviewed like code.

### One-time setup (organisation owner)

- **Package visibility**: the first push creates the GHCR package as private. Make
  `horizon-backend` and `horizon-web` public (package settings) so `make up` can pull without logging in.
- **Required checks**: calling the workflow renames the checks. Update each `protect-main` ruleset
  in the same change as the caller, or every pull request waits for checks that no longer report:
  backend `test` becomes `ci / test` (keep `container`), web `Lint and type-check` becomes `ci / lint`
  (keep `Image builds and serves on port 3000`).
