# Failure drill on Kubernetes: load plus pod kill (S4-11)

Rehearsal of the Sprint 5 drill (S5-06) on a kind cluster, so the real one does not run out of time.
The S5 version adds k6 load (S5-05) and the burn-rate alerts (S5-01, S5-03); this one checks that the
cluster recovers and measures what users see while it does.

## Before

1. A kind (or minikube) cluster with Traefik and the Helm release: README, "Kubernetes: the Helm chart".
   kube-prometheus-stack (S4-09) is optional but lets you watch the "Horizon: platform" and
   "Horizon: API overview and SLOs" dashboards during the drill.
2. `bash scripts/k8s-smoke-test.sh <ingress url> horizon` passes.
3. Not on the demo cluster during a demo: the drill deletes pods.

## Steps

`bash scripts/k8s-drill.sh <ingress url> horizon` runs them all and prints the results:

1. **Load.** One signed-in user, about 4 requests a second through the Ingress: readiness, the feed,
   the sign-in page, and a post every 4 s. Every answer is logged.
2. **Baseline,** 20 s: no failures expected.
3. **Kill an api pod** (`kubectl delete pod`). Measure: time until Kubernetes reports the Deployment ready
   and `/api/health/ready` answers 200 again; failed requests (5xx or no answer) from the kill to 15 s after.
4. **Kill the worker, then post** while no worker runs. The post waits in the broker (Redis) and must
   reach the feed once a new worker starts. Measure: time from the kill to the post in the feed.
5. **Kill the Redis pod** (StatefulSet, append-only file on its volume). Measure as in step 3, then
   check the user is still signed in (sessions live in Redis).

To do by hand instead: `kubectl -n horizon delete pod <pod>` and watch
`kubectl -n horizon get pods -w` next to the dashboards.

## Results of the rehearsal (28 Dec 2026)

kind v1.35, one node, Traefik 3.8, chart of S4-06, images from backend main (+ #82) and web main.

| Step | 1 api replica (chart default) | 2 api replicas |
|---|---|---|
| api pod killed | back in 4 s; **503 for ~4 s**: 29 of 205 requests (readiness, feed, 1 post) | back in 2 s; **0 failed** |
| worker killed, post meanwhile | post in the feed **3 s** after the kill, nothing lost | 2 s, nothing lost |
| Redis killed | back in 2 s; 1 failed readiness check | back in 2 s; 2 failed requests (503) |
| user still signed in after Redis restart | yes (append-only file) | yes |

A first run gave 32 s for the worker step: the script waited for the rollout (the worker's readiness
probe runs every 30 s) before reading the feed. The table is from the corrected script, which reads
the feed from the moment of the post.

## What we learned

- **One api replica means a short outage on every pod loss or rollout**: Traefik has no endpoint for
  ~4 s and answers 503. With two replicas the `preStop` wait (5 s) lets the Ingress drop the old pod
  before it stops, and nothing fails. For the demo cluster: `api.replicas: 2`, plus a
  PodDisruptionBudget (S5-07).
- **Losing the worker loses nothing**: tasks wait in the broker; the delay is the time a new pod
  takes to start (2 to 3 s here).
- **Redis is the single point of failure** (sessions, feeds, broker), but it restarts in about 2 s and
  the append-only file keeps the sessions. A handful of 503s is the cost; worth an alert on
  `/health/ready` (S5-03).
- For S5-06: run the same steps under k6 load with the burn-rate alerts on, and show the error budget
  move on the dashboard.
