#!/usr/bin/env bash
# S5-03: send a test fast burn and a test slow burn to the local Alertmanager and check where they go.
# Usage: bash scripts/test-alerts.sh   (the stack must be up; takes about a minute with Discord on)
# With DISCORD_WEBHOOK_URL set in .env it also waits until Discord has accepted both messages: look
# at the channel to see them. Without it, only the routing is checked. The test alerts are resolved at the end.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# NAME=value in the environment wins over the one in .env.
port() { local v="${!1:-}"; [[ -z "$v" && -f .env ]] && v="$(sed -n "s/^$1=//p" .env)"; echo "${v:-$2}"; }
AM="http://localhost:$(port ALERTMANAGER_PORT 9093)"
PROM="http://localhost:$(port PROMETHEUS_PORT 9090)"

if ! grep -qx alertmanager <<<"$(docker compose ps --services --status running 2>/dev/null)"; then
  echo "FAIL alertmanager container is not running (make up; port taken? set ALERTMANAGER_PORT in .env)"
  exit 1
fi

# A new service name on each run, so that Alertmanager treats it as a new group and notifies at once.
service="alert-test-$(date +%H%M%S)"
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fails=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

alert() { # severity slo [endsAt]; the labels Sloth sets (see README, "Alerts")
  printf '{"labels":{"alertname":"AlertTest","sloth_severity":"%s","sloth_service":"%s","sloth_slo":"%s","sloth_id":"%s-%s"},' \
    "$1" "$service" "$2" "$service" "$2"
  printf '"annotations":{"summary":"TEST, not a real incident (scripts/test-alerts.sh)."},"startsAt":"%s"%s}' \
    "$started" "${3:+,\"endsAt\":\"$3\"}"
}
send() { # [endsAt]; the fast SLO fires its page and its ticket together, as Sloth's rules do
  curl -sf -o /dev/null -X POST "$AM/api/v2/alerts" -H 'Content-Type: application/json' \
    -d "[$(alert page fast-burn "${1:-}"),$(alert ticket fast-burn "${1:-}"),$(alert ticket slow-burn "${1:-}")]"
}
found() { # severity slo receiver state(active|inhibited): is this alert there, in this state?
  local other=inhibited; [[ "$4" == inhibited ]] && other=active
  grep -q '"fingerprint"' <<<"$(curl -sfG "$AM/api/v2/alerts" --data-urlencode "filter=sloth_id=\"$service-$2\"" \
    --data-urlencode "filter=sloth_severity=\"$1\"" --data-urlencode "receiver=$3" \
    -d "$4=true" -d "$other=false")"
}
expect() { # name severity slo receiver state
  for _ in $(seq 1 10); do
    if found "$2" "$3" "$4" "$5"; then ok "$1"; return; fi
    sleep 1
  done
  fail "$1"
}
metric() { # name; sum over the Discord notifications
  curl -s "$AM/metrics" | awk -v m="$1" 'index($0, m "{") == 1 && /integration="discord"/ { s += $NF } END { print s + 0 }'
}

if grep -q '"activeAlertmanagers":\[{"url"' <<<"$(curl -s "$PROM/api/v1/alertmanagers")"; then
  ok "Prometheus sends its alerts to Alertmanager"
else
  fail "Prometheus has no active Alertmanager ($PROM/status)"
fi

sent_before="$(metric alertmanager_notifications_total)"
failed_before="$(metric alertmanager_notifications_failed_total)"
if ! send; then echo "FAIL Alertmanager refused the test alerts ($AM)"; exit 1; fi
trap 'send "$(date -u +%Y-%m-%dT%H:%M:%SZ)"' EXIT # also on Ctrl+C

expect "fast burn goes to the page route" page fast-burn page active
expect "slow burn goes to the ticket route" ticket slow-burn ticket active
expect "the page holds back the ticket of the same SLO" ticket fast-burn ticket inhibited

if grep -q discord_configs <<<"$(curl -s "$AM/api/v2/status")"; then
  echo "     waiting for Discord: the page after 10 s, the ticket after 1 min ..."
  sent=0 failed=0
  for _ in $(seq 1 45); do
    failed=$(($(metric alertmanager_notifications_failed_total) - failed_before))
    sent=$(($(metric alertmanager_notifications_total) - sent_before - failed))
    ((sent >= 2 || failed > 0)) && break
    sleep 2
  done
  if ((sent >= 2 && failed == 0)); then
    ok "Discord accepted both messages: look for $service in the channel"
    echo "     the resolved messages follow: the page within about 1 min, the ticket within about 5 min"
  else
    fail "Discord: $sent message(s) accepted, $failed refused (docker compose logs alertmanager)"
  fi
else
  echo "skip Discord delivery (DISCORD_WEBHOOK_URL is empty in .env): the alerts are only on $AM"
fi

if ((fails > 0)); then echo "$fails alert test(s) failed"; exit 1; fi
echo "All alert tests passed"
