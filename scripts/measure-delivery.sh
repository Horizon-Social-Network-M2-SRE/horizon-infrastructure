#!/usr/bin/env bash
# S3-06: measure the post-to-feed delivery time on the local Compose stack.
#   bash scripts/measure-delivery.sh [readers] [posts]     (defaults: 20 readers, 30 posts)
# Starts the stack from the local checkouts (worker in celery mode, rate limits lifted by
# compose/measure.yml), runs scripts/measure_delivery.py, then reads the p95 of
# feed_delivery_seconds in Prometheus. When it ends, also on a failure, the api is recreated without
# that override, so the rate limits are back (this resets the api's own metric counters).
# Needs: docker, python 3.11+ with `pip install websockets`, curl.
# Each run leaves READERS + 1 test users in the database (see measure_delivery.py).
set -euo pipefail
cd "$(dirname "$0")/.."

READERS="${1:-20}"
POSTS="${2:-30}"
FILES=(-f docker-compose.yml -f docker-compose.build.yml -f compose/measure.yml)

bash scripts/stack.sh env

restore_api() {
  echo "putting the api back with the default rate limits..."
  docker compose -f docker-compose.yml -f docker-compose.build.yml up -d --wait api ||
    echo "WARNING: the rate limits may still be lifted; run: bash scripts/stack.sh up-local" >&2
}
trap restore_api EXIT

docker compose "${FILES[@]}" up -d --build --wait

# NAME=value in the environment wins over the one in .env (GATEWAY_PORT=18080 bash scripts/...).
port() { local v="${!1:-}"; [[ -z "$v" ]] && v="$(sed -n "s/^$1=//p" .env 2>/dev/null || true)"; echo "${v:-$2}"; }
GATEWAY="http://127.0.0.1:$(port GATEWAY_PORT 8080)"
PROM="http://localhost:$(port PROMETHEUS_PORT 9090)"

python scripts/measure_delivery.py --base "$GATEWAY" --readers "$READERS" --posts "$POSTS"

echo "waiting for Prometheus to scrape the api (15 s interval)..."
sleep 20
query() { curl -sG "$PROM/api/v1/query" --data-urlencode "query=$1" | python -c \
  'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "no data")'; }
echo "feed_delivery_seconds, server side (post saved -> pushed on the socket):"
echo "  count      $(query 'sum(feed_delivery_seconds_count)')"
echo "  p95 (s)    $(query 'histogram_quantile(0.95, sum by (le) (feed_delivery_seconds_bucket))')"
echo "  within 2 s $(query 'sum(feed_delivery_seconds_bucket{le="2.0"}) / sum(feed_delivery_seconds_count)')"
