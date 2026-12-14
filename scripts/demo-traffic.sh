#!/usr/bin/env bash
# Steady traffic for the Grafana demo, through the gateway (what the browser sees).
# Usage: bash scripts/demo-traffic.sh [seconds]   (default 120; BASE_URL overrides the gateway)
# It creates a demo account in the LOCAL database (once; demo.traffic@horizon-tech.tn), then loops:
# sign in, call a protected route with the token (200), and now and then a wrong password (401, a
# correct answer, not an error). While Redis is down the sign-in and the protected route answer 503:
# that is what the availability and "5xx" panels show during the failure drill.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

if [[ -z "${GATEWAY_PORT:-}" && -f .env ]]; then
  GATEWAY_PORT="$(sed -n 's/^GATEWAY_PORT=//p' .env)"
fi
BASE_URL="${BASE_URL:-http://localhost:${GATEWAY_PORT:-8080}}"
EMAIL='demo.traffic%40horizon-tech.tn'
PASSWORD='demo-password-123'
end=$((SECONDS + ${1:-120}))

# 201 the first time, 409 afterwards: both are fine.
curl -s -o /dev/null -X POST "$BASE_URL/api/auth/register" -H 'Content-Type: application/json' \
  -d '{"userType":"student","firstName":"Demo","lastName":"Traffic","email":"demo.traffic@horizon-tech.tn","major":"DevOps","password":"'"$PASSWORD"'"}'

echo "Sending traffic to $BASE_URL for ${1:-120} s (Ctrl+C to stop)"
n=0
while ((SECONDS < end)); do
  token="$(curl -s -X POST "$BASE_URL/api/auth/login" -H 'Content-Type: application/x-www-form-urlencoded' \
    --data "username=$EMAIL&password=$PASSWORD" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
  if [[ -n "$token" ]]; then
    curl -s -o /dev/null -H "Authorization: Bearer $token" "$BASE_URL/api/auth/me"
  fi
  if ((n % 4 == 0)); then
    curl -s -o /dev/null -X POST "$BASE_URL/api/auth/login" -H 'Content-Type: application/x-www-form-urlencoded' \
      --data "username=$EMAIL&password=wrong-password"
  fi
  n=$((n + 1))
  sleep 0.3
done
echo "done"
