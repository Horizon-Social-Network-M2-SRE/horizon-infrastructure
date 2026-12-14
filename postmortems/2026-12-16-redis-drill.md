# Post-mortem: Redis outage drill, Sprint 2 demo

| | |
| --- | --- |
| Date | 2026-12-16 (Sprint 2 demo) |
| Type | **Planned drill**, not a real incident |
| Duration | Redis down 60 s; sign-in back to normal about 10 s later |
| Severity | Sign-in unavailable (all users), no data lost |
| Runbook | [runbooks/redis-down.md](../runbooks/redis-down.md) |
| Status | Written from the tested scenario of #19. The times are relative (T+); replace them with the real clock times after the demo. |

Blameless: this describes what the system and the team did, not who did it.

## Summary

We stopped Redis on purpose for 60 s while `scripts/demo-traffic.sh` sent steady sign-in traffic
through the gateway. Sign-in and every session check answered `503` with `Retry-After: 5`. Nothing
answered 500, and no unchecked token was accepted. The outage showed on `/health/ready` and on the
Grafana dashboard within seconds. When Redis started again it reloaded its append-only file, so
nobody was signed out, and the api recovered without a restart.

## Impact

- **Users:** for about 70 s nobody could sign in or refresh a session. The web app showed
  "Sign-in failed. Please try again." instead of a blank page.
- **Data:** none lost. Sessions are persisted (AOF on the `redis-data` volume).
- **Not affected:** MongoDB, the web app itself, the gateway, Prometheus and Grafana. Pages that
  need no session check went on working.

## Timeline (relative to the stop)

| Time | Event |
| --- | --- |
| T−60 s | `bash scripts/demo-traffic.sh 300` running; availability 100 %, p95 about 150 ms |
| T+0 s | `bash scripts/demo-failure.sh redis 60` stops Redis |
| T+0 to 5 s | First refused requests: `/auth/login` and `/auth/me` answer `503`; the api logs `Redis unavailable on POST /auth/login` (WARNING) |
| T+10 s | The script prints `/health/ready`: `503 {"redis":"down"}`. The api container turns `unhealthy` (its healthcheck is the readiness check) |
| T+15 s | Grafana (5 s refresh, 1 m rate): "5xx per second" rises on `/auth/login`, availability falls, gateway panel shows `503` |
| T+60 s | The script starts Redis again; it reloads its AOF |
| T+65 to 70 s | `/health/ready` is back to `200`; the api is `healthy` again without a restart; sign-ins succeed |
| T+2 min | "5xx per second" back to 0 on the dashboard (the 1 m rate window drains) |

## Detection

- **What worked:** three independent signals within 15 s:
  - `/health/ready`, which names the failed dependency;
  - the dashboard's 5xx and availability panels;
  - the api's WARNING logs, one per refused request.
- **What is missing:** no alert. Someone had to be watching the dashboard. On a real night,
  nobody would have known until a user complained.

## Response and recovery

- Recovery was starting Redis, nothing else, as the runbook says.
- The api's client reconnects on the next request, so restarting the api was not needed. Doing it
  would have added risk for no gain.
- The fail-closed design held: a session that can't be checked is refused (503), never trusted.

## Error budget (sign-in SLO, 99.5 % non-5xx)

- **Over the SLO's 30-day window:** 60 s of fully failed sign-ins is 60 / 2,592,000 of the month.
  That is about 0.002 % of requests (at constant traffic), or **about 0.5 % of the monthly error
  budget**. The budget allows roughly 3.6 hours of full outage per 30 days.
- **On the demo dashboard** (time range "last 15 minutes"): 60 s down out of 900 s is about 6.7 %
  errors, 13 times the 0.5 % allowed, so "Error budget left, sign-in" shows **0**. That is expected:
  the panel measures over the selected range, not 30 days. On the slide we call it "budget used
  during this demo".

## What went well

- 503 with `Retry-After`, never 500. Our availability SLI counts the outage, and a client knows it
  may retry.
- Sessions survived the restart: the AOF works.
- No human step was needed beyond starting Redis.
- The readiness check names the broken dependency.

## What went less well

- **No alert:** detection depended on watching the dashboard.
- **The drill script has no safety net:** interrupting `demo-failure.sh` (Ctrl+C) after the stop
  would leave Redis down. A `trap` that starts it again was suggested on #19.
- **The api is marked `unhealthy` for a dependency outage.** In Compose nothing acts on it. In
  Kubernetes, the same check as a **liveness** probe would restart healthy pods in a loop. Only the
  readiness probe should read `/health/ready`; liveness should read `/health`.
- **The sign-in error is generic:** "Sign-in failed" doesn't say it is temporary, though the api
  sends `Retry-After`.
- **Redis is a single point of failure for sign-in.** There is no replica.

## Action items

| # | Action | Owner | When |
| --- | --- | --- | --- |
| 1 | `trap` in `scripts/demo-failure.sh` so Redis always restarts | author of #19 | before the demo |
| 2 | Replay the drill once the Celery worker (#18) is merged: it also depends on Redis | team | after #18 |
| 3 | Error-budget burn alert for sign-in (Sloth, from `slo/sign-in.yml`) | to agree at the Sprint 2 retrospective | Sprint 5 |
| 4 | Kubernetes probes: readiness `/health/ready`, liveness `/health` | to agree at the retrospective | Sprint 5 (Helm) |
| 5 | Web: on a 503 at sign-in, say it is temporary and retry after `Retry-After` | to agree at the retrospective | Sprint 3 |
| 6 | Decide whether the demo cluster needs a Redis replica (Sentinel) or accepts the single instance | to agree at the retrospective | Sprint 5 |
| 7 | Update this post-mortem with the real times and screenshots after the demo | Mohamed Amine | 2026-12-16 |
