#!/usr/bin/env bash
# ==============================================================================
# ELK 9 (Elasticsearch 9 + Logstash 9 + Kibana 9) One-Click Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Official Elastic 9.x APT Repository (signed-by keyring)
#   - Self-signed Root CA + TLS/HTTPS for Elasticsearch (9200) & Kibana (5601)
#   - Automatic Kibana <-> Elasticsearch HTTPS wiring (Service Account Token)
#   - Automatic Logstash <-> Elasticsearch HTTPS output pipeline (Beats 5044, Syslog TCP+UDP 5514)
#   - Saves credentials to /root/elk9_credentials.txt (chmod 600)
#   - Installs a BASH update-checker (elk9-update-check.sh) with a daily systemd timer
#
# Usage:
#   chmod +x install_elk9_ubuntu26.sh
#   sudo ./install_elk9_ubuntu26.sh
# Optional env overrides:
#   sudo ELK_HOST_IP=192.168.1.50 ES_HEAP=4g LS_HEAP=2g ./install_elk9_ubuntu26.sh
#   ELK9_SKIP_AUTO_CHECK=1      # 跳過安裝自動檢查排程 (僅安裝 ELK)
#   ELK9_CHECK_INTERVAL=weekly  # 自動檢查頻率 (daily 或 weekly，預設 daily 03:00)
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# -------------------- Helper Functions --------------------
log()  { echo -e "\n\033[1;32m[ELK9]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

# -------------------- Root check FIRST, before anything with side effects --------------------
if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_elk9_ubuntu26.sh)"
fi

timedatectl set-timezone Asia/Taipei || warn "設定時區失敗，繼續安裝"

# -------------------- Configurable Defaults --------------------
SERVER_IP="${ELK_HOST_IP:-$(hostname -I | awk '{print $1}')}"
HOST_NAME="${ELK_HOSTNAME:-$(hostname -f 2>/dev/null || hostname)}"
CERT_DAYS="${CERT_DAYS:-3650}"
CRED_FILE="/root/elk9_credentials.txt"

if [[ -z "${SERVER_IP}" ]]; then
  SERVER_IP="127.0.0.1"
  warn "無法自動偵測主機 IP，暫用 127.0.0.1（可透過 ELK_HOST_IP=... 指定）"
fi

log "系統資訊檢查"
echo "  OS        : $(. /etc/os-release && echo "${PRETTY_NAME}")"
echo "  Hostname  : ${HOST_NAME}"
echo "  Server IP : ${SERVER_IP}"

TOTAL_MEM_MB=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
if (( TOTAL_MEM_MB < 3800 )); then
  warn "偵測到記憶體僅 ${TOTAL_MEM_MB} MB，ELK 9 單機建議至少 4GB~8GB RAM。"
fi

# -------------------- Dynamic heap sizing (was: hardcoded 2g/1g regardless of RAM) --------------------
if [[ -z "${ES_HEAP:-}" ]]; then
  ES_HEAP_MB=$(( TOTAL_MEM_MB / 2 ))
  (( ES_HEAP_MB > 4096 )) && ES_HEAP_MB=4096
  (( ES_HEAP_MB < 512 )) && ES_HEAP_MB=512
  ES_HEAP="${ES_HEAP_MB}m"
fi
if [[ -z "${LS_HEAP:-}" ]]; then
  LS_HEAP_MB=$(( TOTAL_MEM_MB / 4 ))
  (( LS_HEAP_MB > 2048 )) && LS_HEAP_MB=2048
  (( LS_HEAP_MB < 256 )) && LS_HEAP_MB=256
  LS_HEAP="${LS_HEAP_MB}m"
fi
echo "  ES Heap   : ${ES_HEAP} | LS Heap: ${LS_HEAP}  (依實際 RAM ${TOTAL_MEM_MB}MB 自動計算，可用 ES_HEAP=/LS_HEAP= 覆蓋)"

# -------------------- Dynamic startup timeout (was: fixed 90s, too tight on cold/low-RAM boxes) --------------------
if (( TOTAL_MEM_MB < 4000 )); then
  WAIT_TRIES=150   # 150 * 2s = 300s
else
  WAIT_TRIES=90    # 90 * 2s = 180s
fi

# -------------------- 1. System Tuning & Prerequisites --------------------
log "1/10 安裝相依套件與調整系統核心參數 (vm.max_map_count)"
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gnupg openssl jq

cat > /etc/sysctl.d/99-elk9.conf <<'EOF'
vm.max_map_count=262144
EOF
sysctl --system >/dev/null

