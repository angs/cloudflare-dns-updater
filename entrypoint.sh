#!/bin/sh
set -eu

: "${CRON_SCHEDULE:=*/5 * * * *}"

printf '%s /usr/local/bin/cloudflare.sh >> /proc/1/fd/1 2>> /proc/1/fd/2\n' "$CRON_SCHEDULE" > /etc/crontabs/root

/usr/local/bin/cloudflare.sh || true
exec crond -f -l 8
