#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + HAProxy (L4/L7 + TLS/PQC + Stats Dashboard) One-Click Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Supports L7 HTTPS Reverse Proxy (with auto PQC X25519MLKEM768) or L4 TCP
#     (ideal for Kubernetes API :6443 or DB load balancing)
#   - Enables net.ipv4.ip_nonlocal_bind=1 (ready to pair with Keepalived VIP!)
#   - Auto-generates self-signed TLS PEM bundle for HTTPS mode
#   - Auto-enables HAProxy Stats UI (:8404/stats) with random password
#   - Validates config with `haproxy -c -f` before restarting
#
# Usage (Interactive):
#   chmod +x install_haproxy_ubuntu26.sh
#   sudo ./install_haproxy_ubuntu26.sh
# Usage (Non-Interactive example for K8s 6443 L4 LB):
#   sudo HA_MODE=tcp HA_FRONT_PORT=6443 HA_BACKENDS="172.16.32.21:6443,172.16.32.22:6443" \
#        ./install_haproxy_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\n\033[1;32m[HAPROXY]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_haproxy_ubuntu26.sh)"
fi

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
HOST_NAME="$(hostname -f 2>/dev/null || hostname)"
SUMMARY_FILE="/root/haproxy_summary.txt"

echo "============================================================"
echo " Ubuntu 26.04 HAProxy 負載平衡一鍵安裝精靈"
echo " 本機 IP : ${SERVER_IP} | Hostname : ${HOST_NAME}"
echo "============================================================"

# 1. Mode: http (L7 HTTPS) or tcp (L4 TCP e.g. K8s 6443)
MODE="${HA_MODE:-}"
while [[ -z "${MODE}" ]]; do
  read -r -p "1) 負載平衡模式 [1=HTTPS L7 反向代理 / 2=TCP L4 轉發(如 K8s 6443)] (預設 1): " m_in
  case "${m_in:-1}" in
    1|http|https|L7|l7) MODE="https" ;;
    2|tcp|L4|l4)        MODE="tcp" ;;
    *) warn "請輸入 1 或 2" ;;
  esac
done

DEFAULT_PORT=$([[ "${MODE}" == "https" ]] && echo "443" || echo "6443")
FRONT_PORT="${HA_FRONT_PORT:-}"
if [[ -z "${FRONT_PORT}" ]]; then
  if [[ -t 0 && -z "${HA_MODE:-}" ]]; then
    read -r -p "2) 前端監聽 Port (預設 ${DEFAULT_PORT}): " p_in
    FRONT_PORT="${p_in:-${DEFAULT_PORT}}"
  else
    FRONT_PORT="${DEFAULT_PORT}"
  fi
fi

BACKENDS="${HA_BACKENDS:-}"
while [[ -z "${BACKENDS}" ]]; do
  SAMPLE=$([[ "${MODE}" == "https" ]] && echo "172.16.32.24:80,172.16.32.25:80" || echo "172.16.32.21:6443,172.16.32.22:6443")
  read -r -p "3) 後端節點清單 (逗號分隔，例如 ${SAMPLE}): " b_in
  [[ -n "${b_in}" ]] && BACKENDS="${b_in}"
done

STATS_PORT="${HA_STATS_PORT:-8404}"
STATS_PASS="${HA_STATS_PASS:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 12 || echo 'Haproxy2026!')}"

# 2. Install HAProxy & OpenSSL
log "1/5 安裝 HAProxy、OpenSSL 與開啟 ip_nonlocal_bind..."
apt-get update -y
apt-get install -y haproxy openssl

cat > /etc/sysctl.d/99-haproxy.conf <<'EOF'
net.ipv4.ip_nonlocal_bind=1
EOF
sysctl --system >/dev/null

# 3. TLS Certificate (for HTTPS L7 mode)
CERT_DIR="/etc/haproxy/certs"
PEM_BUNDLE="${CERT_DIR}/haproxy.pem"
PQC_LINE=""
if [[ "${MODE}" == "https" ]]; then
  log "2/5 產生自簽 TLS 憑證並檢查 OpenSSL PQC (X25519MLKEM768) 支援..."
  mkdir -p "${CERT_DIR}"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT

  openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "${TMP_DIR}/server.key" -out "${TMP_DIR}/server.crt" \
    -days 3650 -subj "/C=TW/O=HAProxy-LB/CN=${HOST_NAME}" \
    -addext "subjectAltName=DNS:localhost,DNS:${HOST_NAME},IP:127.0.0.1,IP:${SERVER_IP}" 2>/dev/null
  cat "${TMP_DIR}/server.crt" "${TMP_DIR}/server.key" > "${PEM_BUNDLE}"
  chown root:haproxy "${PEM_BUNDLE}"
  chmod 640 "${PEM_BUNDLE}"

  if openssl list -tls-groups 2>/dev/null | grep -qi "X25519MLKEM768"; then
    PQC_LINE="    ssl-default-bind-curves X25519MLKEM768:X25519:prime256v1"
    log "✔ 偵測到 OpenSSL PQC 支援，已啟用 X25519MLKEM768 Hybrid TLS 1.3"
  fi