# -------------------- 2. Add Elastic 9.x APT Repository --------------------
log "2/10 加入 Elastic 9.x 官方 APT 套件庫"
mkdir -p /usr/share/keyrings
curl -fsSL https://artifacts.elastic.co/GPG-KEY-elasticsearch \
  | gpg --batch --yes --dearmor -o /usr/share/keyrings/elasticsearch-keyring.gpg
chmod 644 /usr/share/keyrings/elasticsearch-keyring.gpg

cat > /etc/apt/sources.list.d/elastic-9.x.list <<'EOF'
deb [signed-by=/usr/share/keyrings/elasticsearch-keyring.gpg] https://artifacts.elastic.co/packages/9.x/apt stable main
EOF

apt-get update -y

# -------------------- 3. Install Elasticsearch, Kibana, Logstash 9 --------------------
log "3/10 安裝 Elasticsearch 9、Kibana 9、Logstash 9（視網速約需 2~5 分鐘）"
apt-get install -y elasticsearch kibana logstash

# -------------------- 3.5 Open firewall BEFORE starting services (was: opened only after everything else, so clients get refused during the whole startup window) --------------------
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "3.5/10 偵測到 UFW 防火牆已啟用，提前放行 5601(Kibana)、9200(ES)、5044(Beats)、5514(Syslog TCP+UDP)"
  ufw allow 5601/tcp comment "Kibana HTTPS" >/dev/null
  ufw allow 9200/tcp comment "Elasticsearch HTTPS" >/dev/null
  ufw allow 5044/tcp comment "Logstash Beats" >/dev/null
  ufw allow 5514/tcp comment "Logstash Syslog TCP" >/dev/null
  ufw allow 5514/udp comment "Logstash Syslog UDP" >/dev/null
fi

# -------------------- 4. Generate Self-Signed CA & TLS Certificates --------------------
log "4/10 產生自簽 Root CA 與 Elasticsearch / Kibana TLS 憑證"
CERT_TMP=$(mktemp -d)
trap 'rm -rf "${CERT_TMP}"' EXIT

# 4.1 Root CA
openssl genrsa -out "${CERT_TMP}/ca.key" 4096 2>/dev/null
openssl req -x509 -new -nodes -key "${CERT_TMP}/ca.key" -sha256 -days "${CERT_DAYS}" \
  -subj "/CN=ELK9-Internal-Root-CA/O=ELK9-Local" \
  -out "${CERT_TMP}/ca.crt"

# Shared SAN extension config
cat > "${CERT_TMP}/san.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${HOST_NAME}
O  = ELK9-Local

[v3_req]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = localhost
DNS.2 = ${HOST_NAME}
IP.1  = 127.0.0.1
IP.2  = ${SERVER_IP}
EOF

# 4.2 Elasticsearch cert signed by CA
openssl genrsa -out "${CERT_TMP}/es.key" 2048 2>/dev/null
openssl req -new -key "${CERT_TMP}/es.key" -config "${CERT_TMP}/san.cnf" -out "${CERT_TMP}/es.csr"
openssl x509 -req -in "${CERT_TMP}/es.csr" -CA "${CERT_TMP}/ca.crt" -CAkey "${CERT_TMP}/ca.key" \
  -CAcreateserial -out "${CERT_TMP}/es.crt" -days "${CERT_DAYS}" -sha256 \
  -extensions v3_req -extfile "${CERT_TMP}/san.cnf" 2>/dev/null

# 4.3 Kibana cert signed by CA
openssl genrsa -out "${CERT_TMP}/kibana.key" 2048 2>/dev/null
openssl req -new -key "${CERT_TMP}/kibana.key" -config "${CERT_TMP}/san.cnf" -out "${CERT_TMP}/kibana.csr"
openssl x509 -req -in "${CERT_TMP}/kibana.csr" -CA "${CERT_TMP}/ca.crt" -CAkey "${CERT_TMP}/ca.key" \
  -CAcreateserial -out "${CERT_TMP}/kibana.crt" -days "${CERT_DAYS}" -sha256 \
  -extensions v3_req -extfile "${CERT_TMP}/san.cnf" 2>/dev/null

# Distribute certs with strict permissions
mkdir -p /etc/elasticsearch/certs /etc/kibana/certs /etc/logstash/certs

