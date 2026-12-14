#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + PostgreSQL Streaming Replication (Primary / Standby HA)
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Interactive wizard: Primary or Standby
#   - Primary: auto-generates strong `replicator` password, creates physical
#     replication slot, configures `postgresql.conf` + `pg_hba.conf` (scram-sha-256),
#     and prints a ready-to-paste 1-liner for the Standby server!
#   - Standby: safely stops PG, runs `pg_basebackup -R -S <slot>` from Primary,
#     and starts hot_standby automatically.
#
# Usage (Interactive):
#   chmod +x install_postgres_ha_ubuntu26.sh
#   sudo ./install_postgres_ha_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\n\033[1;32m[PG-HA]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_postgres_ha_ubuntu26.sh)"
fi

LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
SUMMARY_FILE="/root/postgres_ha_summary.txt"

echo "============================================================"
echo " Ubuntu 26.04 PostgreSQL 主從複寫 (Streaming Replication) 精靈"
echo " 本機 IP : ${LOCAL_IP}"
echo "============================================================"

# 1. Role Selection
ROLE="${PG_ROLE:-}"
while [[ -z "${ROLE}" ]]; do
  read -r -p "1) 此節點角色 [1=Primary 主庫 / 2=Standby 備庫] (預設 1): " r_in
  case "${r_in:-1}" in
    1|primary|PRIMARY|master) ROLE="primary" ;;
    2|standby|STANDBY|replica) ROLE="standby" ;;
    *) warn "請輸入 1 (Primary) 或 2 (Standby)" ;;
  esac
done

SLOT_NAME="${PG_SLOT:-standby_slot_1}"
REPL_USER="${PG_REPL_USER:-replicator}"
REPL_PASS="${PG_REPL_PASS:-}"
PEER_CIDR="${PG_ALLOW_CIDR:-}"
PRIMARY_IP="${PG_PRIMARY_IP:-}"

if [[ "${ROLE}" == "primary" ]]; then
  if [[ -z "${PEER_CIDR}" && -t 0 && -z "${PG_ROLE:-}" ]]; then
    DEFAULT_SUBNET="$(echo "${LOCAL_IP}" | awk -F. '{print $1"."$2"."$3".0/24"}')"
    read -r -p "2) 允許連線複寫的 Standby IP 或網段 (預設 ${DEFAULT_SUBNET}): " c_in
    PEER_CIDR="${c_in:-${DEFAULT_SUBNET}}"
  fi
  PEER_CIDR="${PEER_CIDR:-$(echo "${LOCAL_IP}" | awk -F. '{print $1"."$2"."$3".0/24"}')}"

  if [[ -z "${REPL_PASS}" ]]; then
    if [[ -t 0 && -z "${PG_ROLE:-}" ]]; then
      read -r -p "3) 複寫帳號 (${REPL_USER}) 密碼 (直接 Enter 自動產生強密碼): " p_in
      REPL_PASS="${p_in:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || echo 'PgRepl2026Strong')}"
    else
      REPL_PASS="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || echo 'PgRepl2026Strong')"
    fi
  fi
