# SLO drafts (S2-10)

One [Sloth](https://sloth.dev) spec per user journey. Sprint 2 fixes the journeys, the SLIs and
first targets; Sprint 5 refines the targets, turns on the alerts and generates the Prometheus rules
for the demo cluster.

| Journey | File | Availability (non-5xx) | Latency | Data today |
| --- | --- | --- | --- | --- |
| Sign-in (password, refresh, Google) | `sign-in.yml` | 99.5 % | 95 % < 500 ms | yes |
| Posting | `posting.yml` | 99.5 % | 95 % < 1 s | from S3 (`POST /posts`) |
| Feed | `feed.yml` | 99.5 % | 95 % < 500 ms | from S3 (`GET /feed`) |

Window: 30 days. The SLIs read the api's `http_requests_total` and `http_request_duration_seconds`
(prometheus-fastapi-instrumentator, labels `handler`, `method`, `status`). Only 5xx counts against
availability: a refused login (401) is a correct answer. The feed file also holds the
headline SLO `feed-freshness` (99 %): "a post reaches a connection's feed in under 2 s". Its SLI is the
api's histogram `feed_delivery_seconds` (S3-05: post saved to the push on `/ws`, one observation per
open socket, `le="2.0"` is the threshold), so it counts connected, online readers only.

Check the specs, and see the rules Sloth would generate:

```bash
docker run --rm -v "$PWD/slo:/slo:ro" ghcr.io/slok/sloth:latest validate -i /slo
docker run --rm -v "$PWD/slo:/slo:ro" ghcr.io/slok/sloth:latest generate -i /slo/sign-in.yml
```

Check the generated rules with promtool (the Prometheus image has it):

```bash
docker run --rm -v "$PWD/slo:/slo:ro" ghcr.io/slok/sloth:latest generate -i /slo/feed.yml > /tmp/feed-rules.yml
docker run --rm -v /tmp:/r:ro --entrypoint promtool prom/prometheus:v3.17.0 check rules /r/feed-rules.yml
```

Result on 2026-12-23 (Sloth `latest`, Prometheus v3.17.0): `validate` succeeds on the 3 specs; the rules generated
from `sign-in.yml` (30 rules), `posting.yml` (30) and `feed.yml` (45, including `feed-freshness`) pass
`promtool check rules`.

Try an SLI on the local stack (`make up`, then http://localhost:9090), for example:

```promql
sum(rate(http_requests_total{job="api",handler=~"/auth/login|/auth/refresh|/auth/google/callback",status=~"5.."}[5m]))
/
sum(rate(http_requests_total{job="api",handler=~"/auth/login|/auth/refresh|/auth/google/callback"}[5m]))
```

Open questions for Sprint 5: the latency thresholds once we have real traffic from the load test,
and whether the 99.5 % availability target leaves enough error budget for the failure drill.
