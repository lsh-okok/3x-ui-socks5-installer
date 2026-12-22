#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 3x-ui 一键部署 + 初始化 + 创建固定 SOCKS5 协议脚本
# 用法:
#   sudo bash deploy-3x-ui-socks5.sh
# 可选环境变量覆盖:
#   SOCKS_PORT=18680 SOCKS_USER=okok SOCKS_PASS=123456 PANEL_PORT=2053 sudo -E bash deploy-3x-ui-socks5.sh
# ==============================================================================

SOCKS_PORT="${SOCKS_PORT:-18680}"
SOCKS_USER="${SOCKS_USER:-okok}"
SOCKS_PASS="${SOCKS_PASS:-123456}"
SOCKS_REMARK="${SOCKS_REMARK:-socks5-${SOCKS_USER}}"

PANEL_PORT="${PANEL_PORT:-2053}"
PANEL_USER="${PANEL_USER:-admin}"
PANEL_PASS="${PANEL_PASS:-}"
PANEL_WEBPATH="${PANEL_WEBPATH:-panel}"

if [[ $EUID -ne 0 ]]; then
  exec sudo -E bash "$0" "$@"
fi

# 校验端口合法性
validate_port() {
  local p="$1"
  local label="$2"
  if ! [[ "$p" =~ ^[0-9]+$ ]] || (( p < 1 || p > 65535 )); then
    echo "[ERROR] ${label} (${p}) 无效，必须为 1-65535 之间的整数" >&2
    exit 1
  fi
}

validate_port "$SOCKS_PORT" "SOCKS_PORT"
validate_port "$PANEL_PORT" "PANEL_PORT"

if [[ -z "$PANEL_PASS" ]]; then
  PANEL_PASS="$(openssl rand -hex 6)"
fi

# 规范化 webBasePath（去掉首尾斜杠）
WEBPATH_CLEAN="${PANEL_WEBPATH#/}"
WEBPATH_CLEAN="${WEBPATH_CLEAN%/}"

echo "[1/5] 检查并安装基础依赖..."
export DEBIAN_FRONTEND=noninteractive
NEED_PKGS=()
for cmd in curl jq openssl tar; do
  command -v "$cmd" >/dev/null 2>&1 || NEED_PKGS+=("$cmd")
done
if [[ ${#NEED_PKGS[@]} -gt 0 ]]; then
  apt-get update -y >/dev/null
  apt-get install -y "${NEED_PKGS[@]}" >/dev/null
fi

echo "[2/5] 安装 / 检查 3x-ui..."
if [[ ! -x /usr/local/x-ui/x-ui ]]; then
  TMP_INSTALL="/tmp/3x-ui-install.sh"
  curl -fsSL "https://raw.githubusercontent.com/MHSanaei/3x-ui/master/install.sh" -o "$TMP_INSTALL"
  chmod +x "$TMP_INSTALL"
  # 非交互安装：跳过交互式端口询问，由后续步骤统一初始化
  printf "n\n" | bash "$TMP_INSTALL"
  rm -f "$TMP_INSTALL"
else
  echo "    已检测到 3x-ui (/usr/local/x-ui/x-ui)，跳过安装。"
fi

echo "[3/5] 初始化 3x-ui 面板配置..."
/usr/local/x-ui/x-ui setting \
  -username "$PANEL_USER" \
  -password "$PANEL_PASS" \
  -port "$PANEL_PORT" \
  -webBasePath "$WEBPATH_CLEAN" >/dev/null

systemctl daemon-reload
systemctl enable x-ui >/dev/null 2>&1 || true
systemctl restart x-ui

# 等待面板端口就绪
BASE_URL="http://127.0.0.1:${PANEL_PORT}/${WEBPATH_CLEAN}"
READY=0
for _ in $(seq 1 20); do
  if curl -fsS -o /dev/null "${BASE_URL}/" 2>/dev/null || curl -s -o /dev/null -w "%{http_code}" "${BASE_URL}/" | grep -qE '^(200|301|302)$'; then
    READY=1
    break
  fi
  sleep 1
done

if [[ "$READY" -ne 1 ]]; then
  echo "[ERROR] 3x-ui 面板未能在 ${BASE_URL}/ 正常启动，请检查: journalctl -u x-ui -n 30" >&2
  exit 1
fi

echo "[4/5] 通过 3x-ui API 创建 / 更新 SOCKS5 入站..."
COOKIE_FILE="$(mktemp)"
trap 'rm -f "$COOKIE_FILE"' EXIT

API_TOKEN=""
if [[ -f /etc/x-ui/install-result.env ]]; then
  API_TOKEN="$(grep -E '^XUI_API_TOKEN=' /etc/x-ui/install-result.env | cut -d= -f2- | tr -d '[:space:]' || true)"
fi

CURL_AUTH_ARGS=()
if [[ -n "$API_TOKEN" ]]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${API_TOKEN}")
else
  LOGIN_RESP="$(curl -fsS -c "$COOKIE_FILE" -X POST "${BASE_URL}/login" \
    --data-urlencode "username=${PANEL_USER}" \
    --data-urlencode "password=${PANEL_PASS}")"
  if [[ "$(echo "$LOGIN_RESP" | jq -r '.success // false')" != "true" ]]; then
    echo "[ERROR] 登录 3x-ui API 失败: ${LOGIN_RESP}" >&2
    exit 1
  fi
  CURL_AUTH_ARGS=(-b "$COOKIE_FILE")
fi

SETTINGS_JSON="$(jq -cn --arg u "$SOCKS_USER" --arg p "$SOCKS_PASS" '{
  auth: "password",
  accounts: [{ user: $u, pass: $p }],
  udp: true,
  ip: "127.0.0.1"
}')"

STREAM_JSON='{"network":"tcp","security":"none","externalProxy":[],"tcpSettings":{"acceptProxyProtocol":false,"header":{"type":"none"}}}'
SNIFFING_JSON='{"enabled":false,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'

PAYLOAD_JSON="$(jq -cn \
  --arg remark "$SOCKS_REMARK" \
  --argjson port "$SOCKS_PORT" \
  --arg settings "$SETTINGS_JSON" \
  --arg stream "$STREAM_JSON" \
  --arg sniffing "$SNIFFING_JSON" \
  '{
    up: 0,
    down: 0,
    total: 0,
    remark: $remark,
    enable: true,
    expiryTime: 0,
    listen: "",
    port: $port,
    protocol: "mixed",
    settings: $settings,
    streamSettings: $stream,
    sniffing: $sniffing
  }')"

LIST_RESP="$(curl -fsS "${CURL_AUTH_ARGS[@]}" "${BASE_URL}/panel/api/inbounds/list")"
EXISTING_ID="$(echo "$LIST_RESP" | jq -r --argjson port "$SOCKS_PORT" '.obj[]? | select(.port == $port) | .id' | head -n 1)"

if [[ -n "$EXISTING_ID" ]]; then
  API_RESP="$(curl -fsS "${CURL_AUTH_ARGS[@]}" -X POST "${BASE_URL}/panel/api/inbounds/update/${EXISTING_ID}" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD_JSON")"
  ACTION_DESC="已更新现有入站 (ID=${EXISTING_ID})"