else
  while [[ -z "${PRIMARY_IP}" ]]; do
    read -r -p "2) Primary 主庫 IP 位址 (例如 172.16.32.24): " ip_in
    [[ "${ip_in}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && PRIMARY_IP="${ip_in}" || warn "IP 格式不正確"
  done
  while [[ -z "${REPL_PASS}" ]]; do
    read -r -p "3) 請輸入 Primary 產生的複寫帳號 (${REPL_USER}) 密碼: " p_in
    REPL_PASS="${p_in}"
  done
fi

# 2. Install PostgreSQL
log "1/4 安裝 Ubuntu 預設最新穩定版 PostgreSQL..."
apt-get update -y
apt-get install -y postgresql postgresql-contrib

# Detect installed major version dynamically (e.g., 16, 17, 18)
PG_VER="$(ls /etc/postgresql 2>/dev/null | sort -V | tail -n1)"
if [[ -z "${PG_VER}" ]]; then
  err "找不到已安裝的 PostgreSQL 設定目錄 (/etc/postgresql)"
fi
PG_CONF_DIR="/etc/postgresql/${PG_VER}/main"
PG_DATA_DIR="/var/lib/postgresql/${PG_VER}/main"
log "偵測到 PostgreSQL 版本: ${PG_VER} (資料目錄: ${PG_DATA_DIR})"

# UFW if active
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 5432/tcp comment "PostgreSQL" >/dev/null 2>&1 || true
fi

# 3. Configure Primary or Standby
if [[ "${ROLE}" == "primary" ]]; then
  log "2/4 設定 Primary 主庫 WAL 複寫參數與 pg_hba.conf..."
  mkdir -p "${PG_CONF_DIR}/conf.d"
  cat > "${PG_CONF_DIR}/conf.d/99-replication.conf" <<'EOF'
listen_addresses = '*'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
wal_keep_size = '512MB'
hot_standby = on
password_encryption = scram-sha-256
EOF
  chown postgres:postgres "${PG_CONF_DIR}/conf.d/99-replication.conf"

  HBA_RULE="host replication ${REPL_USER} ${PEER_CIDR} scram-sha-256"
  if ! grep -Fq "${HBA_RULE}" "${PG_CONF_DIR}/pg_hba.conf"; then
    echo "${HBA_RULE}" >> "${PG_CONF_DIR}/pg_hba.conf"
  fi

  systemctl enable postgresql
  systemctl restart postgresql

  log "3/4 建立複寫帳號 (${REPL_USER}) 與 Replication Slot (${SLOT_NAME})..."
  su - postgres -c "psql -v ON_ERROR_STOP=1" <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${REPL_USER}') THEN
    CREATE ROLE ${REPL_USER} WITH REPLICATION LOGIN PASSWORD '${REPL_PASS}';
  ELSE
    ALTER ROLE ${REPL_USER} WITH REPLICATION LOGIN PASSWORD '${REPL_PASS}';
  END IF;
END
\$\$;
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = '${SLOT_NAME}')
            THEN 'slot exists'
            ELSE (SELECT slot_name FROM pg_create_physical_replication_slot('${SLOT_NAME}'))
       END;
SQL

  STANDBY_CMD="sudo PG_ROLE=standby PG_PRIMARY_IP=${LOCAL_IP} PG_REPL_USER=${REPL_USER} PG_REPL_PASS=${REPL_PASS} PG_SLOT=${SLOT_NAME} ./install_postgres_ha_ubuntu26.sh"

  log "4/4 Primary 設定完成！"
  cat > "${SUMMARY_FILE}" <<EOF
============================================================
 PostgreSQL ${PG_VER} Primary 主庫設定完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Role              : PRIMARY
Local IP          : ${LOCAL_IP}:5432
Replication User  : ${REPL_USER}
Replication Pass  : ${REPL_PASS}
Replication Slot  : ${SLOT_NAME}
Allowed CIDR      : ${PEER_CIDR}
Verify Command    : sudo -u postgres psql -c "SELECT client_addr, state, sync_state FROM pg_stat_replication;"

[在 Standby 備庫直接貼上這一行完成同步]
${STANDBY_CMD}
============================================================
EOF
  chmod 600 "${SUMMARY_FILE}"
  echo ""
  cat "${SUMMARY_FILE}"
else
  log "2/4 停止本機 PostgreSQL 並清空舊資料目錄準備 pg_basebackup..."
  systemctl stop postgresql
  rm -rf "${PG_DATA_DIR:?}"/*

  log "3/4 從 Primary (${PRIMARY_IP}) 執行 pg_basebackup 建立 Hot Standby..."
  su - postgres -c "PGPASSWORD='${REPL_PASS}' pg_basebackup -h '${PRIMARY_IP}' -p 5432 -U '${REPL_USER}' -D '${PG_DATA_DIR}' -Fp -Xs -P -R -S '${SLOT_NAME}'"

  mkdir -p "${PG_CONF_DIR}/conf.d"
  cat > "${PG_CONF_DIR}/conf.d/99-standby.conf" <<'EOF'
listen_addresses = '*'
hot_standby = on
EOF
  chown postgres:postgres "${PG_CONF_DIR}/conf.d/99-standby.conf"

  systemctl enable postgresql
  systemctl start postgresql
  sleep 2

  IN_RECOVERY="$(su - postgres -c "psql -tAc 'SELECT pg_is_in_recovery();'" 2>/dev/null || echo 'unknown')"

  log "4/4 Standby 設定完成！"
  cat > "${SUMMARY_FILE}" <<EOF
============================================================
 PostgreSQL ${PG_VER} Standby 備庫設定完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Role              : STANDBY (Read-Only Hot Standby)
Primary IP        : ${PRIMARY_IP}:5432
Replication Slot  : ${SLOT_NAME}
pg_is_in_recovery : ${IN_RECOVERY} (t = 正常複寫中)
Promote Command   : sudo -u postgres pg_ctlcluster ${PG_VER} main promote
============================================================
EOF
  chmod 600 "${SUMMARY_FILE}"
  echo ""
  cat "${SUMMARY_FILE}"
fi
