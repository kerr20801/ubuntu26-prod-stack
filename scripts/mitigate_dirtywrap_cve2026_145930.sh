#!/usr/bin/env bash
# ==============================================================================
# CVE-2026-145930 (DirtyWrap) — Linux Kernel kTLS LPE & Container Escape
# Check & Zero-Reboot Mitigation Script
#
# Reference:
#   - Affects Linux Kernel v4.20 through v7.4-rc5 (kTLS tls_sw_sendmsg_locked)
#   - Upstream fixed kernels: 6.1.195+, 6.6.165+, 6.12.122+, 6.18.68+, 7.3.9+, 7.4-rc6+
#   - Mitigation: block automatic loading of the `tls` kernel module via
#     `install tls /bin/false` (note: `blacklist tls` alone is NOT sufficient!)
#
# Usage:
#   ./mitigate_dirtywrap_cve2026_145930.sh --check    # Read-only audit (default)
#   sudo ./mitigate_dirtywrap_cve2026_145930.sh --apply
#   sudo ./mitigate_dirtywrap_cve2026_145930.sh --revert
# ==============================================================================
set -euo pipefail

MODPROBE_FILE="/etc/modprobe.d/dirtywrap.conf"
ACTION="${1:---check}"

RED='\033[1;31m'
GRN='\033[1;32m'
YLW='\033[1;33m'
CYN='\033[1;36m'
NC='\033[0m'

