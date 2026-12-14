#!/usr/bin/env bash
# Failure drill for the demo: stop Redis, watch the dashboard and the readiness answer, bring it back.
# Usage: bash scripts/demo-failure.sh [redis|mongo] [seconds]   (default: redis, 60)
# Run `bash scripts/demo-traffic.sh 300` in another terminal first so the graphs move.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

service="${1:-redis}"
[[ "$service" == "mongo" ]] || service=redis
down_for="${2:-60}"

if [[ -z "${GATEWAY_PORT:-}" && -f .env ]]; then
  GATEWAY_PORT="$(sed -n 's/^GATEWAY_PORT=//p' .env)"
fi
BASE_URL="${BASE_URL:-http://localhost:${GATEWAY_PORT:-8080}}"

ready() { curl -s -w '  -> HTTP %{http_code}\n' "$BASE_URL/api/health/ready"; }

echo "1/3 before:  $(ready)"
echo "2/3 stopping $service for ${down_for} s ..."
# Whatever happens next (Ctrl+C included), the service always comes back.
trap 'docker compose start "$service" >/dev/null' EXIT
docker compose stop "$service" >/dev/null
for ((i = 0; i < down_for; i += 10)); do
  sleep 10
  echo "    +$((i + 10))s: $(ready)"
done
echo "3/3 starting $service again ..."
docker compose start "$service" >/dev/null
for _ in $(seq 1 30); do
  if curl -s -o /dev/null -f "$BASE_URL/api/health/ready"; then break; fi
  sleep 2
done
echo "after:      $(ready)"
