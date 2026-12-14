#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + Nginx + PQC One-Click Installer
# Target OS : Ubuntu 26.04 LTS (OpenSSL 3.5+，內建 ML-KEM / ML-DSA / SLH-DSA /
#              X25519MLKEM768 Hybrid PQC)
# Features  :
#   - apt index refresh + nginx / openssl / curl 安裝
#   - 產生 Self-signed HTTPS 憑證（支援 DNS / IP hostname，含 SAN）
#   - 使用 OpenSSL 3.x 原生 PQC（ML-KEM / ML-DSA / SLH-DSA）產生金鑰
#   - 偵測並啟用 TLS 1.3 Hybrid Key Exchange（X25519MLKEM768）
#   - 建立 PQC 測試頁面與 Nginx Virtual-Host（HTTP + HTTPS）
#   - 開機啟用並以 reload/restart 重啟 Nginx，並輸出總結資訊
#
# Usage:
#   chmod +x install_nginx_pqc_ubuntu26.sh
#   sudo ./install_nginx_pqc_ubuntu26.sh
# Optional env overrides:
#   PQC_DOMAIN=example.com CERT_DAYS=3650 ./install_nginx_pqc_ubuntu26.sh
#   PQC_SKIP_NGINX_START=1     # 僅安裝套件與金鑰，不啟動 Nginx
#   PQC_OPEN_UFW=1             # 開啟 UFW 80/443（預設：若有 UFW 則開啟）
#   PQC_DISABLE_DEFAULT=1      # 停用預設 default_site（預設：停用）
#   PQC_DOC_ROOT=/var/www/pqc  # 覆蓋網頁根目錄（預設 /var/www/html）
# ==============================================================================
# 注意：PQC 功能需要 OpenSSL 3.5+（Ubuntu 26.04）。Ubuntu 24.04（OpenSSL 3.0）
#       僅能完成一般 TLS + Nginx 安裝，不具備 ML-KEM / X25519MLKEM768。
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# -------------------- Helper Functions ------------------------
log()  { echo -e "\n\033[1;32m[NGINX-PQC]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

# -------------------- Root check ------------------------
if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_nginx_pqc_ubuntu26.sh)"
fi

# -------------------- Configurable Defaults ------------------------
DOMAIN="${PQC_DOMAIN:-$(hostname -f 2>/dev/null || hostname)}"
CERT_DAYS="${CERT_DAYS:-3650}"
NGINX_PORT="${NGINX_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
CERT_DIR="${PQC_CERT_DIR:-/etc/nginx/pqc}"
SUMMARY_FILE="${PQC_SUMMARY:-/root/nginx_pqc_summary.txt}"
SITES_AVAILABLE="${PQC_SITES_AVAILABLE:-/etc/nginx/sites-available}"
SITES_ENABLED="${PQC_SITES_ENABLED:-/etc/nginx/sites-enabled}"
DOC_ROOT="${PQC_DOC_ROOT:-/var/www/html}"
DISABLE_DEFAULT="${PQC_DISABLE_DEFAULT:-1}"
OPEN_UFW="${PQC_OPEN_UFW:-1}"

log "系統資訊檢查"
echo "  OS        : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME}")"
echo "  Hostname  : ${DOMAIN}"
echo "  OpenSSL   : $(openssl version)"

# -------------------- 1. Update & Install ------------------------
log "更新 APT 索引並安裝 Nginx / OpenSSL / curl..."
apt-get update -y
apt-get install -y nginx openssl ca-certificates curl

# 檢查 PQC 支援（OpenSSL 3.5+ 內建 ML-KEM / ML-DSA / X25519MLKEM768）
HAS_ML_KEM=""
if openssl list -tls-groups 2>/dev/null | grep -qi "MLKEM768"; then
  HAS_ML_KEM="yes"
fi
if [[ -n "${HAS_ML_KEM}" ]]; then
  log "✔ 偵測到 OpenSSL PQC 支援（ML-KEM / X25519MLKEM768）"
else
  warn "此 OpenSSL 不支援 ML-KEM（Ubuntu 24.04 為 OpenSSL 3.0，建議 Ubuntu 26.04 以啟用 PQC）"
fi

# -------------------- 2. Traditional TLS Certificate ------------------------
log "產生 Self-signed TLS 憑證（${CERT_DAYS} 天）..."
mkdir -p "${CERT_DIR}"
# 清理 CN 中的特殊字元，避免 openssl -subj 格式錯誤
SAN_DOMAIN="$(echo "${DOMAIN}" | sed -E 's/[^A-Za-z0-9._-]/_/g')"

# hostname 若為 IP 位址則用 IP SAN，否則 DNS SAN（同時附帶 localhost 與本機 IP）
SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
if echo "${SAN_DOMAIN}" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
  SAN_EXTENSION="subjectAltName=IP:${SAN_DOMAIN},IP:127.0.0.1,DNS:localhost"
