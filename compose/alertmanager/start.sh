#!/bin/sh
# Entrypoint of the alertmanager service (S5-03): the Discord webhook URL comes from .env, never from
# a committed file. Without it, Alertmanager starts with the same routes and sends nothing.
set -eu

config=/tmp/alertmanager.yml
if [ -n "${DISCORD_WEBHOOK_URL:-}" ]; then
  (umask 077 && printf '%s' "$DISCORD_WEBHOOK_URL" > /tmp/discord_webhook_url)
  cp /etc/alertmanager/alertmanager.yml "$config"
  echo "Discord notifications: on"
else
  sed '/# discord:begin/,/# discord:end/d' /etc/alertmanager/alertmanager.yml > "$config"
  echo "Discord notifications: off (DISCORD_WEBHOOK_URL is empty). Alerts are only shown in the UI."
fi
unset DISCORD_WEBHOOK_URL

exec /bin/alertmanager --config.file="$config" --storage.path=/alertmanager \
  --cluster.listen-address= "$@"