cp "${CERT_TMP}/ca.crt" "${CERT_TMP}/es.crt" "${CERT_TMP}/es.key" /etc/elasticsearch/certs/
chown -R root:elasticsearch /etc/elasticsearch/certs
chmod 750 /etc/elasticsearch/certs
chmod 640 /etc/elasticsearch/certs/ca.crt /etc/elasticsearch/certs/es.crt /etc/elasticsearch/certs/es.key

cp "${CERT_TMP}/ca.crt" "${CERT_TMP}/kibana.crt" "${CERT_TMP}/kibana.key" /etc/kibana/certs/
chown -R root:kibana /etc/kibana/certs
chmod 750 /etc/kibana/certs
chmod 640 /etc/kibana/certs/ca.crt /etc/kibana/certs/kibana.crt /etc/kibana/certs/kibana.key

cp "${CERT_TMP}/ca.crt" /etc/logstash/certs/ca.crt
chown -R root:logstash /etc/logstash/certs
chmod 750 /etc/logstash/certs
chmod 640 /etc/logstash/certs/ca.crt

# -------------------- 5. Configure & Start Elasticsearch 9 --------------------
log "5/10 設定並啟動 Elasticsearch 9 (HTTPS + TLS Transport)"
cp -n /etc/elasticsearch/elasticsearch.yml /etc/elasticsearch/elasticsearch.yml.orig 2>/dev/null || true

cat > /etc/elasticsearch/elasticsearch.yml <<EOF
cluster.name: elk9-cluster
node.name: ${HOST_NAME}
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch

network.host: 0.0.0.0
http.port: 9200
discovery.type: single-node

xpack.security.enabled: true

xpack.security.http.ssl:
  enabled: true
  key: certs/es.key
  certificate: certs/es.crt
  certificate_authorities: [ "certs/ca.crt" ]

xpack.security.transport.ssl:
  enabled: true
  verification_mode: certificate
  key: certs/es.key
  certificate: certs/es.crt
  certificate_authorities: [ "certs/ca.crt" ]
EOF
chown root:elasticsearch /etc/elasticsearch/elasticsearch.yml
chmod 660 /etc/elasticsearch/elasticsearch.yml

mkdir -p /etc/elasticsearch/jvm.options.d
cat > /etc/elasticsearch/jvm.options.d/99-heap.options <<EOF
-Xms${ES_HEAP}
-Xmx${ES_HEAP}
EOF

systemctl daemon-reload
systemctl enable elasticsearch.service
systemctl restart elasticsearch.service

log "等待 Elasticsearch 9 啟動完成 (https://127.0.0.1:9200，最長等待 $((WAIT_TRIES*2)) 秒)..."
ES_READY=0
for i in $(seq 1 "${WAIT_TRIES}"); do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --cacert /etc/elasticsearch/certs/ca.crt https://127.0.0.1:9200 || true)
  if [[ "${HTTP_CODE}" == "401" || "${HTTP_CODE}" == "200" ]]; then
    ES_READY=1
    break
  fi
  if (( i % 10 == 0 )); then
    log "仍在等待 ES 啟動...（已等待 $((i*2)) 秒 / 最長 $((WAIT_TRIES*2)) 秒）"
  fi
  sleep 2
done
if [[ "${ES_READY}" -ne 1 ]]; then
  err "Elasticsearch 9 啟動逾時，請執行 'journalctl -u elasticsearch -n 80' 檢查日誌。"
fi

# -------------------- 6. Reset elastic Password & Create Kibana Service Token --------------------
log "6/10 重設 elastic 超級管理員密碼並建立 Kibana Service Account Token"
ELASTIC_PASSWORD=$(/usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -b \
  | awk -F': ' '/New value:/{print $2}' | tail -n1 | tr -d '\r\n')
if [[ -z "${ELASTIC_PASSWORD}" ]]; then
  err "無法取得 elastic 密碼，請手動檢查 elasticsearch-reset-password 輸出。"
fi

TOKEN_NAME="kibana-auto-$(date +%Y%m%d%H%M%S)"
KIBANA_TOKEN=""
for i in $(seq 1 5); do
  KIBANA_TOKEN=$(curl -fsS -X POST --cacert /etc/elasticsearch/certs/ca.crt \
    -u "elastic:${ELASTIC_PASSWORD}" \
    "https://127.0.0.1:9200/_security/service/elastic/kibana/credential/token/${TOKEN_NAME}" \
    2>/dev/null | jq -r '.token.value // empty' | tr -d '\r\n' || true)
  [[ -n "${KIBANA_TOKEN}" ]] && break
  warn "建立 Kibana service account token 失敗，3 秒後重試（${i}/5）"
  sleep 3