else
  API_RESP="$(curl -fsS "${CURL_AUTH_ARGS[@]}" -X POST "${BASE_URL}/panel/api/inbounds/add" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD_JSON")"
  ACTION_DESC="已新建入站"
fi

if [[ "$(echo "$API_RESP" | jq -r '.success // false')" != "true" ]]; then
  echo "[ERROR] 创建/更新 SOCKS5 入站失败: ${API_RESP}" >&2
  exit 1
fi

echo "[5/5] 检查防火墙与服务状态..."
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow "${PANEL_PORT}/tcp" >/dev/null 2>&1 || true
  ufw allow "${SOCKS_PORT}/tcp" >/dev/null 2>&1 || true
  ufw allow "${SOCKS_PORT}/udp" >/dev/null 2>&1 || true
fi

PUBLIC_IP="$(curl -fsS -4 --max-time 5 https://api.ipify.org 2>/dev/null || curl -fsS -4 --max-time 5 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')"

echo ""
echo "============================================================"
echo "  3x-ui 部署与 SOCKS5 初始化完成 (${ACTION_DESC})"
echo "============================================================"
echo "  [3x-ui 面板信息]"
echo "  面板地址 : http://${PUBLIC_IP}:${PANEL_PORT}/${WEBPATH_CLEAN}/"
echo "  面板账号 : ${PANEL_USER}"
echo "  面板密码 : ${PANEL_PASS}"
echo "------------------------------------------------------------"
echo "  [SOCKS5 代理信息]"
echo "  服务器IP : ${PUBLIC_IP}"
echo "  端口     : ${SOCKS_PORT}"
echo "  账号     : ${SOCKS_USER}"
echo "  密码     : ${SOCKS_PASS}"
echo "  代理链接 : socks5://${SOCKS_USER}:${SOCKS_PASS}@${PUBLIC_IP}:${SOCKS_PORT}"
echo "------------------------------------------------------------"
echo "  [本机验证命令]"
echo "  curl -x socks5h://${SOCKS_USER}:${SOCKS_PASS}@${PUBLIC_IP}:${SOCKS_PORT} https://api.ipify.org"
echo "============================================================"
echo "  提示：如使用 AWS EC2，请在安全组(Security Group)放行端口 ${SOCKS_PORT} (TCP/UDP) 与 ${PANEL_PORT} (TCP)。"
