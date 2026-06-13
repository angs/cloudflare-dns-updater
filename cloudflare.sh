#!/bin/sh
set -eu

# To run this script directly on a host instead of through Docker, uncomment
# this block and point it at your env file. POSIX sh uses ".", not "source".
# set -a
# . /etc/cloudflare-dns-updater/cloudflare.env
# set +a

STATE_FILE=${STATE_FILE:-/data/state.json}
CHECK_IP_URL=${CHECK_IP_URL:-https://checkip.amazonaws.com}
CF_API_BASE=${CF_API_BASE:-https://api.cloudflare.com/client/v4}
CF_RECORD_TYPE=${CF_RECORD_TYPE:-A}
CF_RECORD_NAMES=${CF_RECORD_NAMES:-}
CF_PROXIED=${CF_PROXIED:-}
CF_TTL=${CF_TTL:-}

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

fail() {
  log "ERROR: $*"
  exit 1
}

api() {
  method=$1
  path=$2
  data=${3:-}

  if [ -n "$data" ]; then
    curl -fsS -X "$method" "$CF_API_BASE$path" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -fsS -X "$method" "$CF_API_BASE$path" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -H "Content-Type: application/json"
  fi
}

require_config() {
  [ -n "${CF_API_TOKEN:-}" ] || fail "CF_API_TOKEN is required"

  if [ -z "${CF_ZONE_ID:-}" ]; then
    [ -n "${CF_ZONE_NAME:-}" ] || fail "Set CF_ZONE_ID or CF_ZONE_NAME"
    response=$(api GET "/zones?name=$CF_ZONE_NAME&status=active")
    success=$(printf '%s' "$response" | jq -r '.success')
    [ "$success" = "true" ] || fail "Could not look up zone $CF_ZONE_NAME"
    CF_ZONE_ID=$(printf '%s' "$response" | jq -r '.result[0].id // empty')
    [ -n "$CF_ZONE_ID" ] || fail "No active Cloudflare zone found for $CF_ZONE_NAME"
    export CF_ZONE_ID
  fi
}

record_filter() {
  if [ -n "$CF_RECORD_NAMES" ]; then
    jq --arg names "$CF_RECORD_NAMES" '
      ($names | split(",") | map(gsub("^\\s+|\\s+$"; ""))) as $allowed
      | [.[] | select(.name as $name | $allowed | index($name))]
    '
  else
    jq '.'
  fi
}

fetch_records() {
  page=1
  records='[]'

  while :; do
    response=$(api GET "/zones/$CF_ZONE_ID/dns_records?type=$CF_RECORD_TYPE&page=$page&per_page=100")
    success=$(printf '%s' "$response" | jq -r '.success')
    [ "$success" = "true" ] || fail "Could not fetch DNS records"

    page_records=$(printf '%s' "$response" | jq '[.result[] | {id, name, type, content, proxied, ttl}]')
    records=$(jq -n --argjson old "$records" --argjson new "$page_records" '$old + $new')

    total_pages=$(printf '%s' "$response" | jq -r '.result_info.total_pages // 1')
    [ "$page" -ge "$total_pages" ] && break
    page=$((page + 1))
  done

  records=$(printf '%s' "$records" | record_filter)
  count=$(printf '%s' "$records" | jq 'length')
  [ "$count" -gt 0 ] || fail "No $CF_RECORD_TYPE records matched the configured filters"

  mkdir -p "$(dirname "$STATE_FILE")"
  tmp=$(mktemp)
  jq -n \
    --arg zone_id "$CF_ZONE_ID" \
    --arg record_type "$CF_RECORD_TYPE" \
    --argjson records "$records" \
    '{zone_id: $zone_id, record_type: $record_type, records: $records, last_ip: null}' > "$tmp"
  mv "$tmp" "$STATE_FILE"
  log "Discovered $count $CF_RECORD_TYPE record(s) and stored them in $STATE_FILE"
}

ensure_state() {
  if [ ! -s "$STATE_FILE" ]; then
    fetch_records
    return
  fi

  state_zone=$(jq -r '.zone_id // empty' "$STATE_FILE")
  state_type=$(jq -r '.record_type // "A"' "$STATE_FILE")
  record_count=$(jq '.records | length' "$STATE_FILE")

  if [ "$state_zone" != "$CF_ZONE_ID" ] || [ "$state_type" != "$CF_RECORD_TYPE" ] || [ "$record_count" -eq 0 ]; then
    log "Runtime state does not match current configuration; refreshing records"
    fetch_records
  fi
}

update_state_ip() {
  ip=$1
  tmp=$(mktemp)
  jq --arg ip "$ip" \
    --arg checked_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    '.last_ip = $ip | .last_checked_at = $checked_at | .records |= map(.content = $ip)' \
    "$STATE_FILE" > "$tmp"
  mv "$tmp" "$STATE_FILE"
}

patch_records() {
  ip=$1
  failures=0

  jq -c '.records[]' "$STATE_FILE" | while IFS= read -r record; do
    id=$(printf '%s' "$record" | jq -r '.id')
    name=$(printf '%s' "$record" | jq -r '.name')
    type=$(printf '%s' "$record" | jq -r '.type')
    proxied=$(printf '%s' "$record" | jq -r '.proxied')
    ttl=$(printf '%s' "$record" | jq -r '.ttl')

    [ -n "$CF_PROXIED" ] && proxied=$CF_PROXIED
    [ -n "$CF_TTL" ] && ttl=$CF_TTL

    payload=$(jq -n \
      --arg type "$type" \
      --arg name "$name" \
      --arg content "$ip" \
      --argjson proxied "$proxied" \
      --argjson ttl "$ttl" \
      '{type: $type, name: $name, content: $content, proxied: $proxied, ttl: $ttl}')

    log "Updating $name to $ip"
    response=$(api PATCH "/zones/$CF_ZONE_ID/dns_records/$id" "$payload") || exit 10
    success=$(printf '%s' "$response" | jq -r '.success')
    [ "$success" = "true" ] || exit 11
  done || failures=$?

  [ "$failures" -eq 0 ] || fail "One or more DNS record updates failed"
}

main() {
  require_config
  ensure_state

  current_ip=$(curl -fsS "$CHECK_IP_URL" | tr -d '[:space:]')
  printf '%s' "$current_ip" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || fail "Public IP lookup returned an invalid IPv4 address: $current_ip"

  last_ip=$(jq -r '.last_ip // empty' "$STATE_FILE")
  if [ "$last_ip" = "$current_ip" ]; then
    log "IP is unchanged: $current_ip"
    exit 0
  fi

  if [ -z "$last_ip" ] && jq -e --arg ip "$current_ip" 'all(.records[]; .content == $ip)' "$STATE_FILE" >/dev/null; then
    update_state_ip "$current_ip"
    log "Cloudflare records already match current IP: $current_ip"
    exit 0
  fi

  patch_records "$current_ip"
  update_state_ip "$current_ip"
  log "Updated Cloudflare records from ${last_ip:-unknown} to $current_ip"
}

main "$@"