done
if [[ -z "${KIBANA_TOKEN}" ]]; then
  err "無法透過 ES API 建立 Kibana service account token。"
fi

# -------------------- 7. Configure & Start Kibana 9 (HTTPS + ES Wired) --------------------
log "7/10 設定並啟動 Kibana 9（HTTPS 加密並自動串接 Elasticsearch）"
cp -n /etc/kibana/kibana.yml /etc/kibana/kibana.yml.orig 2>/dev/null || true

KEY_SEC=$(openssl rand -hex 32)
KEY_ESO=$(openssl rand -hex 32)
KEY_RPT=$(openssl rand -hex 32)

cat > /etc/kibana/kibana.yml <<EOF
server.port: 5601
server.host: "0.0.0.0"
server.publicBaseUrl: "https://${SERVER_IP}:5601"

server.ssl.enabled: true
server.ssl.certificate: /etc/kibana/certs/kibana.crt
server.ssl.key: /etc/kibana/certs/kibana.key

elasticsearch.hosts: ["https://127.0.0.1:9200"]
elasticsearch.serviceAccountToken: "${KIBANA_TOKEN}"
elasticsearch.ssl.certificateAuthorities: [ "/etc/kibana/certs/ca.crt" ]
elasticsearch.ssl.verificationMode: certificate

xpack.security.encryptionKey: "${KEY_SEC}"
xpack.encryptedSavedObjects.encryptionKey: "${KEY_ESO}"
xpack.reporting.encryptionKey: "${KEY_RPT}"

logging:
  appenders:
    file:
      type: file
      fileName: /var/log/kibana/kibana.log
      layout:
        type: json
  root:
    appenders: [default, file]
EOF
chown root:kibana /etc/kibana/kibana.yml
chmod 640 /etc/kibana/kibana.yml
mkdir -p /var/log/kibana
chown -R kibana:kibana /var/log/kibana

systemctl enable kibana.service
systemctl restart kibana.service

# -------------------- 8. Configure & Start Logstash 9 (HTTPS -> ES) --------------------
log "8/10 設定並啟動 Logstash 9（Beats 5044 / Syslog TCP+UDP 5514 -> ES HTTPS）"
if [[ -f /etc/logstash/jvm.options ]]; then
  sed -i -E "s/^-Xms.*/-Xms${LS_HEAP}/; s/^-Xmx.*/-Xmx${LS_HEAP}/" /etc/logstash/jvm.options
fi

mkdir -p /etc/logstash/conf.d
cat > /etc/logstash/conf.d/01-elk9-default.conf <<EOF
input {
  beats {
    port => 5044
  }
  # syslog plugin 本身已同時監聽 TCP + UDP 5514（切勿重複宣告 udp 5514 以免 port 衝突）
  syslog {
    port => 5514
  }
}

output {
  elasticsearch {
    hosts => ["https://127.0.0.1:9200"]
    user => "elastic"
    password => "${ELASTIC_PASSWORD}"
    ssl_enabled => true
    ssl_certificate_authorities => ["/etc/logstash/certs/ca.crt"]
    index => "logstash-%{+YYYY.MM.dd}"
  }
}
EOF
chown root:logstash /etc/logstash/conf.d/01-elk9-default.conf
chmod 640 /etc/logstash/conf.d/01-elk9-default.conf

systemctl enable logstash.service
systemctl restart logstash.service

log "等待 Logstash 9 啟動完成（檢查本機 monitoring API :9600，最長 $((WAIT_TRIES*2)) 秒)..."
LS_READY=0
for i in $(seq 1 "${WAIT_TRIES}"); do
  LS_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:9600 || true)
  if [[ "${LS_CODE}" == "200" ]]; then
    LS_READY=1
    break
  fi
  if ! systemctl is-active --quiet logstash.service; then
    warn "logstash.service 已不是 active 狀態，提前中止等待，請檢查 journalctl -u logstash -n 80"
    break
  fi
  sleep 2
done
if [[ "${LS_READY}" -ne 1 ]]; then
  warn "Logstash 9 在等待時間內未回應 :9600（但不中止腳本，可能仍在暖機）。請稍後執行 'journalctl -u logstash -n 80' 或 'systemctl status logstash' 確認。"
fi