elif [[ -n "${SERVER_IP}" ]]; then
  SAN_EXTENSION="subjectAltName=DNS:${SAN_DOMAIN},DNS:localhost,IP:127.0.0.1,IP:${SERVER_IP}"
else
  SAN_EXTENSION="subjectAltName=DNS:${SAN_DOMAIN},DNS:localhost,IP:127.0.0.1"
fi

if [[ ! -f "${CERT_DIR}/server.crt" ]]; then
  openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "${CERT_DIR}/server.key" \
    -out    "${CERT_DIR}/server.crt" \
    -days "${CERT_DAYS}" \
    -subj "/C=TW/ST=Taipei/L=Taipei/O=PQC-Nginx/OU=IT/CN=${SAN_DOMAIN}" \
    -addext "${SAN_EXTENSION}"
  chmod 600 "${CERT_DIR}/server.key"
  log "已建立 ${CERT_DIR}/server.crt 與 server.key"
else
  warn "憑證已存在，略過（${CERT_DIR}/server.crt）"
fi

# -------------------- 3. PQC Key Generation ------------------------
log "驗證 OpenSSL 3.x 原生 PQC 演算法支援..."
PQC_GENERATED=()
PQC_ALGORITHMS=(ML-KEM-512 ML-KEM-768 ML-KEM-1024 ML-DSA-44 ML-DSA-65 ML-DSA-87
                SLH-DSA-SHA2-128s SLH-DSA-SHA2-256s SLH-DSA-SHA2-512s)
for alg in "${PQC_ALGORITHMS[@]}"; do
  if openssl genpkey -algorithm "${alg}" -out "${CERT_DIR}/${alg}.pem" 2>/dev/null; then
    chmod 600 "${CERT_DIR}/${alg}.pem"
    log "  ✔ ${alg} 金鑰已產生 (${CERT_DIR}/${alg}.pem)"
    PQC_GENERATED+=("${alg}")
  else
    warn "  ℹ ${alg} 未支援於此 OpenSSL（已略過）"
  fi
done

# 檢查 TLS 1.3 Hybrid Key Exchange 支援（OpenSSL 3.5+：X25519MLKEM768）
HYBRID_CURVE=""
if openssl list -tls-groups 2>/dev/null | grep -qi "X25519MLKEM768"; then
  HYBRID_CURVE="X25519MLKEM768"
fi

if [[ -n "${HYBRID_CURVE}" ]]; then
  log "偵測到 Hybrid PQC 支援：${HYBRID_CURVE}（TLS 1.3 混合金鑰交換）"
  # 保留傳統群組作退路，避免不支援 PQC 的客戶端握手失敗
  SSL_EC_CURVE="${HYBRID_CURVE}:X25519:prime256v1:secp384r1"
else
  warn "此 OpenSSL 不支援 X25519MLKEM768（建議 Ubuntu 26.04），Nginx 將使用一般 TLS 1.3 ECDHE"
  SSL_EC_CURVE=""
fi

# -------------------- 4. Nginx Virtual-Host (HTTP+HTTPS) ------------------------
VHOST_CONF="${SITES_AVAILABLE}/${DOMAIN}.conf"
log "建立 Nginx Virtual-Host：${VHOST_CONF}"

# 確保 sites-available / sites-enabled 存在
mkdir -p "${SITES_AVAILABLE}" "${SITES_ENABLED}"

# 停用 nginx 預設 default site，避免與 PQC 站台搶占 port 80/443
if [[ "${DISABLE_DEFAULT}" == "1" ]] && [[ -L "${SITES_ENABLED}/default" ]]; then
  log "停用預設 nginx default site..."
  unlink "${SITES_ENABLED}/default"
fi

SSL_EC_LINE=""
if [[ -n "${SSL_EC_CURVE}" ]]; then
  SSL_EC_LINE="ssl_ecdh_curve ${SSL_EC_CURVE};"
fi

cat > "${VHOST_CONF}" <<EOF
# Managed by install_nginx_pqc_ubuntu26.sh
server {
    listen ${NGINX_PORT};
    server_name ${DOMAIN};
    root "${DOC_ROOT}";
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
}

