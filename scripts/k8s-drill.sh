#!/usr/bin/env bash
# Failure drill on Kubernetes (S4-11): steady load through the Ingress, then one pod killed at a time
# (api, worker, Redis), each time: how long until it is back, and what the users saw meanwhile.
# Usage: bash scripts/k8s-drill.sh <ingress url> [namespace]     Steps and results: runbooks/k8s-failure-drill.md
# Needs kubectl on the cluster of the Helm release (S4-06). Run it on a test cluster, not the demo one
# during a demo.
set -uo pipefail

BASE_URL="${1:?usage: k8s-drill.sh <ingress url> [namespace]}"
NS="${2:-horizon}"
LOG="$(mktemp)"   # one line per request: <epoch ms> <route> <status>
PIDS=()
cleanup() { for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null; done; rm -f "$LOG"; }
trap cleanup EXIT

now_ms() { date +%s%3N; }
json() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }

# One user for the whole drill: a single sign-in, as the login rate limit is 10 a minute per address.
email="drill.$(date +%s)@example.com"
password='drill-password-123'
curl -s -o /dev/null "$BASE_URL/api/auth/register" -H 'Content-Type: application/json' \
  -d "{\"userType\":\"student\",\"firstName\":\"Drill\",\"lastName\":\"Load\",\"email\":\"$email\",\"major\":\"SRE\",\"password\":\"$password\"}"
token="$(curl -s "$BASE_URL/api/auth/login" --data-urlencode "username=$email" --data-urlencode "password=$password" | json "['access_token']")"
[[ -n "$token" ]] || { echo "FAIL could not sign in through $BASE_URL"; exit 1; }
auth=(-H "Authorization: Bearer $token")

hit() { # route method [curl args]
  local route=$1; shift
  local status
  status=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$@")
  echo "$(now_ms) $route $status" >>"$LOG"
}
load() { # ~4 requests a second: readiness, the feed, and a post every 4 s (posting limit: 20 a minute)
  local n=0
  while true; do
    hit ready "$BASE_URL/api/health/ready"
    hit feed "$BASE_URL/api/feed?limit=5" "${auth[@]}"
    hit page "$BASE_URL/login"
    if ((n % 16 == 0)); then
      hit post "$BASE_URL/api/posts" "${auth[@]}" -H 'Content-Type: application/json' -d "{\"text\":\"drill load $n\"}"
    fi
    n=$((n + 1))
    sleep 0.25
  done
}

# failed requests (status 000 or 5xx) per route between two times
failures() {
  awk -v a="$1" -v b="$2" '$1>=a && $1<=b { t[$2]++; if ($3=="000" || $3>=500) { f[$2]++; c[$3]++ } }
    END { for (r in t) printf "%s %d/%d  ", r, f[r]+0, t[r]; printf "| codes:"; for (k in c) printf " %s x%d", k, c[k]; print "" }' "$LOG"
}

echo "Drill on '$NS' through $BASE_URL (user $email)"
load & PIDS+=($!)
sleep 20
echo "baseline (20 s): $(failures 0 "$(now_ms)")"

kill_and_wait() { # label kind name ready-check
  local label=$1 kind=$2 name=$3 pod start end
  pod="$(kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$name" -o jsonpath='{.items[0].metadata.name}')"
  echo
  echo "== $label: deleting pod $pod"
  start=$(now_ms)
  kubectl -n "$NS" delete pod "$pod" --wait=false >/dev/null
  sleep 2
  kubectl -n "$NS" rollout status "$kind/horizon-$name" --timeout=300s >/dev/null
  # Back = Kubernetes says ready and the users get answers again.
  until [[ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$BASE_URL/api/health/ready")" == 200 ]]; do sleep 1; done
  end=$(now_ms)
  echo "   back after $(((end - start) / 1000)) s"
  sleep 15
  echo "   failed/total requests from the kill to 15 s after recovery: $(failures "$start" "$(now_ms)")"
}

kill_and_wait "api pod" deployment api

# The worker: a post made while no worker runs waits in the broker (Redis) and reaches the feed
# once a new worker starts.
pod="$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=worker -o jsonpath='{.items[0].metadata.name}')"
echo
echo "== worker: deleting pod $pod, posting while it is gone"
start=$(now_ms)
kubectl -n "$NS" delete pod "$pod" --wait=true >/dev/null
marker="posted while the worker was down $(date +%s)"
curl -s -o /dev/null -w "   post -> %{http_code}\n" "$BASE_URL/api/posts" "${auth[@]}" -H 'Content-Type: application/json' -d "{\"text\":\"$marker\"}"
# Poll the feed from now on: the delay users see, not the time the rollout takes to report.
found=""
for _ in $(seq 120); do
  if curl -s "$BASE_URL/api/feed?limit=20" "${auth[@]}" | grep -q "$marker"; then found=$(now_ms); break; fi
  sleep 1
done
kubectl -n "$NS" rollout status deployment/horizon-worker --timeout=300s >/dev/null
if [[ -n "$found" ]]; then
  echo "   the post reached the feed $(((found - start) / 1000)) s after the kill"
else
  echo "   FAIL the post did not reach the feed within 120 s"
fi
echo "   failed/total requests meanwhile: $(failures "$start" "$(now_ms)")"

kill_and_wait "Redis pod" statefulset redis
echo
echo "== after the drill: the same user still signed in?"
curl -s -o /dev/null -w "   GET /api/users/me -> %{http_code}\n" "$BASE_URL/api/users/me" "${auth[@]}"
