#!/usr/bin/env bash
set -Eeuo pipefail

# One-command 3x-ui SOCKS5 installer.
# Usage:
#   SOCKS_PASS='strong-password' \
#   ALLOWED_SOURCE_CIDR='203.0.113.10/32' \
#   bash install.sh

SOCKS_USER="${SOCKS_USER:-proxyuser}"
SOCKS_PASS="${SOCKS_PASS:-}"
SOCKS_PORT="${SOCKS_PORT:-10808}"
ALLOWED_SOURCE_CIDR="${ALLOWED_SOURCE_CIDR:-}"

log() { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root."
[[ -n "$SOCKS_PASS" ]] || die "Set SOCKS_PASS to a strong password."
[[ -n "$ALLOWED_SOURCE_CIDR" ]] || die "Set ALLOWED_SOURCE_CIDR, for example 203.0.113.10/32."
[[ "$SOCKS_PORT" =~ ^[0-9]+$ ]] || die "SOCKS_PORT must be numeric."
(( SOCKS_PORT >= 1 && SOCKS_PORT <= 65535 )) || die "SOCKS_PORT must be between 1 and 65535."

if ! command -v apt-get >/dev/null 2>&1; then
  die "This installer currently supports Debian/Ubuntu systems with apt-get."
fi

log "Installing prerequisites"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl jq ufw

if [[ ! -f /etc/x-ui/install-result.env ]]; then
  log "Installing 3x-ui using the official installer"
  export XUI_NONINTERACTIVE=1
  bash <(curl -fsSL https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
fi

[[ -f /etc/x-ui/install-result.env ]] || die "3x-ui credentials file was not created."
# shellcheck disable=SC1091
source /etc/x-ui/install-result.env

BASE_URL="${XUI_ACCESS_URL:-}"
API_TOKEN="${XUI_API_TOKEN:-}"
[[ -n "$BASE_URL" ]] || die "XUI_ACCESS_URL is missing from /etc/x-ui/install-result.env."
[[ -n "$API_TOKEN" ]] || die "XUI_API_TOKEN is missing. Create an API token in 3x-ui Settings > Security."
BASE_URL="${BASE_URL%/}"

PAYLOAD="$({
  jq -n \
    --arg user "$SOCKS_USER" \
    --arg pass "$SOCKS_PASS" \
    --arg remark "fixed-socks5" \
    --argjson port "$SOCKS_PORT" \
    '{
      remark: $remark,
      enable: true,
      listen: "0.0.0.0",
      port: $port,
      protocol: "mixed",
      settings: {
        auth: "password",
        accounts: [{user: $user, pass: $pass}],
        udp: true
      },
      sniffing: {enabled: false},
      expiryTime: 0,
      total: 0
    }'
})"

log "Creating the SOCKS5 inbound"
RESPONSE="$({
  curl -fsS \
    --connect-timeout 15 \
    -X POST "${BASE_URL}/panel/api/inbounds/add" \
    -H "Authorization: Bearer ${API_TOKEN}" \
    -H "Content-Type: application/json" \
    --data "$PAYLOAD"
})" || die "3x-ui API request failed. Check the panel URL and API token."

if [[ "$(jq -r '.success // false' <<<"$RESPONSE")" != "true" ]]; then
  echo "$RESPONSE" >&2
  die "3x-ui rejected the inbound configuration."
fi

log "Restricting the proxy with UFW"
ufw allow OpenSSH >/dev/null
ufw allow from "$ALLOWED_SOURCE_CIDR" to any port "$SOCKS_PORT" proto tcp >/dev/null
ufw allow from "$ALLOWED_SOURCE_CIDR" to any port "$SOCKS_PORT" proto udp >/dev/null
ufw --force enable >/dev/null

SERVER_IP="${SERVER_IP:-$(hostname -I | awk '{print $1}')}"
cat <<SUMMARY

========== 3x-ui SOCKS5 ready ==========
Server     ${SERVER_IP}
Port       ${SOCKS_PORT}
Username   ${SOCKS_USER}
Password   ${SOCKS_PASS}
Allowed    ${ALLOWED_SOURCE_CIDR}

Test from an allowed client:
curl --socks5-hostname ${SOCKS_USER}:${SOCKS_PASS}@${SERVER_IP}:${SOCKS_PORT} https://ifconfig.me
=========================================
SUMMARY
