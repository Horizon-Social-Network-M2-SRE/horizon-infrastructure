#!/usr/bin/env bash
# Smoke tests for the local stack, through the gateway only (what the browser sees).
# Usage: bash scripts/smoke-test.sh   (BASE_URL overrides http://localhost:$GATEWAY_PORT)
set -uo pipefail

# Without BASE_URL we test this stack's gateway: refuse to run if it is not up, otherwise
# whatever else listens on the port (e.g. a local Jenkins on 8080) answers instead.
if [[ -z "${BASE_URL:-}" ]] \
  && ! docker compose ps --services --status running 2>/dev/null | grep -qx gateway; then
  echo "FAIL gateway container is not running (port taken? see 'docker compose ps -a' and GATEWAY_PORT in .env)"
  exit 1
fi

if [[ -z "${GATEWAY_PORT:-}" && -f .env ]]; then
  GATEWAY_PORT="$(sed -n 's/^GATEWAY_PORT=//p' .env)"
fi
BASE_URL="${BASE_URL:-http://localhost:${GATEWAY_PORT:-8080}}"
body="$(mktemp)"
trap 'rm -f "$body"' EXIT
fails=0

check() { # name expected_status method path [contains]; returns 1 on failure
  local name=$1 expected=$2 method=$3 path=$4 contains=${5:-}
  local status
  status=$(curl -s -o "$body" -w '%{http_code}' -X "$method" "$BASE_URL$path" \
    -H 'Content-Type: application/x-www-form-urlencoded' \
    ${SMOKE_DATA:+--data "$SMOKE_DATA"})
  if [[ "$status" != "$expected" ]]; then
    echo "FAIL $name: $method $path -> $status (expected $expected)"; fails=$((fails + 1)); return 1
  fi
  if [[ -n "$contains" ]] && ! grep -q -- "$contains" "$body"; then
    echo "FAIL $name: response does not contain '$contains'"; fails=$((fails + 1)); return 1
  fi
  echo "ok   $name"
}

echo "Smoke tests against $BASE_URL"
api_up=true
check "api liveness through /api"       200 GET  /api/health '"ok"' || api_up=false
check "api readiness (MongoDB + Redis)"  200 GET  /api/health/ready '"mongodb":"ok"'
# A 404 only proves the prefix is stripped if the api itself is behind /api.
if $api_up; then
  check "prefix stripped (no /api/api)"  404 GET  /api/api/health
else
  echo "FAIL prefix stripped (no /api/api): not checked, /api/health did not answer from the api"
  fails=$((fails + 1))
fi
check "metrics exposed"                  200 GET  /api/metrics 'python_info'
check "protected route needs a token"    401 GET  /api/auth/me
SMOKE_DATA='username=nobody%40horizon.test&password=wrong-password' \
check "login rejects unknown user"       401 POST /api/auth/login

if docker compose ps --services --status running 2>/dev/null | grep -qx web; then
  check "web serves the landing page"    200 GET  / 'Meet your campus'
  check "web serves the sign-in page"    200 GET  /login 'Sign in'
  check "web serves the register page"   200 GET  /register 'Create account'
else
  echo "skip web served on / (web profile not running; S1-10)"
fi

# S3-02: the fan-out worker is up and consuming (its healthcheck pings it through the broker).
if [[ "$(docker inspect -f '{{.State.Health.Status}}' "$(docker compose ps -q worker 2>/dev/null)" 2>/dev/null)" == healthy ]]; then
  echo "ok   fan-out worker healthy"
else
  echo "FAIL fan-out worker is not healthy (docker compose logs worker)"; fails=$((fails + 1))
fi

# S2-09: Prometheus scrapes the api and the worker. Its first scrape can take one interval (15 s) after start.
if grep -qx prometheus <<<"$(docker compose ps --services --status running 2>/dev/null)"; then
  if [[ -z "${PROMETHEUS_PORT:-}" && -f .env ]]; then
    PROMETHEUS_PORT="$(sed -n 's/^PROMETHEUS_PORT=//p' .env)"
  fi
  PROMETHEUS_URL="${PROMETHEUS_URL:-http://localhost:${PROMETHEUS_PORT:-9090}}"
  target_up() { # job; S2-09 api, S3-02 worker
    local job=$1 target=""
    for _ in $(seq 1 30); do
      target="$(curl -s "$PROMETHEUS_URL/api/v1/targets?scrapePool=$job&state=active")"
      grep -q '"health":"up"' <<<"$target" && break
      sleep 1
    done
    if grep -q '"health":"up"' <<<"$target"; then
      echo "ok   prometheus scrapes the $job (target up)"
    else
      echo "FAIL prometheus scrapes the $job: target not up after 30 s ($PROMETHEUS_URL/targets)"
      fails=$((fails + 1))
    fi
  }
  target_up api
  target_up worker
else
  echo "FAIL prometheus container is not running"; fails=$((fails + 1))
fi

if (( fails > 0 )); then
  echo "$fails smoke test(s) failed"; exit 1
fi
echo "All smoke tests passed"
