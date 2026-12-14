#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + Keepalived VIP HA One-Click Interactive Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Interactive wizard (Role MASTER/BACKUP, VIP, Interface, VRID, Auth Pass,
#     Unicast Peer IP, Health-check Service) + full env-var non-interactive mode
#   - Auto-generates strong 8-char VRRP auth_pass if omitted on MASTER
#   - Prevents VRID collision & Multicast blocking (optional Unicast mode)
#   - Enables net.ipv4.ip_nonlocal_bind=1
#   - Creates service health-check script (nginx / haproxy / custom / none)
#   - Prints a ready-to-paste one-liner for the BACKUP node upon MASTER completion
#
# Usage (Interactive):
#   chmod +x install_keepalived_ha_ubuntu26.sh
#   sudo ./install_keepalived_ha_ubuntu26.sh
#
# Usage (Non-Interactive / Backup one-liner):
#   sudo KA_ROLE=BACKUP KA_VIP=172.16.32.100/24 KA_VRID=62 KA_PASS=Ab3x9Kp2 \
#        KA_PEER_IP=172.16.32.24 KA_SERVICE=nginx ./install_keepalived_ha_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# -------------------- Helper Functions ------------------------
log()  { echo -e "\n\033[1;32m[KEEPALIVED-HA]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_keepalived_ha_ubuntu26.sh)"
fi

# Auto-detect primary NIC and local IP
DEFAULT_IFACE="$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}' || true)"
if [[ -z "${DEFAULT_IFACE}" ]]; then
  DEFAULT_IFACE="$(ip -o link show | awk -F': ' '$2 != "lo" {print $2; exit}' || echo 'eth0')"
fi
LOCAL_IP="$(ip -4 -o addr show dev "${DEFAULT_IFACE}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
LOCAL_CIDR="$(ip -4 -o addr show dev "${DEFAULT_IFACE}" 2>/dev/null | awk '{print $4}' | cut -d/ -f2 | head -n1 || echo '24')"
LOCAL_IP="${LOCAL_IP:-$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')}"
SUMMARY_FILE="/root/keepalived_ha_summary.txt"

echo "============================================================"
echo " Ubuntu 26.04 Keepalived VIP 高可用 (HA) 一鍵設定精靈"
echo "------------------------------------------------------------"
echo " 偵測本機主網卡 : ${DEFAULT_IFACE}"
echo " 偵測本機 IP    : ${LOCAL_IP}/${LOCAL_CIDR}"
echo "============================================================"

# -------------------- 1. Interactive / Env Prompts ------------------------
# 1.1 Role (MASTER or BACKUP)
ROLE="${KA_ROLE:-}"
while [[ -z "${ROLE}" ]]; do
  read -r -p "1) 此節點角色 [1=MASTER / 2=BACKUP] (預設 1): " r_in
  case "${r_in:-1}" in
    1|MASTER|master|M|m) ROLE="MASTER" ;;
    2|BACKUP|backup|B|b) ROLE="BACKUP" ;;
    *) warn "請輸入 1 (MASTER) 或 2 (BACKUP)" ;;
  esac
done
ROLE="${ROLE^^}"
if [[ "${ROLE}" != "MASTER" && "${ROLE}" != "BACKUP" ]]; then
  err "無效角色: ${ROLE}（僅支援 MASTER 或 BACKUP）"
fi

# 1.2 Priority
DEFAULT_PRIO=$([[ "${ROLE}" == "MASTER" ]] && echo "101" || echo "100")
PRIORITY="${KA_PRIORITY:-}"
if [[ -z "${PRIORITY}" ]]; then
  if [[ -t 0 && -z "${KA_ROLE:-}" ]]; then
    read -r -p "2) 節點權重 Priority (MASTER 需大於 BACKUP，預設 ${DEFAULT_PRIO}): " p_in
    PRIORITY="${p_in:-${DEFAULT_PRIO}}"
  else
    PRIORITY="${DEFAULT_PRIO}"
  fi
fi
if ! [[ "${PRIORITY}" =~ ^[0-9]+$ ]] || (( PRIORITY < 1 || PRIORITY > 254 )); then
  err "Priority 必須為 1~254 之間的整數（收到: ${PRIORITY}）"
fi

# 1.3 Network Interface
IFACE="${KA_IFACE:-}"
if [[ -z "${IFACE}" ]]; then
  if [[ -t 0 && -z "${KA_ROLE:-}" ]]; then
    read -r -p "3) VRRP 綁定網卡 Interface (預設 ${DEFAULT_IFACE}): " i_in
    IFACE="${i_in:-${DEFAULT_IFACE}}"
  else
    IFACE="${DEFAULT_IFACE}"
  fi
