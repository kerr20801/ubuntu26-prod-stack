#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 + Kubernetes Multi-Master HA Cluster One-Click Installer
# Target OS : Ubuntu 26.04 LTS (also compatible with Ubuntu 24.04)
# Features  :
#   - Disables swap, loads overlay/br_netfilter, sets K8s sysctl
#   - Installs containerd with SystemdCgroup = true
#   - Installs kubeadm, kubelet, kubectl from pkgs.k8s.io (apt-mark hold)
#   - Supports 3 interactive / env roles:
#       1) init   : First Control-Plane Master (kubeadm init --upload-certs + CNI)
#                   Saves ready-to-paste Master & Worker join commands!
#       2) master : Additional Control-Plane Master (joins existing HA cluster)
#       3) worker : Worker Node (joins existing cluster)
#
# Usage:
#   chmod +x install_k8s_ha_ubuntu26.sh
#   sudo ./install_k8s_ha_ubuntu26.sh
# Optional env overrides:
#   K8S_VERSION=v1.32 K8S_ROLE=init K8S_ENDPOINT=172.16.32.100:6443 K8S_CNI=calico
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\n\033[1;32m[K8S-HA]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "請使用 root 或 sudo 執行此腳本 (例如: sudo ./install_k8s_ha_ubuntu26.sh)"
fi

LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
K8S_VERSION="${K8S_VERSION:-v1.32}"
POD_CIDR="${K8S_POD_CIDR:-10.244.0.0/16}"
JOIN_FILE="/root/k8s_join_commands.txt"

echo "============================================================"
echo " Ubuntu 26.04 Kubernetes Multi-Master HA 一鍵安裝精靈"
echo " 本機 IP : ${LOCAL_IP} | 預設 K8s 分支 : ${K8S_VERSION}"
echo "============================================================"

# 1. Interactive Role Selection
ROLE="${K8S_ROLE:-}"
while [[ -z "${ROLE}" ]]; do
  read -r -p "1) 節點角色 [1=第1台Master(init) / 2=新增Master(master) / 3=Worker(worker)] (預設 1): " r_in
  case "${r_in:-1}" in
    1|init)   ROLE="init" ;;
    2|master) ROLE="master" ;;
    3|worker) ROLE="worker" ;;
    *) warn "請輸入 1、2 或 3" ;;
  esac
done

ENDPOINT="${K8S_ENDPOINT:-}"
CNI="${K8S_CNI:-}"
if [[ "${ROLE}" == "init" ]]; then
  if [[ -z "${ENDPOINT}" ]]; then
    read -r -p "2) Control-Plane Endpoint (HA VIP:Port，單機測試可直接 Enter 用 ${LOCAL_IP}:6443): " ep_in
    ENDPOINT="${ep_in:-${LOCAL_IP}:6443}"
  fi
  if [[ -z "${CNI}" ]]; then
    read -r -p "3) 網路外掛 CNI [1=Flannel(輕量) / 2=Calico(企業網路策略)] (預設 1): " c_in
    case "${c_in:-1}" in
      2|calico) CNI="calico" ;;
      *)        CNI="flannel" ;;
    esac
  fi
fi

# 2. System Preparation (Swap, Kernel Modules, Sysctl)
log "1/5 關閉 Swap、載入核心模組並套用網路參數..."
swapoff -a
sed -ri '/\sswap\s/s/^#?/#/' /etc/fstab

cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat > /etc/sysctl.d/99-kubernetes-cri.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

# 3. Install & Configure containerd (SystemdCgroup = true)
log "2/5 安裝 containerd 並啟用 SystemdCgroup..."
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gpg containerd

mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
systemctl enable containerd
systemctl restart containerd

# 4. Install kubeadm, kubelet, kubectl
log "3/5 加入 pkgs.k8s.io (${K8S_VERSION}) 並安裝 kubeadm / kubelet / kubectl..."
mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg

cat > /etc/apt/sources.list.d/kubernetes.list <<EOF
deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /
EOF