server {
    listen ${HTTPS_PORT} ssl;
    http2 on;
    server_name ${DOMAIN};
    root "${DOC_ROOT}";
    index index.html;
    ssl_certificate     ${CERT_DIR}/server.crt;
    ssl_certificate_key ${CERT_DIR}/server.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ${SSL_EC_LINE}
    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

# 若為既有內容，避免覆蓋使用者的 index.html
if [[ -f "${DOC_ROOT}/index.html" ]]; then
  warn "${DOC_ROOT}/index.html 已存在，未覆蓋（請手動調整；新頁面不會被覆寫）"
else
  log "產生測試頁面（PQC 資訊）於 ${DOC_ROOT}/index.html"
  mkdir -p "${DOC_ROOT}"
  PQC_LIST_STR="${PQC_GENERATED[*]:-無}"
  cat > "${DOC_ROOT}/index.html" <<HTML
<!DOCTYPE html>
<html lang="zh-TW">
<head>
  <meta charset="UTF-8">
  <title>Ubuntu 26.04 + Nginx + PQC</title>
</head>
<body>
  <h1>Ubuntu 26.04 + Nginx + PQC 已就緒</h1>
  <p>Host: ${DOMAIN}</p>
  <p>OpenSSL: $(openssl version)</p>
  <p>Hybrid TLS Group: ${HYBRID_CURVE:-未支援}</p>
  <p>PQC 金鑰: ${PQC_LIST_STR}</p>
  <p>HTTP:  http://${DOMAIN}/</p>
  <p>HTTPS: https://${DOMAIN}/</p>
</body>
</html>
HTML
fi

# 啟用站台並檢查設定
ln -sf "${VHOST_CONF}" "${SITES_ENABLED}/${DOMAIN}.conf"
log "測試 Nginx 設定 (nginx -t)"
nginx -t

if [[ "${PQC_SKIP_NGINX_START:-0}" != "1" ]]; then
  log "重新載入 Nginx 服務..."
  systemctl enable nginx
  # reload 為零停機；首次安裝可能 reload 失敗，退而 restart
  systemctl reload nginx 2>/dev/null || systemctl restart nginx
  log "Nginx 已啟動（HTTP :${NGINX_PORT} / HTTPS :${HTTPS_PORT}）"
else
  warn "SKIP_NGINX_START=1，未啟動 Nginx（可手動執行 systemctl restart nginx）"
fi

# 視需要開啟 UFW 80/443（僅在 UFW 已啟用時放行）
if command -v ufw >/dev/null 2>&1 && [[ "${OPEN_UFW}" == "1" ]] && ufw status | grep -q "Status: active"; then
  log "開啟 UFW 埠 ${NGINX_PORT} 與 ${HTTPS_PORT}..."
  ufw allow "${NGINX_PORT}/tcp" comment "Nginx HTTP" >/dev/null 2>&1 || true
  ufw allow "${HTTPS_PORT}/tcp" comment "Nginx HTTPS" >/dev/null 2>&1 || true
fi

# 以實際握手驗證 Hybrid PQC 是否生效（僅在 Nginx 已啟動時）
VERIFY_RESULT="未驗證"
if [[ "${PQC_SKIP_NGINX_START:-0}" != "1" ]]; then
  if [[ -n "${HYBRID_CURVE}" ]]; then
    sleep 1
    VERIFY_RESULT="$(openssl s_client -connect "127.0.0.1:${HTTPS_PORT}" -groups "${HYBRID_CURVE}" </dev/null 2>/dev/null \
      | grep -i "Negotiated TLS1.3 group" | grep -i "${HYBRID_CURVE}" || true)"
    if [[ -n "${VERIFY_RESULT}" ]]; then
      log "✔ Hybrid PQC 驗證成功：${VERIFY_RESULT}"
    else
      warn "未能確認 Hybrid PQC 協商（請確認 Nginx 已啟動於 :${HTTPS_PORT}）"
    fi
  fi
fi

# -------------------- 5. Summary ------------------------
SERVER_IP="${SERVER_IP:-$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')}"
PQC_SUMMARY_LIST="${PQC_GENERATED[*]:-無}"

cat > "${SUMMARY_FILE}" <<EOF
============================================================
 Ubuntu 26.04 + Nginx + PQC 安裝完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Domain / Hostname : ${DOMAIN}
Server IP         : ${SERVER_IP}
OpenSSL Version   : $(openssl version)
HTTP URL          : http://${SERVER_IP}:${NGINX_PORT}/
HTTPS URL         : https://${SERVER_IP}:${HTTPS_PORT}/
TLS Cert / Key    : ${CERT_DIR}/server.crt | ${CERT_DIR}/server.key
Hybrid TLS Group  : ${HYBRID_CURVE:-未支援}
PQC Verify Result : ${VERIFY_RESULT:-未確認}
PQC Keys Generated: ${PQC_SUMMARY_LIST}
Nginx VHost Conf  : ${VHOST_CONF}
============================================================
EOF
chmod 600 "${SUMMARY_FILE}"

echo ""
cat "${SUMMARY_FILE}"
log "全部完成！可用以下指令手動驗證 Hybrid PQC 握手："
echo "  openssl s_client -connect 127.0.0.1:${HTTPS_PORT} -groups X25519MLKEM768 </dev/null 2>/dev/null | grep -i 'Negotiated TLS1.3 group'"

