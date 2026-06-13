# Cloudflare DNS updater

Minimal Alpine container that checks the public IPv4 address every five minutes and updates Cloudflare `A` records when it changes.

On first run it discovers matching records through the Cloudflare API and stores only runtime state in `/data/state.json`. Later unchanged runs only call the public IP endpoint; Cloudflare is called again when the IP changes or when the state volume is empty/reset.

## Configure

```sh
cp .env.example .env
$EDITOR .env
```

The API token needs `Zone:DNS:Read` and `Zone:DNS:Edit` for the target zone. Use `CF_ZONE_ID` when possible. `CF_ZONE_NAME` also works if the token can read zones.

Leave `CF_RECORD_NAMES` empty to update every `A` record in the zone, or set a comma-separated list of fully qualified record names.

Optional DNS update settings:

- `CF_TTL`: override the DNS record TTL when updating records. Use `1` for Cloudflare automatic TTL, or a Cloudflare-supported TTL value in seconds. Leave empty to preserve each discovered record's existing TTL.
- `CF_PROXIED`: override whether updated records are proxied through Cloudflare. Set to `true` or `false`. Leave empty to preserve each discovered record's existing proxied setting.

## Run

```sh
docker compose up -d --build
```

Logs go to Docker stdout/stderr. The Compose file configures Docker log rotation with `max-size: 1m` and `max-file: 10`.

To force record discovery again, remove the state volume or delete `/data/state.json` in the container.

## Run Without Docker

On Debian, install `curl`, `jq`, and `ca-certificates`, place the script somewhere like `/usr/local/bin/cloudflare.sh`, and keep the environment file outside the project directory, for example `/etc/cloudflare-dns-updater/cloudflare.env`. Set `STATE_FILE=/var/lib/cloudflare-dns-updater/state.json` in that env file, create `/var/lib/cloudflare-dns-updater` and `/var/log/cloudflare`, then either source the env file from cron or uncomment the POSIX `.` snippet near the top of `cloudflare.sh`.

Example `/etc/cron.d/cloudflare-dns-updater`:

```cron
*/5 * * * * root set -a; . /etc/cloudflare-dns-updater/cloudflare.env; set +a; /usr/local/bin/cloudflare.sh >> /var/log/cloudflare/cloudflare.log 2>&1
```

Example `/etc/logrotate.d/cloudflare-dns-updater`:

```logrotate
/var/log/cloudflare/cloudflare.log {
        daily
        rotate 180
        missingok
        notifempty
        compress
        delaycompress
        create 0640 root root
}
```
