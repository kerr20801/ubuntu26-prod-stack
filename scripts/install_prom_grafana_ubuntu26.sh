#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + Prometheus + Node Exporter + Grafana OSS One-Click Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Installs Prometheus + prometheus-node-exporter
#   - Installs Grafana OSS from official Grafana APT repo
#   - Enables HTTPS on Grafana (:3000) with self-signed TLS certificate
#   - Auto-provisions Prometheus as default Grafana Datasource (zero manual wiring!)
#   - Sets random strong Grafana admin password & saves to /root/monitoring_credentials.txt
#
# Usage:
#   chmod +x install_prom_grafana_ubuntu26.sh
#   sudo ./install_prom_grafana_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\n\033[1;32m[MONITORING]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_prom_grafana_ubuntu26.sh)"
fi

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
HOST_NAME="$(hostname -f 2>/dev/null || hostname)"
GRAFANA_PASS="${GRAFANA_ADMIN_PASS:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 14 || echo 'Grafana2026!#')}"
CRED_FILE="/root/monitoring_credentials.txt"

# 1. Install Prometheus & Node Exporter
log "1/5 安裝 Prometheus 與 Node Exporter..."
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gnupg openssl prometheus prometheus-node-exporter

# Ensure Prometheus scrapes localhost:9100 cleanly
if ! grep -q "localhost:9100" /etc/prometheus/prometheus.yml 2>/dev/null; then
  cat >> /etc/prometheus/prometheus.yml <<'EOF'

  - job_name: 'node_local'
    static_configs:
      - targets: ['127.0.0.1:9100']
EOF
fi
systemctl enable prometheus prometheus-node-exporter
systemctl restart prometheus prometheus-node-exporter

# 2. Install Grafana OSS (official repo)
log "2/5 加入 Grafana 官方 APT 套件庫並安裝 Grafana OSS..."
mkdir -p /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg.key \
  | gpg --batch --yes --dearmor -o /etc/apt/keyrings/grafana.gpg
chmod 644 /etc/apt/keyrings/grafana.gpg

cat > /etc/apt/sources.list.d/grafana.list <<'EOF'
deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main
EOF

apt-get update -y
apt-get install -y grafana

# 3. Generate Self-Signed HTTPS Cert for Grafana
log "3/5 產生 Grafana HTTPS 自簽憑證並套用加密設定..."
CERT_DIR="/etc/grafana/certs"
mkdir -p "${CERT_DIR}"
openssl req -x509 -nodes -newkey rsa:2048 \
  -keyout "${CERT_DIR}/grafana.key" \
  -out "${CERT_DIR}/grafana.crt" \
  -days 3650 \
  -subj "/C=TW/O=Grafana-Monitoring/CN=${HOST_NAME}" \
  -addext "subjectAltName=DNS:localhost,DNS:${HOST_NAME},IP:127.0.0.1,IP:${SERVER_IP}" 2>/dev/null
chown -R root:grafana "${CERT_DIR}"
chmod 750 "${CERT_DIR}"
chmod 640 "${CERT_DIR}/grafana.crt" "${CERT_DIR}/grafana.key"

cp -n /etc/grafana/grafana.ini /etc/grafana/grafana.ini.orig 2>/dev/null || true
sed -i -E \
  -e "s|^;?protocol =.*|protocol = https|" \
  -e "s|^;?http_port =.*|http_port = 3000|" \
  -e "s|^;?cert_file =.*|cert_file = ${CERT_DIR}/grafana.crt|" \
  -e "s|^;?cert_key =.*|cert_key = ${CERT_DIR}/grafana.key|" \
  /etc/grafana/grafana.ini

# 4. Auto-Provision Prometheus Datasource
log "4/5 自動串接 Grafana <-> Prometheus Datasource..."
mkdir -p /etc/grafana/provisioning/datasources
cat > /etc/grafana/provisioning/datasources/prometheus.yml <<'EOF'
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://127.0.0.1:9090
    isDefault: true
    editable: true
EOF
chown -R root:grafana /etc/grafana/provisioning/datasources

systemctl daemon-reload
systemctl enable grafana-server
systemctl restart grafana-server

# Wait for Grafana DB init & set strong admin password
sleep 4
grafana-cli admin reset-admin-password "${GRAFANA_PASS}" >/dev/null 2>&1 || true

# 5. UFW & Credentials Summary
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "偵測到 UFW 已啟用，放行 3000(Grafana HTTPS) 與 9090(Prometheus)..."
  ufw allow 3000/tcp comment "Grafana HTTPS" >/dev/null 2>&1 || true
  ufw allow 9090/tcp comment "Prometheus" >/dev/null 2>&1 || true
fi

log "5/5 輸出監控系統憑證與連線資訊"
cat > "${CRED_FILE}" <<EOF
============================================================
 Ubuntu 26.04 Prometheus + Grafana 安裝完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Grafana URL (HTTPS) : https://${SERVER_IP}:3000
Grafana Username    : admin
Grafana Password    : ${GRAFANA_PASS}
Prometheus URL      : http://${SERVER_IP}:9090
Node Exporter       : http://${SERVER_IP}:9100/metrics
Datasource Wired    : Prometheus (Default, Auto-Provisioned)
Recommended Import  : 在 Grafana -> Dashboards -> Import 輸入 ID 1860 (Node Exporter Full)
============================================================
EOF
chmod 600 "${CRED_FILE}"
echo ""
cat "${CRED_FILE}"
