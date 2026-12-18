#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }

# Accept IPv4 only: the inbound listens on 0.0.0.0. Never infer a network prefix.
ipv4() {
  python3 - "$1" "$2" <<'PY'
import ipaddress as ip, sys
mode, value = sys.argv[1:]
try:
    if mode == "cidr":
        net = ip.IPv4Network(value, strict=True)
        if not net.prefixlen or net.network_address.is_multicast or net.network_address.is_unspecified:
            raise ValueError
        print(net)
    else:
        addr = ip.ip_address(value)
        if addr.version == 6:
            addr = addr.ipv4_mapped
        if not addr or not addr.is_global or addr.is_multicast or addr.is_reserved:
            raise ValueError
        print(addr)
except ValueError:
    sys.exit(1)
PY
}

# sudo/su can drop SSH_CONNECTION. Match only the current session's sshd
# ancestry. Do not guess from the first login or the only remote user.
recover_ssh() {
  python3 - <<'PY'
import os, re, subprocess, sys
from pathlib import Path

def ssh_ancestors():
    pid = os.getppid()
    seen = set()
    while pid > 1 and pid not in seen:
        seen.add(pid)
        status = Path("/proc", str(pid), "status").read_text(errors="replace")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        if fields["Name"].strip() in ("sshd", "sshd-session", "sshd-auth"):
            yield str(pid)
        pid = int(fields["PPid"])

def endpoint(token):
    host, port = token.rsplit(":", 1)
    return host.strip("[]"), port

def select_connection(pids, lines):
    matches = set()
    for line in lines:
        if not pids.intersection(re.findall(r'\bpid=(\d+)\b', line)):
            continue
        # ss may omit the state column when filtering by a single state.
        columns = line.split("users:", 1)[0].split()
        local, remote = columns[-2:]
        server, port = endpoint(local)
        client, sport = endpoint(remote)
        matches.add((client, sport, server, port))
    if len(matches) != 1:
        sys.exit(1)
    return matches.pop()

try:
    pids = set(ssh_ancestors())
    if not pids:
        sys.exit(1)
    lines = subprocess.check_output(
        ["ss", "-Hntp", "state", "established"], text=True, timeout=5,
        stderr=subprocess.DEVNULL, errors="replace").splitlines()
    print(*select_connection(pids, lines))
except (OSError, KeyError, ValueError, subprocess.SubprocessError):
    sys.exit(1)
PY
}

