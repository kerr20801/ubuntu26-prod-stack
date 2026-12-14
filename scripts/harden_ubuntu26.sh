#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 Production CIS / Security Baseline Hardening Script
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Timezone (Asia/Taipei) + Chrony NTP time synchronization
#   - OpenSSH Hardening drop-in (/etc/ssh/sshd_config.d/99-hardening.conf):
#       * Auto-enables Post-Quantum KEX (mlkem768x25519-sha256 / sntrup761x25519)
#       * Disables PermitRootLogin (prohibit-password or no)
#       * Only disables PasswordAuthentication IF an authorized_keys file exists
#         (prevents accidentally locking yourself out!)
#       * Validates with `sshd -t` before reloading
#   - Fail2Ban with sshd jail (maxretry=5, bantime=1h)
#   - Kernel network sysctl hardening (SYN cookies, rp_filter, disable redirects)
#   - Enables unattended-upgrades for automatic security patches
#   - Supports --dry-run to preview actions without modifying the system
#
# Usage:
#   chmod +x harden_ubuntu26.sh
#   sudo ./harden_ubuntu26.sh --dry-run
#   sudo ./harden_ubuntu26.sh
# Optional env overrides:
#   HARDEN_TZ=Asia/Taipei HARDEN_FORCE_NO_PASS=0 ./harden_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

DRY_RUN=0
for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN=1 ;;
    --help|-h)
      grep -E '^#' "$0" | grep -v '^#!' | sed -E 's/^# ?//'
      exit 0
      ;;
  esac
done

log()  { echo -e "\n\033[1;32m[HARDEN]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./harden_ubuntu26.sh)"
fi

TZ_NAME="${HARDEN_TZ:-Asia/Taipei}"
FORCE_NO_PASS="${HARDEN_FORCE_NO_PASS:-0}"
SUMMARY_FILE="/root/harden_ubuntu26_summary.txt"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  warn "目前為 --dry-run 預覽模式，不會修改任何系統檔案！"
fi

# Check whether any SSH authorized_keys exist so we NEVER lock out the operator
HAS_SSH_KEY=0
for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
  if [[ -f "${kf}" && -s "${kf}" ]]; then
    HAS_SSH_KEY=1
    break
  fi
done

DISABLE_PASS="no"
if [[ "${HAS_SSH_KEY}" -eq 1 || "${FORCE_NO_PASS}" == "1" ]]; then
  DISABLE_PASS="yes"
else
  warn "未偵測到任何 SSH authorized_keys！為防止把自己鎖在外面，本次將保留密碼登入（放好公鑰後再重跑即可自動關閉密碼登入）。"
fi

# Detect OpenSSH Post-Quantum KEX support
SSH_KEX_LINE=""
if ssh -Q kex 2>/dev/null | grep -q "mlkem768x25519-sha256"; then
  SSH_KEX_LINE="KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,curve25519-sha256"
elif ssh -Q kex 2>/dev/null | grep -q "sntrup761x25519-sha512"; then
  SSH_KEX_LINE="KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "  [DRY-RUN] 1. 設定時區 ${TZ_NAME} + 安裝 chrony NTP"
  echo "  [DRY-RUN] 2. 寫入 /etc/ssh/sshd_config.d/99-hardening.conf (禁用密碼登入=${DISABLE_PASS}, PQC KEX=${SSH_KEX_LINE:-預設})"
  echo "  [DRY-RUN] 3. 安裝並啟用 Fail2Ban (sshd jail: maxretry=5, bantime=1h)"
  echo "  [DRY-RUN] 4. 套用核心網路安全參數 (/etc/sysctl.d/99-security-hardening.conf)"
  echo "  [DRY-RUN] 5. 啟用 unattended-upgrades 自動安全更新"
  exit 0
fi

# 1. Timezone & Chrony NTP
log "1/5 設定時區 (${TZ_NAME}) 與安裝 Chrony NTP 校時..."
timedatectl set-timezone "${TZ_NAME}" || true
apt-get update -y
apt-get install -y chrony fail2ban unattended-upgrades apt-listchanges
systemctl enable --now chrony

# 2. OpenSSH Hardening (Drop-in + sshd -t safety check)
log "2/5 加固 OpenSSH 設定 (含 PQC 金鑰交換偵測與防鎖死保護)..."
mkdir -p /etc/ssh/sshd_config.d
SSH_DROPIN="/etc/ssh/sshd_config.d/99-hardening.conf"
PASS_AUTH_VAL=$([[ "${DISABLE_PASS}" == "yes" ]] && echo "no" || echo "yes")

cat > "${SSH_DROPIN}" <<EOF
# Managed by harden_ubuntu26.sh
PermitRootLogin prohibit-password
PasswordAuthentication ${PASS_AUTH_VAL}
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 4
LoginGraceTime 30
X11Forwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
${SSH_KEX_LINE}
EOF

if sshd -t; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  log "✔ sshd -t 語法檢查通過並已套用（PQC KEX: ${SSH_KEX_LINE:-預設}）"
else
  rm -f "${SSH_DROPIN}"
  err "sshd -t 檢查失敗，已自動還原移除 ${SSH_DROPIN} 以避免影響 SSH 連線！"
fi

# 3. Fail2Ban
log "3/5 設定 Fail2Ban (sshd 防暴力破解)..."
cat > /etc/fail2ban/jail.d/99-sshd-hardening.conf <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl enable fail2ban
systemctl restart fail2ban

# 4. Kernel Network Sysctl Hardening
log "4/5 套用核心網路安全參數 (/etc/sysctl.d/99-security-hardening.conf)..."
cat > /etc/sysctl.d/99-security-hardening.conf <<'EOF'
# Prevent IP spoofing
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
# Protect against SYN flood
net.ipv4.tcp_syncookies = 1
# Ignore ICMP redirects & source routing
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
# Restrict dmesg & kernel pointer exposure
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
EOF
sysctl --system >/dev/null

# 5. Unattended Security Upgrades
log "5/5 啟用自動安全更新 (unattended-upgrades)..."
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
systemctl enable --now unattended-upgrades

cat > "${SUMMARY_FILE}" <<EOF
============================================================
 Ubuntu 26.04 資安基線加固完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Timezone / NTP       : ${TZ_NAME} (chrony active)
SSH Password Auth    : ${PASS_AUTH_VAL} (偵測到 SSH 公鑰: $([[ "${HAS_SSH_KEY}" -eq 1 ]] && echo "是" || echo "否"))
SSH PQC KEX          : ${SSH_KEX_LINE:-系統預設}
Fail2Ban sshd Jail   : enabled (maxretry=5, bantime=1h)
Sysctl Hardening     : /etc/sysctl.d/99-security-hardening.conf
Auto Security Patch  : unattended-upgrades enabled
============================================================
EOF
chmod 600 "${SUMMARY_FILE}"
echo ""
cat "${SUMMARY_FILE}"