# Wait for Kibana to initialize
log "9/10 等待 Kibana 9 就緒 (https://${SERVER_IP}:5601，最長 $((WAIT_TRIES*2)) 秒)..."
KB_READY=0
for i in $(seq 1 "${WAIT_TRIES}"); do
  KB_CODE=$(curl -s -o /dev/null -w "%{http_code}" --cacert /etc/kibana/certs/ca.crt https://127.0.0.1:5601/api/status || true)
  if [[ "${KB_CODE}" == "200" || "${KB_CODE}" == "401" || "${KB_CODE}" == "302" ]]; then
    KB_READY=1
    break
  fi
  sleep 2
done

# Verify ES health
ES_HEALTH=$(curl -s --cacert /etc/elasticsearch/certs/ca.crt -u "elastic:${ELASTIC_PASSWORD}" https://127.0.0.1:9200/_cluster/health | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")

# Save credentials
cat > "${CRED_FILE}" <<EOF
============================================================
 ELK 9 安裝完成資訊 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Kibana URL       : https://${SERVER_IP}:5601
Elasticsearch URL: https://${SERVER_IP}:9200
Username         : elastic
Password         : ${ELASTIC_PASSWORD}
Kibana Token     : ${KIBANA_TOKEN}
Root CA Cert     : /etc/elasticsearch/certs/ca.crt
Logstash Inputs  : Beats TCP/5044, Syslog TCP+UDP/5514
ES Cluster Status: ${ES_HEALTH}
============================================================
EOF
chmod 600 "${CRED_FILE}"

echo ""
cat "${CRED_FILE}"
if [[ "${KB_READY}" -ne 1 ]]; then
  warn "Kibana 仍在初始化中，請稍候 30 秒再開啟 https://${SERVER_IP}:5601 或查看 journalctl -u kibana -f"
else
  log "全部服務已就緒！瀏覽器開啟 https://${SERVER_IP}:5601 並使用上方 elastic 帳號登入（自簽憑證請點選繼續前往）。"
fi
# -------------------- 10. ELK Update Checker (自主檢查更新 BASH) ------------------------
log "10/10 安裝 ELK 自主更新檢查腳本 (elk9-update-check.sh) 與 systemd 排程"

cat > /usr/local/bin/elk9-update-check.sh <<'CHECK_EOF'
#!/usr/bin/env bash
# ==============================================================================
# elk9-update-check.sh - ELK 9 更新自主檢查工具 (由 install_elk9_ubuntu26.sh 安裝)
#
# 功能:
#   檢查 elasticsearch / kibana / logstash 目前安裝版本與 9.x APT 官方套件庫之間的差異。
#
# 用法:
#   sudo elk9-update-check.sh              僅檢查 (預設; 回傳 0=已是最新, 1=有可更新)
#   sudo elk9-update-check.sh --apply      檢查並套用可用更新 (需 root, apt-get upgrade -y)
#   sudo elk9-update-check.sh --quiet      僅在有更新時輸出 (適合排程用)
#   sudo elk9-update-check.sh --skip-update 略過 apt-get update (離線/快速檢查模式)
#   sudo elk9-update-check.sh --help       顯示說明
#
# 環境變數:
#   ELK9_SKIP_UPDATE=1   跳過 apt-get update (離線環境請設定, 僅比對本機快取)
#
# 日誌: /var/log/elk9-update-check.log
# ==============================================================================
set -euo pipefail

LOG_FILE="/var/log/elk9-update-check.log"
PACKAGES=(elasticsearch kibana logstash)

SKIP_UPDATE="${ELK9_SKIP_UPDATE:-0}"
APPLY=0
QUIET=0

for arg in "$@"; do
  case "${arg}" in
    --apply)      APPLY=1 ;;
    --quiet)      QUIET=1 ;;
    --skip-update) SKIP_UPDATE=1 ;;
    --help|-h)
      grep -E '^#' "$0" | grep -v '^#!' | sed -E 's/^# ?//'
      exit 0
      ;;
    *)
      echo "[elk9-check] 未知參數: ${arg}" >&2
      exit 2
      ;;
  esac
done

if [[ "${APPLY}" -eq 1 ]] && [[ "${EUID}" -ne 0 ]]; then
  echo "[elk9-check] 錯誤: --apply 需要 root 權限 (例如: sudo elk9-update-check.sh --apply)" >&2
  exit 3
fi

# 預設會先重新整理 apt 套件庫 (失敗也視為可繼續檢查); 離線環境可用 --skip-update
if [[ "${SKIP_UPDATE}" -ne 1 ]]; then
  apt-get update -y >/dev/null 2>&1 || true
fi

UPDATES_FOUND=0
RESULT_LINES=()

