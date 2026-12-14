# Runbook: Redis is down

Redis holds the **sessions**: refresh tokens, sign-outs and the session checks behind every protected
route. Without Redis no token can be issued, rotated or checked. The api **fails closed**: it
answers `503` with `Retry-After: 5`, never a 500, and never lets an unchecked token through.

Scope: the local Compose stack (`make up`). The same steps apply to the demo cluster in Sprint 5,
with `kubectl` instead of `docker compose`.

## 1. Recognise it (under a minute)

| Where | What you see |
| --- | --- |
| `curl -s localhost:8080/api/health/ready` | `503` `{"status":"unavailable","checks":{"mongodb":"ok","redis":"down"}}` |
| `docker compose ps` | `redis` stopped, restarting or `unhealthy`; `api` turns `unhealthy` (its healthcheck reads `/health/ready`) |
| Grafana, "Horizon: API overview and SLOs" | "5xx per second" rises on `/auth/login` and `/auth/refresh`; availability and "Error budget left, sign-in" drop; the gateway panel shows `503` |
| Web app | Sign-in says "Sign-in failed. Please try again."; a signed-in page shows "Horizon is not available right now." with Try again and stays signed in (horizon-web #49; before it, a reload could go to `/login`) |
| `docker compose logs api` | `Redis unavailable on POST /auth/login: ConnectionError(...)` (WARNING, one line per refused request) |

**Not this runbook:**
- `redis: ok` but `mongodb: down` is a MongoDB outage.
- 500s (not 503s) with a Redis error in the log are a bug in our code (WRONGTYPE, a script error), not an outage.

## 2. Check (2 minutes)

```bash
docker compose ps redis                       # running? healthy?
docker compose logs --tail 50 redis           # crash, OOM, "Bad file format reading the append only file"?
docker compose exec redis redis-cli ping      # PONG = Redis is fine, look at the network or the api instead
docker compose exec redis redis-cli info persistence | grep -E 'aof_enabled|loading|aof_last_write_status'
docker system df -v | grep redis-data         # disk full stops AOF writes
```

## 3. Recover

1. **Stopped or crashed:** `docker compose start redis`. It replays its append-only file from the
   `redis-data` volume, so sessions survive and nobody is signed out. It is `healthy` within about
   5 to 10 s.
2. **Loading** (`loading:1`): wait. A large AOF takes a few seconds; the api answers 503 meanwhile
   (BusyLoadingError is retried like an outage).
3. **Corrupt AOF** (the log says so): stop Redis, copy the volume to the host, then repair:
   ```bash
   docker compose stop redis
   docker run --rm -v horizon_redis-data:/data:ro -v "$PWD":/backup alpine \
     tar czf "/backup/redis-data-$(date +%F-%H%M).tgz" -C /data .
   docker compose run --rm redis redis-check-aof /data/appendonlydir/appendonly.aof.manifest
   docker compose run --rm redis redis-check-aof --fix /data/appendonlydir/appendonly.aof.manifest
   docker compose start redis
   ```
   The first `redis-check-aof` only reports; `--fix` cuts the file at the last valid command.
   Anything after that point is lost, so the sessions written last may have to sign in again.
4. **Out of memory or disk full:** free space or raise the limit, then restart Redis. The api
   treats OOM and read-only errors as outages (503), so nothing is half-written.

**The api needs no restart:** its Redis client reconnects on the next request.

## 4. Do not

- **Don't restart the api to "fix" it.** It doesn't help: the api reconnects by itself. A
  `docker compose up` also waits until Redis is healthy (`depends_on`), so it looks hung.
- **Don't run `make clean` or `docker compose down -v`.** They delete `redis-data`: every session
  is lost and every user is signed out.
- **Don't `FLUSHALL` and don't delete keys** to "unstick" Redis.
- **Don't make the api fail open** (skip the session check while Redis is down). A signed-out
  token would work again. The 503 is the intended behaviour.

## 5. Confirm recovery

```bash
curl -s -o /dev/null -w '%{http_code}\n' localhost:8080/api/health/ready   # 200
docker compose ps api                                                       # healthy again
```

- On the dashboard, "5xx per second" is back to 0 within a minute, and sign-ins by result show
  `success` again.
- Sign in once in the web app.

**Then write it down:**
- the start and end time;
- what broke;
- the error budget used ("Error budget left, sign-in" over the outage range);
- anything this runbook missed.

For a real outage (not a drill), add a post-mortem in `postmortems/`; the format is in
[the drill's post-mortem](../postmortems/2026-12-16-redis-drill.md).

## Practise it

`bash scripts/demo-failure.sh redis 60` (from #19) stops Redis for 60 s, prints `/health/ready`
every 10 s, then starts it again. Run `bash scripts/demo-traffic.sh 300` in another terminal first,
so the graphs move.
