#!/usr/bin/env bash
# No dropped requests on a rollout (S4-10): restarts api, worker and web, one at a time, under steady
# traffic through the Ingress. Fails if one request fails or one post misses the feed.
# Usage: bash scripts/k8s-rollout-check.sh http://localhost:8180 [namespace]
set -euo pipefail

BASE_URL="${1:?usage: k8s-rollout-check.sh <ingress url> [namespace]}"
NAMESPACE="${2:-horizon}"
work="$(mktemp -d)"
trap 'touch "$work/stop"; wait; rm -rf "$work"' EXIT

run="rollout$(date +%s)"
email="$run@example.com"
password='rollout-password-123'
curl -fsS -o /dev/null "$BASE_URL/api/auth/register" -H 'Content-Type: application/json' \
  -d "{\"userType\":\"student\",\"firstName\":\"Rollout\",\"lastName\":\"Check\",\"email\":\"$email\",\"major\":\"SRE\",\"password\":\"$password\"}"
token="$(curl -fsS "$BASE_URL/api/auth/login" --data-urlencode "username=$email" --data-urlencode "password=$password" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')"

# name pause curl-args...: one request after the other until the stop file, a "<time> <status>" line each.
traffic() {
  local name=$1 pause=$2 status
  shift 2
  until [[ -e "$work/stop" ]]; do
    status="$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "$@")" || true
    echo "$(date +%T) $status" >> "$work/$name"
    sleep "$pause"
  done
}
posts() {
  local n=0 status
  until [[ -e "$work/stop" ]]; do
    n=$((n + 1))
    status="$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "$BASE_URL/api/posts" -H "Authorization: Bearer $token" \
      -H 'Content-Type: application/json' -d "{\"text\":\"$run-$n-end\"}")" || true
    echo "$(date +%T) $status" >> "$work/posts"
    if [[ "$status" == 201 ]]; then echo "$run-$n-end" >> "$work/created"; fi
    sleep 5
  done
}
traffic feed 0.1 "$BASE_URL/api/feed" -H "Authorization: Bearer $token" &
traffic ready 0.1 "$BASE_URL/api/health/ready" &
traffic web 0.1 "$BASE_URL/login" &
posts &

sleep 2
for app in api worker web; do
  start=$SECONDS
  kubectl -n "$NAMESPACE" rollout restart "deployment/horizon-$app" >/dev/null
  kubectl -n "$NAMESPACE" rollout status "deployment/horizon-$app" --timeout=180s >/dev/null
  # "Rolled out" does not wait for the old pod: it is still stopping, and that is what is tested.
  for _ in $(seq 60); do
    [[ "$(kubectl -n "$NAMESPACE" get pods -l "app.kubernetes.io/name=$app" --no-headers | wc -l)" == 1 ]] && break
    sleep 1
  done
  echo "rolled $app in $((SECONDS - start)) s"
done
sleep 2
touch "$work/stop"
wait

fails=0
for name in feed ready web posts; do
  bad="$(grep -vcE ' (200|201)$' "$work/$name" || true)"
  echo "$name: $(wc -l < "$work/$name") requests, $bad failed"
  if ((bad)); then grep -vE ' (200|201)$' "$work/$name" | head -20; fails=1; fi
done

missing=0
for _ in $(seq 15); do
  curl -s -o "$work/feed.json" "$BASE_URL/api/feed?limit=50" -H "Authorization: Bearer $token" || true
  missing=0
  while read -r text; do grep -q -- "$text" "$work/feed.json" || missing=$((missing + 1)); done < "$work/created"
  ((missing)) || break
  sleep 1
done
echo "posts in the feed: $(($(wc -l < "$work/created") - missing)) of $(wc -l < "$work/created")"
if ((missing)); then fails=1; fi

if ((fails)); then echo "FAIL the rollout dropped requests or posts"; exit 1; fi
echo "ok   no request and no post lost"
