#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 26.04 Production Stack — Interactive Deployment & Hardening Menu
# Usage:
#   chmod +x menu.sh scripts/*.sh
#   sudo ./menu.sh
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo -e "\033[1;33m[WARN]\033[0m 建議使用 sudo ./menu.sh 執行（多數安裝與加固項目需要 root 權限）。"
fi

run_script() {
  local script="$1"
  shift || true
  local full="${SCRIPT_DIR}/${script}"
  if [[ ! -f "$full" ]]; then
    echo -e "\033[1;31m[ERR]\033[0m 找不到腳本：$full"
    return 1
  fi
  chmod +x "$full"
  echo -e "\n\033[1;36m>>> 執行：${script} $*\033[0m\n"
  "$full" "$@"
}

while true; do
  echo ""
  echo "======================================================================"
  echo "  Ubuntu 26.04 LTS Production Stack — 一鍵部署與資安加固選單"
  echo "======================================================================"
  echo "  [1] 資安基線加固 (CIS / OpenSSH PQC / Fail2Ban) — 預演 (--dry-run)"
  echo "  [2] 資安基線加固 (CIS / OpenSSH PQC / Fail2Ban) — 正式套用"
  echo "  [3] Nginx + 後量子加密 PQC (OpenSSL 3.5+ X25519MLKEM768)"
  echo "  [4] HAProxy (L4/L7 + TLS/PQC + Stats Dashboard)"
  echo "  [5] Keepalived VIP HA (主備高可用虛擬 IP)"
  echo "  [6] Docker CE & Compose (Production Hardened)"
  echo "  [7] Kubernetes Multi-Master HA Cluster"
  echo "  [8] PostgreSQL Streaming Replication (Primary / Standby HA)"
  echo "  [9] ELK 9 Stack (Elasticsearch 9 + Logstash 9 + Kibana 9)"
  echo " [10] Prometheus + Node Exporter + Grafana OSS"
  echo " [11] CVE-2026-145930 (DirtyWrap) kTLS 核心提權檢查 (--check)"
  echo " [12] CVE-2026-145930 (DirtyWrap) 一鍵免重開機緩解 (--apply)"
  echo "  [0] 離開"
  echo "======================================================================"
  read -r -p "請選擇項目 [0-12]: " choice

  case "$choice" in
    1)  run_script "harden_ubuntu26.sh" --dry-run ;;
    2)  run_script "harden_ubuntu26.sh" ;;
    3)  run_script "install_nginx_pqc_ubuntu26.sh" ;;
    4)  run_script "install_haproxy_ubuntu26.sh" ;;
    5)  run_script "install_keepalived_ha_ubuntu26.sh" ;;
    6)  run_script "install_docker_prod_ubuntu26.sh" ;;
    7)  run_script "install_k8s_ha_ubuntu26.sh" ;;
    8)  run_script "install_postgres_ha_ubuntu26.sh" ;;
    9)  run_script "install_elk9_ubuntu26.sh" ;;
    10) run_script "install_prom_grafana_ubuntu26.sh" ;;
    11) run_script "mitigate_dirtywrap_cve2026_145930.sh" --check || true ;;
    12) run_script "mitigate_dirtywrap_cve2026_145930.sh" --apply ;;
    0)  echo "Bye!"; exit 0 ;;
    *)  echo -e "\033[1;31m無效選項，請輸入 0-12。\033[0m" ;;
  esac
done
