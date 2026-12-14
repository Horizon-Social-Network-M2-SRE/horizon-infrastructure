# Post-mortem (draft): Redis outage drill, Sprint 2 demo

| | |
| --- | --- |
| Date | 2026-12-16 (Sprint 2 demo) |
| Type | **Planned drill**, not a real incident |
| Expected duration | Redis down 60 s; sign-in back to normal about 10 s later |
| Expected severity | Sign-in unavailable (all users), no data lost |
| Runbook | [runbooks/redis-down.md](../runbooks/redis-down.md) |
| Status | **Draft, pre-written from the tested scenario of #19.** The drill has not happened yet: everything below is what we expect, in the future tense. After the demo, replace the relative times (T+) with the real clock times, add the screenshots and rewrite it in the past tense (action item 7). |

Blameless: this describes what the system and the team do, not who does it.

## Before the drill

- Run the stack with a **web build that includes horizon-web #49**. Without it, reloading a signed-in
  page while Redis is down can send the user to `/login`, although Redis keeps the sessions.
- Start `bash scripts/demo-traffic.sh 300` in a second terminal so the graphs move.

## Summary

We will stop Redis on purpose for 60 s while `scripts/demo-traffic.sh` sends steady sign-in traffic
through the gateway. We expect sign-in and every session check to answer `503` with `Retry-After: 5`,
nothing to answer 500, and no unchecked token to be accepted. The outage should show on
`/health/ready` and on the Grafana dashboard within seconds. When Redis starts again it reloads its
append-only file, so nobody should be signed out, and the api should recover without a restart.

## Expected impact

- **Users:** for about 70 s nobody can sign in or refresh a session. The sign-in page shows
  "Sign-in failed. Please try again."; a signed-in page shows "Horizon is not available right now."
  with Try again and stays signed in (web #49).
- **Data:** none lost. Sessions are persisted (AOF on the `redis-data` volume).
- **Not affected:** MongoDB, the web app itself, the gateway, Prometheus and Grafana. Pages that
  need no session check keep working.

## Expected timeline (relative to the stop)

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

- **What we expect to work:** three independent signals within 15 s:
  - `/health/ready`, which names the failed dependency;
  - the dashboard's 5xx and availability panels;
  - the api's WARNING logs, one per refused request.
- **What is missing:** no alert. Someone has to watch the dashboard. On a real night, nobody would
  know until a user complained.

## Response and recovery

- Recovery is starting Redis, nothing else, as the runbook says.
- The api's client reconnects on the next request, so restarting the api is not needed. Doing it
  would add risk for no gain.
- The fail-closed design should hold: a session that can't be checked is refused (503), never trusted.

## Error budget (sign-in SLO, 99.5 % non-5xx)

- **Over the SLO's 30-day window:** 60 s of fully failed sign-ins is 60 / 2,592,000 of the month.
  That is about 0.002 % of requests (at constant traffic), or **about 0.5 % of the monthly error
  budget**. The budget allows roughly 3.6 hours of full outage per 30 days.
- **On the demo dashboard** (time range "last 15 minutes"): 60 s down out of 900 s is about 6.7 %
  errors, 13 times the 0.5 % allowed, so "Error budget left, sign-in" will show **0**. That is
  expected: the panel measures over the selected range, not 30 days. On the slide we call it
  "budget used during this demo".

## What we expect to go well

- 503 with `Retry-After`, never 500. Our availability SLI counts the outage, and a client knows it
  may retry.
- Sessions survive the restart: the AOF works, and with web #49 the UI keeps them too (tested by
  Nesrine on the local stack, see #21).
- No human step is needed beyond starting Redis.
- The readiness check names the broken dependency.

## Known weak points

- **No alert:** detection depends on watching the dashboard.
- **The api is marked `unhealthy` for a dependency outage.** In Compose nothing acts on it. In
  Kubernetes, the same check as a **liveness** probe would restart healthy pods in a loop. Only the
  readiness probe should read `/health/ready`; liveness should read `/health`.
- **The sign-in error is generic:** "Sign-in failed" doesn't say it is temporary, though the api
  sends `Retry-After`.
- **Redis is a single point of failure for sign-in.** There is no replica.
- Fixed before the drill: interrupting `demo-failure.sh` (Ctrl+C) could leave Redis down; it now
  has a `trap` that always starts the service again (#19).

## Action items

| # | Action | Owner | When |
| --- | --- | --- | --- |
| 1 | `trap` in `scripts/demo-failure.sh` so Redis always restarts | Kais | **Done** (#19) |
| 2 | Replay the drill once the Celery worker (#18) is merged: it also depends on Redis | team | after #18 |
| 3 | Error-budget burn alert for sign-in (Sloth, from `slo/sign-in.yml`) | to agree at the Sprint 2 retrospective | Sprint 5 |
| 4 | Kubernetes probes: readiness `/health/ready`, liveness `/health` | to agree at the retrospective | Sprint 5 (Helm) |
| 5 | Web: a signed-in page keeps the session on a 503 (horizon-web #49); the sign-in page still says "Sign-in failed" and should say it is temporary and retry after `Retry-After` | Nesrine (#49); sign-in message to agree at the retrospective | #49 before the demo; sign-in message Sprint 3 |
| 6 | Decide whether the demo cluster needs a Redis replica (Sentinel) or accepts the single instance | to agree at the retrospective | Sprint 5 |
| 7 | After the demo: real times, screenshots, past tense, and remove "draft" from the title | Mohamed Amine | 2026-12-16 |
