#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + Docker CE & Compose Production Hardened Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Official Docker CE + Docker Compose v2 + Buildx (with fallback to Ubuntu
#     docker.io if Docker apt repo codename is not yet published for 26.04)
#   - Production daemon.json: JSON log rotation (50m x 3, prevents disk full!),
#     overlay2 storage driver, live-restore, ICC/no-new-privileges ready
#   - Adds invoking sudo user to `docker` group automatically
#   - Optional Portainer CE HTTPS (:9443) deployment
#   - Optional weekly `docker system prune` systemd timer
#
# Usage:
#   chmod +x install_docker_prod_ubuntu26.sh
#   sudo ./install_docker_prod_ubuntu26.sh
# Optional env overrides:
#   DOCKER_INSTALL_PORTAINER=1 DOCKER_PRUNE_TIMER=1 ./install_docker_prod_ubuntu26.sh
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\n\033[1;32m[DOCKER-PROD]\033[0m $*"; }
warn() { echo -e "\n\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_docker_prod_ubuntu26.sh)"
fi

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}")"
SUMMARY_FILE="/root/docker_prod_summary.txt"

echo "============================================================"
echo " Ubuntu 26.04 Docker CE 生產環境防呆一鍵安裝"
echo " 本機 IP : ${SERVER_IP} | Ubuntu Codename : ${CODENAME}"
echo "============================================================"

INSTALL_PORTAINER="${DOCKER_INSTALL_PORTAINER:-}"
if [[ -z "${INSTALL_PORTAINER}" && -t 0 ]]; then
  read -r -p "1) 是否一併部署 Portainer CE 管理介面 (HTTPS :9443)? [y/N]: " p_in
  [[ "${p_in,,}" == "y" || "${p_in,,}" == "yes" ]] && INSTALL_PORTAINER="1" || INSTALL_PORTAINER="0"
fi
INSTALL_PORTAINER="${INSTALL_PORTAINER:-0}"

ENABLE_PRUNE="${DOCKER_PRUNE_TIMER:-}"
if [[ -z "${ENABLE_PRUNE}" && -t 0 ]]; then
  read -r -p "2) 是否啟用每週日凌晨自動清理閒置 Image 排程? [Y/n]: " pr_in
  [[ "${pr_in,,}" == "n" || "${pr_in,,}" == "no" ]] && ENABLE_PRUNE="0" || ENABLE_PRUNE="1"
fi
ENABLE_PRUNE="${ENABLE_PRUNE:-1}"

# 1. Install Docker CE (official repo with noble fallback for early 26.04)
log "1/5 安裝相依套件並加入 Docker 官方 APT 套件庫..."
apt-get update -y
apt-get install -y ca-certificates curl gnupg

mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
  | gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

ARCH="$(dpkg --print-architecture)"
REPO_CODENAME="${CODENAME}"
if ! curl -fsSI "https://download.docker.com/linux/ubuntu/dists/${CODENAME}/Release" >/dev/null 2>&1; then
  warn "Docker 官方尚未發佈 ${CODENAME} 專用庫，自動退回相容的 noble (24.04) 套件庫"
  REPO_CODENAME="noble"
fi

cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${REPO_CODENAME} stable
EOF

apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# 2. Production daemon.json (log rotation + live-restore)
log "2/5 寫入生產環境防呆設定 /etc/docker/daemon.json（防止 Log 塞爆硬碟）..."
mkdir -p /etc/docker
cp -n /etc/docker/daemon.json /etc/docker/daemon.json.orig 2>/dev/null || true

cat > /etc/docker/daemon.json <<'EOF'
{
  "storage-driver": "overlay2",
  "live-restore": true,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  },
  "default-ulimits": {
    "nofile": {
      "Name": "nofile",
      "Hard": 65536,
      "Soft": 65536
    }
  }
}
EOF

systemctl enable docker
systemctl restart docker

# 3. Add invoking user to docker group
TARGET_USER="${SUDO_USER:-}"
if [[ -n "${TARGET_USER}" && "${TARGET_USER}" != "root" ]]; then
  log "3/5 將使用者 ${TARGET_USER} 加入 docker 群組（重新登入後免 sudo 執行 docker）..."
  usermod -aG docker "${TARGET_USER}" || true
else
  log "3/5 以 root 直接執行，略過一般使用者群組設定"
fi

# 4. Optional Portainer CE
PORTAINER_URL="未安裝"
if [[ "${INSTALL_PORTAINER}" == "1" ]]; then
  log "4/5 部署 Portainer CE (HTTPS :9443)..."
  docker volume create portainer_data >/dev/null
  docker rm -f portainer >/dev/null 2>&1 || true
  docker run -d \
    -p 9443:9443 \
    --name portainer \
    --restart=always \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v portainer_data:/data \
    portainer/portainer-ce:lts >/dev/null
  PORTAINER_URL="https://${SERVER_IP}:9443"
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 9443/tcp comment "Portainer HTTPS" >/dev/null 2>&1 || true
  fi
else
  log "4/5 略過 Portainer 部署"
fi

# 5. Optional Weekly Image Prune Timer
if [[ "${ENABLE_PRUNE}" == "1" ]]; then
  log "5/5 設定每週日 04:00 自動清理 dangling images 排程..."
  cat > /etc/systemd/system/docker-prune.service <<'EOF'
[Unit]
Description=Prune unused Docker images and build cache (safe, keeps running containers & volumes)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/docker image prune -f
ExecStart=/usr/bin/docker builder prune -f --keep-storage=5GB
EOF

  cat > /etc/systemd/system/docker-prune.timer <<'EOF'
[Unit]
Description=Weekly safe Docker image/cache prune

[Timer]
OnCalendar=Sun *-*-* 04:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now docker-prune.timer
else
  log "5/5 略過自動清理排程"
fi

cat > "${SUMMARY_FILE}" <<EOF
============================================================
 Ubuntu 26.04 Docker CE 生產環境安裝完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Docker Version   : $(docker --version)
Compose Version  : $(docker compose version)
Log Rotation     : json-file (max-size=50m, max-file=3)
Live Restore     : enabled
Portainer CE     : ${PORTAINER_URL}
Weekly Prune     : $([[ "${ENABLE_PRUNE}" == "1" ]] && echo "已啟用 (docker-prune.timer)" || echo "未啟用")
============================================================
EOF
chmod 600 "${SUMMARY_FILE}"
echo ""
cat "${SUMMARY_FILE}"