for pkg in "${PACKAGES[@]}"; do
  INSTALLED="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
  CANDIDATE="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2}')"
  [[ -z "${CANDIDATE}" ]] && CANDIDATE="(無候選版本)"

  if [[ -z "${INSTALLED}" ]]; then
    STATUS="未安裝 (可用版本: ${CANDIDATE})"
    UPDATES_FOUND=1
  elif [[ "${INSTALLED}" != "${CANDIDATE}" && "${CANDIDATE}" != "(無候選版本)" ]]; then
    STATUS="可更新 (${INSTALLED} -> ${CANDIDATE})"
    UPDATES_FOUND=1
  else
    STATUS="已是最新 (${INSTALLED})"
  fi

  RESULT_LINES+=("${pkg}: ${STATUS}")
  if [[ "${QUIET}" -ne 1 ]]; then
    echo "[elk9-check] ${pkg}: ${STATUS}"
  fi
done

SUMMARY="$(date '+%Y-%m-%d %H:%M:%S') | ${RESULT_LINES[*]}"
# 僅在日誌目錄存在時寫入 (真實 Ubuntu 環境應已存在 /var/log)
if [[ -d "$(dirname "${LOG_FILE}")" ]] 2>/dev/null; then
  echo "${SUMMARY}" >> "${LOG_FILE}"
fi

if [[ "${APPLY}" -eq 1 ]] && [[ "${UPDATES_FOUND}" -eq 1 ]]; then
  echo "[elk9-check] 套用更新中 (apt-get install --only-upgrade -y ${PACKAGES[*]})..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install --only-upgrade -y "${PACKAGES[@]}"
  echo "[elk9-check] 更新完成：請確認 Elasticsearch/Kibana/Logstash 服務狀態"
  # 套用完成後重查一次
  UPDATES_FOUND=0
  for pkg in "${PACKAGES[@]}"; do
    INSTALLED="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
    CANDIDATE="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2}')"
    if [[ -z "${INSTALLED}" || ( -n "${CANDIDATE}" && "${INSTALLED}" != "${CANDIDATE}" ) ]]; then
      UPDATES_FOUND=1
    fi
  done
fi

if [[ "${UPDATES_FOUND}" -eq 1 ]]; then
  if [[ "${QUIET}" -eq 1 ]]; then
    echo "[elk9-check] 檢查完成：有 ELK 套件可更新，請執行 'elk9-update-check.sh --apply' 或查看 ${LOG_FILE}" >&2
  fi
  exit 1
fi

if [[ "${QUIET}" -ne 1 ]]; then
  echo "[elk9-check] 所有套件皆為最新版本。"
fi
exit 0
CHECK_EOF

chmod +x /usr/local/bin/elk9-update-check.sh

# ---- 10.1 定期排程 (可用 ELK9_SKIP_AUTO_CHECK=1 跳過；ELK9_CHECK_INTERVAL=daily|weekly) ----
if [[ "${ELK9_SKIP_AUTO_CHECK:-0}" -ne 1 ]]; then
  CHECK_INTERVAL="${ELK9_CHECK_INTERVAL:-daily}"
  if [[ "${CHECK_INTERVAL}" == "weekly" ]]; then
    TIMER_CALENDAR="Mon *-*-* 03:00:00"
  else
    TIMER_CALENDAR="*-*-* 03:00:00"
  fi
  log "設定自動檢查排程 (elk9-update-check.timer, ${CHECK_INTERVAL}: ${TIMER_CALENDAR})..."

  cat > /etc/systemd/system/elk9-update-check.service <<'SVC_EOF'
[Unit]
Description=ELK 9 更新檢查服務 (自主檢查是否有 ELK 可更新)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
SuccessExitStatus=0 1
ExecStart=/usr/local/bin/elk9-update-check.sh --quiet
SVC_EOF

  cat > /etc/systemd/system/elk9-update-check.timer <<TIMER_EOF
[Unit]
Description=ELK 9 自動檢查更新 (${CHECK_INTERVAL})

[Timer]
OnCalendar=${TIMER_CALENDAR}
Persistent=true

[Install]
WantedBy=timers.target
TIMER_EOF

  systemctl daemon-reload
  systemctl enable --now elk9-update-check.timer

  log "自動檢查排程已啟用：elk9-update-check.timer（${TIMER_CALENDAR}，記錄於 /var/log/elk9-update-check.log）"
else
  warn "ELK9_SKIP_AUTO_CHECK=1，跳過自動檢查排程安裝"
fi

log "10/10 更新檢查工具已安裝：elk9-update-check.sh（預設每日檢查，可用 --apply 套用更新）"