apt-get update -y
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable kubelet

# UFW ports if active
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "偵測到 UFW 已啟用，放行 K8s 必要埠..."
  ufw allow 10250/tcp comment "Kubelet API" >/dev/null 2>&1 || true
  ufw allow 8472/udp comment "Flannel VXLAN" >/dev/null 2>&1 || true
  if [[ "${ROLE}" == "init" || "${ROLE}" == "master" ]]; then
    ufw allow 6443/tcp comment "K8s API Server" >/dev/null 2>&1 || true
    ufw allow 2379:2380/tcp comment "etcd" >/dev/null 2>&1 || true
    ufw allow 10257/tcp comment "kube-controller-manager" >/dev/null 2>&1 || true
    ufw allow 10259/tcp comment "kube-scheduler" >/dev/null 2>&1 || true
  fi
fi

# 5. Execute Role Action
if [[ "${ROLE}" == "init" ]]; then
  log "4/5 初始化第 1 台 Control-Plane Master (Endpoint: ${ENDPOINT})..."
  CERT_KEY="$(kubeadm certs certificate-key)"
  kubeadm init \
    --control-plane-endpoint="${ENDPOINT}" \
    --upload-certs \
    --certificate-key="${CERT_KEY}" \
    --pod-network-cidr="${POD_CIDR}" \
    --apiserver-advertise-address="${LOCAL_IP}"

  # Configure kubeconfig for root and invoking sudo user
  mkdir -p /root/.kube
  cp -f /etc/kubernetes/admin.conf /root/.kube/config
  chmod 600 /root/.kube/config

  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    USER_HOME="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
    if [[ -n "${USER_HOME}" ]]; then
      mkdir -p "${USER_HOME}/.kube"
      cp -f /etc/kubernetes/admin.conf "${USER_HOME}/.kube/config"
      chown -R "${SUDO_USER}:${SUDO_USER}" "${USER_HOME}/.kube"
      chmod 600 "${USER_HOME}/.kube/config"
    fi
  fi

  log "5/5 安裝 CNI 網路外掛 (${CNI}) 並產出 Join 指令..."
  export KUBECONFIG=/etc/kubernetes/admin.conf
  if [[ "${CNI}" == "calico" ]]; then
    kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.29.1/manifests/calico.yaml
  else
    kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
  fi

  WORKER_JOIN="$(kubeadm token create --print-join-command)"
  MASTER_JOIN="${WORKER_JOIN} --control-plane --certificate-key ${CERT_KEY}"

  cat > "${JOIN_FILE}" <<EOF
============================================================
 Kubernetes HA Cluster 初始化完成 ($(date '+%Y-%m-%d %H:%M:%S'))
============================================================
Control-Plane Endpoint : ${ENDPOINT}
CNI Plugin             : ${CNI}
Pod CIDR               : ${POD_CIDR}

[新增第 2 / 3 台 Master 節點]
先在目標機跑完本腳本選 2 (master)，再執行：
sudo ${MASTER_JOIN}

[新增 Worker 節點]
先在目標機跑完本腳本選 3 (worker)，再執行：
sudo ${WORKER_JOIN}
============================================================
EOF
  chmod 600 "${JOIN_FILE}"
  echo ""
  cat "${JOIN_FILE}"
  log "完成！請執行 'kubectl get nodes -A' 檢查節點狀態。"
else
  log "4/5 與 5/5 基礎環境（containerd + kubeadm + kubelet + kubectl）已全部安裝就緒！"
  echo ""
  echo "============================================================"
  echo " 此節點 (${ROLE}) 已準備完成！請貼上第 1 台 Master 產出的 join 指令："
  if [[ "${ROLE}" == "master" ]]; then
    echo "   sudo kubeadm join <ENDPOINT> --token ... --control-plane --certificate-key ..."
  else
    echo "   sudo kubeadm join <ENDPOINT> --token ... --discovery-token-ca-cert-hash ..."
  fi
  echo "============================================================"
fi