else
  log "2/5 L4 TCP 模式略過 TLS 終結憑證產生（維持端到端加密透傳）"
fi

# 4. Build /etc/haproxy/haproxy.cfg
log "3/5 產生 /etc/haproxy/haproxy.cfg..."
cp -n /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.orig 2>/dev/null || true

BACKEND_LINES=""
IDX=1
IFS=',' read -ra ADDR_LIST <<< "${BACKENDS}"
for raw_addr in "${ADDR_LIST[@]}"; do
  addr="$(echo "${raw_addr}" | xargs)"
  [[ -z "${addr}" ]] && continue
  BACKEND_LINES="${BACKEND_LINES}    server node${IDX} ${addr} check fall 3 rise 2\n"
  IDX=$((IDX + 1))
done

cat > /etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin expose-fd listeners
    stats timeout 30s
    user haproxy
    group haproxy
    daemon
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets
${PQC_LINE}

defaults
    log     global
    option  dontlognull
    timeout connect 5s
    timeout client  50s
    timeout server  50s
    retries 3

listen stats
    bind *:${STATS_PORT}
    mode http
    stats enable
    stats uri /stats
    stats refresh 10s
    stats auth admin:${STATS_PASS}
EOF

if [[ "${MODE}" == "https" ]]; then
  cat >> /etc/haproxy/haproxy.cfg <<EOF

frontend ft_http
    bind *:80
    mode http
    redirect scheme https code 301 if !{ ssl_fc }

frontend ft_https
    bind *:${FRONT_PORT} ssl crt ${PEM_BUNDLE} alpn h2,http/1.1
    mode http
    option httplog
    option forwardfor
    http-request set-header X-Forwarded-Proto https
    default_backend bk_web

backend bk_web
    mode http
    balance roundrobin
    option httpchk GET /
$(printf "%b" "${BACKEND_LINES}")
EOF
else
  cat >> /etc/haproxy/haproxy.cfg <<EOF

frontend ft_tcp_${FRONT_PORT}
    bind *:${FRONT_PORT}
    mode tcp
    option tcplog
    default_backend bk_tcp_${FRONT_PORT}

backend bk_tcp_${FRONT_PORT}
    mode tcp
    balance roundrobin
    option tcp-check
$(printf "%b" "${BACKEND_LINES}")
EOF
fi

# 5. Validate, UFW, Restart
log "4/5 驗證設定檔語法 (haproxy -c) 並啟動服務..."
haproxy -c -f /etc/haproxy/haproxy.cfg

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow "${FRONT_PORT}/tcp" comment "HAProxy Frontend" >/dev/null 2>&1 || true
  ufw allow "${STATS_PORT}/tcp" comment "HAProxy Stats" >/dev/null 2>&1 || true
  [[ "${MODE}" == "https" ]] && ufw allow 80/tcp comment "HAProxy HTTP Redirect" >/dev/null 2>&1 || true
fi

systemctl enable haproxy
systemctl restart haproxy

log "5/5 輸出 HAProxy 安裝總結"
cat > "${SUMMARY_FILE}" <<EOF
============================================================
 Ubuntu 26.04 HAProxy 安裝完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Mode            : ${MODE^^}
Frontend Listen : *:${FRONT_PORT}
Backends        : ${BACKENDS}
Stats UI URL    : http://${SERVER_IP}:${STATS_PORT}/stats
Stats User/Pass : admin / ${STATS_PASS}
Config File     : /etc/haproxy/haproxy.cfg
HA Pairing Tip  : 可搭配 install_keepalived_ha_ubuntu26.sh (監控服務填 haproxy)
============================================================
EOF
chmod 600 "${SUMMARY_FILE}"
echo ""
cat "${SUMMARY_FILE}"