fi
if ! ip link show "${IFACE}" >/dev/null 2>&1; then
  err "找不到網卡介面: ${IFACE}"
fi

# 1.4 VIP (IP or IP/CIDR)
VIP="${KA_VIP:-}"
while [[ -z "${VIP}" ]]; do
  read -r -p "4) 虛擬漂移 IP (VIP，例如 172.16.32.100/${LOCAL_CIDR}): " v_in
  if [[ "${v_in}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]{1,2})?$ ]]; then
    VIP="${v_in}"
  else
    warn "VIP 格式不正確，請輸入如 172.16.32.100 或 172.16.32.100/24"
  fi
done
if [[ "${VIP}" != */* ]]; then
  VIP="${VIP}/${LOCAL_CIDR}"
fi
VIP_IP="${VIP%%/*}"

# 1.5 Virtual Router ID (1~255)
VRID="${KA_VRID:-}"
while [[ -z "${VRID}" ]]; do
  read -r -p "5) Virtual Router ID (1~255，同網段不同群組不可重複，建議自訂如 62): " vrid_in
  if [[ "${vrid_in}" =~ ^[0-9]+$ ]] && (( vrid_in >= 1 && vrid_in <= 255 )); then
    VRID="${vrid_in}"
  else
    warn "VRID 必須為 1~255 的整數（請避免與同網段其他 Keepalived 撞號）"
  fi
done

# 1.6 VRRP Auth Password (max 8 chars per Keepalived PASS spec)
AUTH_PASS="${KA_PASS:-}"
if [[ -z "${AUTH_PASS}" ]]; then
  if [[ "${ROLE}" == "MASTER" ]]; then
    read -r -p "6) VRRP 驗證密碼 (最多 8 碼；直接按 Enter 將自動產生強密碼): " pass_in
    if [[ -z "${pass_in}" ]]; then
      AUTH_PASS="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 8 || true)"
      log "已自動產生 8 碼 VRRP 密碼: ${AUTH_PASS}（請務必在 BACKUP 節點輸入相同密碼）"
    else
      AUTH_PASS="${pass_in:0:8}"
    fi
  else
    while [[ -z "${AUTH_PASS}" ]]; do
      read -r -p "6) 請輸入 MASTER 節點的 VRRP 驗證密碼 (最多 8 碼): " pass_in
      AUTH_PASS="${pass_in:0:8}"
    done
  fi
else
  AUTH_PASS="${AUTH_PASS:0:8}"
fi

# 1.7 Unicast Peer IP (Highly recommended for VMware / Cloud / VLANs blocking Multicast)
PEER_IP="${KA_PEER_IP:-}"
if [[ -z "${PEER_IP}" && -t 0 && -z "${KA_ROLE:-}" ]]; then
  read -r -p "7) 對端節點 IP (選填；填入則啟用 Unicast 避免內網擋 Multicast，留空用 Multicast): " peer_in
  if [[ -n "${peer_in}" ]]; then
    if [[ "${peer_in}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      PEER_IP="${peer_in}"
    else
      warn "對端 IP 格式無效 (${peer_in})，改用 Multicast 模式"
    fi
  fi
fi

# 1.8 Target Service to Health-Check
CHECK_SVC="${KA_SERVICE:-}"
if [[ -z "${CHECK_SVC}" ]]; then
  if [[ -t 0 && -z "${KA_ROLE:-}" ]]; then
    read -r -p "8) 健康檢查監控服務 [nginx / haproxy / none / 其他systemd服務名] (預設 nginx): " svc_in
    CHECK_SVC="${svc_in:-nginx}"
  else
    CHECK_SVC="nginx"
  fi
fi

# -------------------- 2. Install Keepalived & Kernel Tuning ------------------------
log "1/5 安裝 Keepalived 與調整核心參數 (ip_nonlocal_bind=1)..."
apt-get update -y
apt-get install -y keepalived

cat > /etc/sysctl.d/99-keepalived.conf <<'EOF'
net.ipv4.ip_nonlocal_bind=1
EOF
sysctl --system >/dev/null

# -------------------- 3. Health-Check Script ------------------------
mkdir -p /etc/keepalived
CHK_SCRIPT="/etc/keepalived/chk_${CHECK_SVC}.sh"
TRACK_BLOCK=""
VRRP_SCRIPT_BLOCK=""

if [[ "${CHECK_SVC}" != "none" ]]; then
  log "2/5 建立服務健康檢查腳本: ${CHK_SCRIPT}"
  cat > "${CHK_SCRIPT}" <<EOF
#!/usr/bin/env bash
systemctl is-active --quiet "${CHECK_SVC}"
EOF
  chmod 755 "${CHK_SCRIPT}"

  VRRP_SCRIPT_BLOCK="vrrp_script chk_${CHECK_SVC} {
    script \"${CHK_SCRIPT}\"
    interval 2
    weight -20
    fall 2
    rise 2
}"
  TRACK_BLOCK="    track_script {
        chk_${CHECK_SVC}
    }"
else
  log "2/5 健康檢查模式為 none，略過服務監控腳本"
fi

# -------------------- 4. Write /etc/keepalived/keepalived.conf ------------------------
log "3/5 寫入 /etc/keepalived/keepalived.conf..."
cp -n /etc/keepalived/keepalived.conf /etc/keepalived/keepalived.conf.orig 2>/dev/null || true

UNICAST_BLOCK=""
if [[ -n "${PEER_IP}" ]]; then
  UNICAST_BLOCK="    unicast_src_ip ${LOCAL_IP}
    unicast_peer {
        ${PEER_IP}
    }"
fi

ROUTER_ID="$(hostname -s 2>/dev/null || hostname)"

cat > /etc/keepalived/keepalived.conf <<EOF
! Managed by install_keepalived_ha_ubuntu26.sh
global_defs {
    router_id ${ROUTER_ID}
    script_user root
    enable_script_security
}

${VRRP_SCRIPT_BLOCK}

vrrp_instance VI_${VRID} {
    state ${ROLE}
    interface ${IFACE}
    virtual_router_id ${VRID}
    priority ${PRIORITY}
    advert_int 1
${UNICAST_BLOCK}

    authentication {
        auth_type PASS
        auth_pass ${AUTH_PASS}
    }

    virtual_ipaddress {
        ${VIP}
    }

${TRACK_BLOCK}
}
EOF
chmod 600 /etc/keepalived/keepalived.conf

# Validate config syntax before restart
log "4/5 驗證 Keepalived 設定檔語法並啟動服務..."
keepalived -t -f /etc/keepalived/keepalived.conf

# UFW VRRP rule if active
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "偵測到 UFW 已啟用，放行 VRRP 心跳封包..."
  if [[ -n "${PEER_IP}" ]]; then
    ufw allow in on "${IFACE}" from "${PEER_IP}" proto vrrp comment "Keepalived VRRP Unicast" >/dev/null 2>&1 || true
  else
    ufw allow in on "${IFACE}" to 224.0.0.18 proto vrrp comment "Keepalived VRRP Multicast" >/dev/null 2>&1 || true
  fi
fi

systemctl enable keepalived
systemctl restart keepalived
sleep 2

# -------------------- 5. Verify & Summary ------------------------
log "5/5 驗證 VIP 綁定與輸出設定總結"
VIP_BOUND="否 (BACKUP 待機中)"
if ip -4 addr show dev "${IFACE}" | grep -q "${VIP_IP}"; then
  VIP_BOUND="是 (目前由本機持有 ${VIP_IP})"
fi

BACKUP_CMD="sudo KA_ROLE=BACKUP KA_VIP=${VIP} KA_VRID=${VRID} KA_PASS=${AUTH_PASS} KA_SERVICE=${CHECK_SVC}"
if [[ -n "${PEER_IP}" ]]; then
  BACKUP_CMD="${BACKUP_CMD} KA_PEER_IP=${LOCAL_IP}"
fi
BACKUP_CMD="${BACKUP_CMD} ./install_keepalived_ha_ubuntu26.sh"

cat > "${SUMMARY_FILE}" <<EOF
============================================================
 Ubuntu 26.04 Keepalived HA 設定完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Role              : ${ROLE} (Priority: ${PRIORITY})
Local IP / IFace  : ${LOCAL_IP} / ${IFACE}
VIP               : ${VIP}
VIP 持有狀態      : ${VIP_BOUND}
Virtual Router ID : ${VRID}
VRRP Auth Pass    : ${AUTH_PASS}
Transport Mode    : $([[ -n "${PEER_IP}" ]] && echo "Unicast (Peer: ${PEER_IP})" || echo "Multicast (224.0.0.18)")
Health Check Svc  : ${CHECK_SVC}
Config Path       : /etc/keepalived/keepalived.conf
============================================================
EOF

if [[ "${ROLE}" == "MASTER" ]]; then
  cat >> "${SUMMARY_FILE}" <<EOF

[在 BACKUP 節點直接貼上這一行即可完成對齊安裝]
${BACKUP_CMD}
============================================================
EOF
fi
chmod 600 "${SUMMARY_FILE}"

echo ""
cat "${SUMMARY_FILE}"
log "故障轉移測試方式：在 MASTER 執行 'sudo systemctl stop ${CHECK_SVC}'，觀察 4~6 秒內 VIP 是否漂移到 BACKUP！"
