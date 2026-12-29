#!/usr/bin/env bash
# Smoke test of the Helm release (S4-06), through the Ingress only (what the browser sees).
# Usage: bash scripts/k8s-smoke-test.sh http://localhost:8180 [namespace] [release]   (defaults: horizon, horizon)
# Checks the routes (/ to web, /api stripped to the api, /ws to the api), then one user journey:
# two people connect, one posts, the worker's fan-out puts the post in the other's feed.
set -uo pipefail

BASE_URL="${1:?usage: k8s-smoke-test.sh <ingress url> [namespace] [release]}"
NAMESPACE="${2:-horizon}"
RELEASE="${3:-horizon}"
body="$(mktemp)"
headers="$(mktemp)"
trap 'rm -f "$body" "$headers"' EXIT
fails=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

# name expected_status path [contains] [curl args...]
check() {
  local name=$1 expected=$2 path=$3 contains=${4:-}
  shift 4 2>/dev/null || shift $#
  local status
  status=$(curl -s -o "$body" -D "$headers" -w '%{http_code}' "$@" "$BASE_URL$path")
  if [[ "$status" != "$expected" ]]; then fail "$name: $path -> $status (expected $expected)"; return 1; fi
  if [[ -n "$contains" ]] && ! grep -q -- "$contains" "$body"; then fail "$name: no '$contains' in the answer"; return 1; fi
  ok "$name"
}
json() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))$1)" "$body"; }

echo "Smoke test of the release in '$NAMESPACE' through $BASE_URL"
if command -v kubectl >/dev/null; then
  for deploy in api worker web; do
    if kubectl -n "$NAMESPACE" rollout status "deployment/$RELEASE-$deploy" --timeout=120s >/dev/null 2>&1; then
      ok "deployment $deploy rolled out"
    else
      fail "deployment $deploy not ready (kubectl -n $NAMESPACE describe deployment $RELEASE-$deploy)"
    fi
  done
fi

check "web serves the landing page"   200 /                 'Meet your campus'
check "web serves the sign-in page"   200 /login            'Sign in'
check "api liveness through /api"     200 /api/health       '"ok"'
check "api readiness (MongoDB+Redis)" 200 /api/health/ready '"redis":"ok"'
check "prefix stripped (no /api/api)" 404 /api/api/health   ''

run="smoke$(date +%s)"
password='smoke-password-123'
register() { # first name -> prints the access token
  local email="$1.$run@example.com"
  curl -s -o /dev/null "$BASE_URL/api/auth/register" -H 'Content-Type: application/json' \
    -d "{\"userType\":\"student\",\"firstName\":\"$1\",\"lastName\":\"Smoke\",\"email\":\"$email\",\"major\":\"SRE\",\"password\":\"$password\"}"
  curl -s -o "$body" -D "$headers" "$BASE_URL/api/auth/login" --data-urlencode "username=$email" --data-urlencode "password=$password"
  json "['access_token']"
}
ada="$(register ada)"
if [[ -n "$ada" ]]; then ok "register and sign in through /api"; else fail "register and sign in"; fi
if grep -qi '^set-cookie:.*path=/api/auth' "$headers"; then ok "refresh cookie on /api/auth"; else fail "refresh cookie path is not /api/auth"; fi
alan="$(register alan)"

check "who am I" 200 /api/users/me '' -H "Authorization: Bearer $ada"
ada_id="$(json "['id']")"
check "connection request" 201 /api/connections '' -H "Authorization: Bearer $alan" -H 'Content-Type: application/json' -d "{\"userId\":\"$ada_id\"}"
request_id="$(json "['id']")"
check "connection accepted" 200 "/api/connections/$request_id/accept" '' -X POST -H "Authorization: Bearer $ada"
check "post created" 201 /api/posts '' -H "Authorization: Bearer $alan" -H 'Content-Type: application/json' -d "{\"text\":\"hello from $run\"}"

# The worker writes the post into Ada's feed; allow it a few seconds.
for _ in $(seq 10); do
  curl -s -o "$body" "$BASE_URL/api/feed" -H "Authorization: Bearer $ada"
  grep -q "hello from $run" "$body" && break
  sleep 1
done
if grep -q "hello from $run" "$body"; then ok "post reached the connection's feed"; else fail "post not in the connection's feed after 10 s"; fi

# /ws through the Ingress: the handshake must switch protocols (101).
ws_key=$(head -c 16 /dev/urandom | base64)   # a fresh nonce for each handshake (RFC 6455)
status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 --http1.1 "$BASE_URL/ws" \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H "Sec-WebSocket-Key: $ws_key" -H "Sec-WebSocket-Protocol: horizon.v1, bearer.$ada")
if [[ "$status" == 101 ]]; then ok "/ws upgrades to a WebSocket"; else fail "/ws handshake -> $status (expected 101)"; fi

if ((fails)); then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