version_ge() {
  # Returns 0 if $1 >= $2 (numeric dot-separated)
  local IFS=.
  local i
  local -a a=($1) b=($2)
  for ((i=${#a[@]}; i<${#b[@]}; i++)); do a[i]=0; done
  for ((i=${#b[@]}; i<${#a[@]}; i++)); do b[i]=0; done
  for ((i=0; i<${#a[@]}; i++)); do
    if ((10#${a[i]} > 10#${b[i]})); then return 0; fi
    if ((10#${a[i]} < 10#${b[i]})); then return 1; fi
  done
  return 0
}

is_kernel_patched() {
  local krel="$1"
  local kver
  kver="$(echo "$krel" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || echo "0.0.0")"
  local major minor
  major="$(echo "$kver" | cut -d. -f1)"
  minor="$(echo "$kver" | cut -d. -f2)"

  # Pre-4.20 not affected
  if ! version_ge "$kver" "4.20.0"; then return 0; fi
  # 7.4+ (non-rc or rc6+) patched
  if (( major > 7 )) || (( major == 7 && minor >= 4 )); then
    if [[ "$krel" =~ -rc([0-5])([^0-9]|$) ]]; then return 1; fi
    return 0
  fi
  # Known upstream stable fix lines
  case "${major}.${minor}" in
    6.1)  version_ge "$kver" "6.1.195"  && return 0 ;;
    6.6)  version_ge "$kver" "6.6.165"  && return 0 ;;
    6.12) version_ge "$kver" "6.12.122" && return 0 ;;
    6.18) version_ge "$kver" "6.18.68"  && return 0 ;;
    7.3)  version_ge "$kver" "7.3.9"    && return 0 ;;
  esac
  return 1
}

check_status() {
  local krel
  krel="$(uname -r)"
  echo -e "${CYN}======================================================================${NC}"
  echo -e "${CYN}  CVE-2026-145930 (DirtyWrap) Linux kTLS 漏洞檢查${NC}"
  echo -e "${CYN}======================================================================${NC}"
  echo "  Kernel Release : ${krel}"

  local k_patched=0
  if is_kernel_patched "$krel"; then
    k_patched=1
    echo -e "  Kernel Status  : ${GRN}[PATCHED / NOT AFFECTED]${NC} 核心版本已不在受影響範圍（若為發行版回溯修補請另以 apt/rpm 確認）"
  else
    echo -e "  Kernel Status  : ${RED}[AFFECTED RANGE]${NC} 核心落在 4.20 ~ 7.4-rc5 受影響區間"
  fi

  local tls_loaded=0
  if lsmod 2>/dev/null | grep -qE '^tls\b'; then
    tls_loaded=1
    echo -e "  kTLS Module    : ${RED}[LOADED]${NC} tls 核心模組目前正在記憶體中！"
    lsmod | grep -E '^tls\b' | sed 's/^/    /'
  else
    echo -e "  kTLS Module    : ${GRN}[NOT LOADED]${NC} tls 模組目前未載入"
  fi

  local conf_ok=0
  if grep -qsE '^\s*install\s+tls\s+/bin/(false|true)\b' /etc/modprobe.d/*.conf 2>/dev/null; then
    conf_ok=1
    echo -e "  Modprobe Guard : ${GRN}[ACTIVE]${NC} 已設定 install tls /bin/false 禁止自動載入"
  else
    echo -e "  Modprobe Guard : ${YLW}[MISSING]${NC} 尚未封鎖 tls 自動載入（一般使用者可觸發自動載入）"
  fi

  if grep -rqsE 'Options\s+KTLS' /etc/nginx/ 2>/dev/null; then
    echo -e "  Nginx kTLS     : ${YLW}[DETECTED]${NC} 偵測到 Nginx 設定啟用 KTLS，卸載 tls 模組前請先移除該設定"
  else
    echo -e "  Nginx kTLS     : ${GRN}[NONE]${NC} Nginx 使用 user-space OpenSSL，停用 kTLS 不影響服務"
  fi

  echo ""
  if (( k_patched == 1 )); then
    echo -e "結論：${GRN}安全（核心已修補）${NC}"
  elif (( tls_loaded == 0 && conf_ok == 1 )); then
    echo -e "結論：${GRN}已緩解（kTLS 模組已卸載且禁止自動載入）${NC} — 仍建議排程更新核心並重開機根治。"
  else
    echo -e "結論：${RED}具風險！${NC}請立即執行："
    echo "  sudo $0 --apply"
    return 2
  fi
}

apply_mitigation() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}[ERR]${NC} 請使用 root / sudo 執行 --apply"
    exit 1
  fi

  echo -e "${CYN}[1/3]${NC} 寫入 ${MODPROBE_FILE}（強制攔截 tls 模組自動載入）..."
  cat > "${MODPROBE_FILE}" <<'EOF'
# Mitigate CVE-2026-145930 (DirtyWrap) Linux kTLS LPE / Container Escape
install tls /bin/false
EOF
  chmod 0644 "${MODPROBE_FILE}"

  echo -e "${CYN}[2/3]${NC} 嘗試卸載記憶體中的 tls 核心模組..."
  if lsmod 2>/dev/null | grep -qE '^tls\b'; then
    if modprobe -r tls 2>/dev/null; then
      echo -e "  ${GRN}[OK]${NC} tls 模組已立即卸載（免重開機生效）。"
    else
      echo -e "  ${YLW}[WARN]${NC} tls 模組目前被其他模組（例如 bonding）佔用，無法線上卸載。"
      echo -e "         已寫入 ${MODPROBE_FILE}，請於維護時段重開機或升級核心。"
    fi
  else
    echo -e "  ${GRN}[OK]${NC} tls 模組原本就未載入。"
  fi

  echo -e "${CYN}[3/3]${NC} 複查狀態..."
  check_status || true
}

revert_mitigation() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}[ERR]${NC} 請使用 root / sudo 執行 --revert"
    exit 1
  fi
  if [[ -f "${MODPROBE_FILE}" ]]; then
    rm -f "${MODPROBE_FILE}"
    echo -e "${GRN}[OK]${NC} 已移除 ${MODPROBE_FILE}。"
  else
    echo -e "${YLW}[INFO]${NC} ${MODPROBE_FILE} 不存在，無需還原。"
  fi
}

case "$ACTION" in
  --check|-c)  check_status ;;
  --apply|-a)  apply_mitigation ;;
  --revert|-r) revert_mitigation ;;
  *)
    echo "Usage: $0 [--check | --apply | --revert]"
    exit 1
    ;;
esac