resolve_network() {
  local recovered
  if [[ -z ${SSH_CONNECTION:-}${SSH_CLIENT:-} && ( -z ${ALLOWED_SOURCE_CIDR:-} || -z ${SSH_PORT:-} ) ]]; then
    if recovered=$(recover_ssh); then
      SSH_CONNECTION=$recovered
      printf 'Recovered SSH connection from this session.\n' >&2
    else
      die 'Cannot identify this SSH session. Run from the original SSH shell with sudo env SSH_CONNECTION="$SSH_CONNECTION" and your options. For a console, set ALLOWED_SOURCE_CIDR and SSH_PORT.'
    fi
  fi
  local peer sport local_addr ssh_port extra detected
  read -r peer sport local_addr ssh_port extra <<<"${SSH_CONNECTION:-}"
  if [[ -z $peer ]]; then
    read -r peer sport ssh_port extra <<<"${SSH_CLIENT:-}"
  fi
  if [[ -n ${ALLOWED_SOURCE_CIDR:-} ]]; then
    ALLOWED_SOURCE_CIDR=$(ipv4 cidr "$ALLOWED_SOURCE_CIDR") || die "Invalid IPv4 CIDR. /0 is not allowed."
  else
    [[ -n $peer && -z $extra ]] && valid_port "$sport" && valid_port "$ssh_port" ||
      die "No usable SSH session. Set ALLOWED_SOURCE_CIDR and SSH_PORT explicitly."
    detected=$(ipv4 public "$peer") ||
      die "SSH peer is not a public IPv4. Use ssh -4 or set ALLOWED_SOURCE_CIDR to the client's IPv4/32."
    ALLOWED_SOURCE_CIDR="$detected/32"
  fi
  SSH_PORT=${SSH_PORT:-$ssh_port}
  valid_port "$SSH_PORT" || die "Set SSH_PORT to the actual SSH listening port."
  [[ $SSH_PORT != "$SOCKS_PORT" ]] || die "Proxy and SSH ports must differ."
  if [[ -n ${SERVER_IP:-} ]]; then
    SERVER_IP=$(ipv4 public "$SERVER_IP") || die "SERVER_IP must be a public IPv4."
  elif detected=$(ipv4 public "$local_addr"); then
    SERVER_IP=$detected
  else
    detected=$(curl -q -4fsS --noproxy '*' --connect-timeout 4 --max-time 8 https://api.ipify.org) ||
      die "Public IPv4 lookup failed. Set SERVER_IP explicitly."
    SERVER_IP=$(ipv4 public "$detected") || die "Cannot detect VPS IPv4. Set SERVER_IP explicitly."
    printf 'Using outbound IPv4. Verify inbound mapping if the VPS uses NAT.\n' >&2
  fi
  printf 'VPS %s | allowed client %s | SSH port %s\n' "$SERVER_IP" "$ALLOWED_SOURCE_CIDR" "$SSH_PORT"
}

main() {
  [[ $EUID -eq 0 ]] || die "Run as root."
  SOCKS_USER=${SOCKS_USER:-proxyuser}
  SOCKS_PORT=${SOCKS_PORT:-10808}
  valid_port "$SOCKS_PORT" || die "Invalid SOCKS_PORT."
  export -n SOCKS_PASS
  command -v apt-get >/dev/null || die "Debian/Ubuntu required."
  export DEBIAN_FRONTEND=noninteractive
  if ! command -v python3 >/dev/null || ! command -v ss >/dev/null || ! command -v curl >/dev/null; then
    apt-get update
    apt-get install -y python3 curl iproute2 ca-certificates
  fi
  resolve_network
  if [[ -z ${SOCKS_PASS:-} ]]; then
    IFS= read -rs -p 'SOCKS5 password: ' SOCKS_PASS </dev/tty || die "Supply SOCKS_PASS or use a terminal."
    printf '\n'
  fi
  [[ $SOCKS_PASS != *$'\n'* && $SOCKS_PASS != *$'\r'* ]] || die "Use a single-line password."
  (( ${#SOCKS_PASS} >= 1 && ${#SOCKS_PASS} <= 255 && ${#SOCKS_USER} <= 255 )) || die "Invalid credential length."
  apt-get update
  apt-get install -y jq ufw ca-certificates
  local listeners status
  listeners=$(ss -H -lntu "sport = :$SOCKS_PORT")
  [[ -z $listeners ]] || die "Proxy port already in use. No firewall change made."
  status=$(ufw status)
  case "$status" in
    "Status: inactive"*) ufw allow "$SSH_PORT/tcp" ;;
    "Status: active"*) ;;
    *) die "Cannot determine UFW status." ;;
  esac
  # Put the specific exception ahead of a catch-all deny, even on an existing firewall.
  ufw prepend deny in to any port "$SOCKS_PORT"
  ufw prepend allow in from "$ALLOWED_SOURCE_CIDR" to any port "$SOCKS_PORT"
  if [[ $status == "Status: inactive"* ]]; then ufw --force enable; fi
  ufw status | grep -q '^Status: active' || die "UFW is not active."

  local result=/etc/x-ui/install-result.env
  if [[ ! -f $result ]]; then
    [[ ! -e /usr/local/x-ui/x-ui && ! -e /etc/x-ui/x-ui.db ]] || die "Existing 3x-ui lacks install-result.env. Refusing to reinstall."
    installer=$(mktemp)
    trap 'rm -f -- "$installer"' EXIT
    curl -q -fsSL --retry 2 -o "$installer" https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh
    XUI_NONINTERACTIVE=1 XUI_SERVER_IP="$SERVER_IP" bash "$installer" </dev/null
  fi
  [[ -s $result ]] || die "Missing install-result.env."
  # shellcheck disable=SC1090
  source "$result"
  [[ -n ${XUI_API_TOKEN:-} && -n ${XUI_ACCESS_URL:-} ]] || die "Missing panel URL or token in install-result.env."
  local base=${XUI_ACCESS_URL%/} payload response ready=0
  [[ $base == http://* || $base == https://* ]] || die "Invalid panel URL."
  # Keep credentials on loopback. Retain the panel Host header and TLS name.
  local -a api=(curl -q -fsS --noproxy '*' --connect-to '::127.0.0.1:' --connect-timeout 3 --max-time 15
    -H @- -H 'Content-Type: application/json')
  for _ in {1..15}; do
    if response=$("${api[@]}" "$base/panel/api/inbounds/list" <<<"Authorization: Bearer $XUI_API_TOKEN" 2>/dev/null) &&
       jq -e '.success == true' >/dev/null <<<"$response"; then
      ready=1
      break
    fi
    sleep 1
  done
  (( ready )) || die "Local panel API unavailable. Check x-ui status, URL and API token."
  payload=$(jq -Rn --arg user "$SOCKS_USER" --argjson port "$SOCKS_PORT" '
    {remark:"fixed-socks5",enable:true,listen:"0.0.0.0",port:$port,protocol:"mixed",
     settings:{auth:"password",accounts:[{user:$user,pass:input}],udp:true},
     streamSettings:{},sniffing:{enabled:false},expiryTime:0,total:0}' <<<"$SOCKS_PASS")
  response=$("${api[@]}" --data-binary @/dev/fd/3 "$base/panel/api/inbounds/add" \
    3<<<"$payload" <<<"Authorization: Bearer $XUI_API_TOKEN") || die "Failed to call 3x-ui."
  jq -e '.success == true' >/dev/null <<<"$response" || die "3x-ui rejected the inbound. Check the panel."
  printf '\n3x-ui accepted the SOCKS5 inbound\nServer     %s\nPort       %s\nUsername   %s\nPassword   %s\nAllowed    %s\n' \
    "$SERVER_IP" "$SOCKS_PORT" "$SOCKS_USER" "$SOCKS_PASS" "$ALLOWED_SOURCE_CIDR"
}

main "$@"
