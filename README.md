# ubuntu26-prod-stack

**Ubuntu 26.04 LTS 生產環境一鍵部署與資安基線加固腳本庫**（Day-0 Greenfield Infrastructure Kit）。  
全部腳本採 `set -euo pipefail` 嚴格模式、純 Bash 零外部相依，涵蓋 **CIS 資安加固、後量子加密 (PQC) TLS 1.3 / OpenSSH、高可用負載平衡、容器/K8s HA、PostgreSQL HA、ELK 9 與 Prometheus + Grafana 監控**。

> **專案分工定位**
> - **開機建置（Day-0）**：`ubuntu26-prod-stack`（本專案）— 新機自動化部署與安全基線
> - **日常診斷與無 AI 排障（Day-2）**：[`SysScope`](https://github.com/kerr20801/SysScope) — 離線主機體檢、大檔清理/擴容、LOG 分析、防呆維運
> - **緊急 0-day 止血（Incident）**：[`nginx-cve-patches`](https://github.com/kerr20801/nginx-cve-patches) — Nginx / IIS 虛擬修補規則庫與 CISA KEV 追蹤

---

## 收錄腳本總覽

| 類別 | 腳本 | 說明與亮點 |
| :--- | :--- | :--- |
| **資安基線** | [`scripts/harden_ubuntu26.sh`](scripts/harden_ubuntu26.sh) | CIS 加固、`Asia/Taipei` + Chrony、OpenSSH 後量子 KEX (`mlkem768x25519`)、**有 `authorized_keys` 才關密碼防鎖死**、`sshd -t` 預檢、Fail2Ban、sysctl、支援 `--dry-run` |
| **Web / PQC** | [`scripts/install_nginx_pqc_ubuntu26.sh`](scripts/install_nginx_pqc_ubuntu26.sh) | Ubuntu 26.04 OpenSSL 3.5+ 原生 ML-KEM / ML-DSA / `X25519MLKEM768` Hybrid TLS 1.3 + Nginx 一鍵建置與測試頁 |
| **負載平衡** | [`scripts/install_haproxy_ubuntu26.sh`](scripts/install_haproxy_ubuntu26.sh) | HAProxy L4/L7 + TLS/PQC + Stats Dashboard 一鍵安裝 |
| **高可用 VIP** | [`scripts/install_keepalived_ha_ubuntu26.sh`](scripts/install_keepalived_ha_ubuntu26.sh) | Keepalived VRRP VIP 主備高可用互動式部署 |
| **容器平台** | [`scripts/install_docker_prod_ubuntu26.sh`](scripts/install_docker_prod_ubuntu26.sh) | Docker CE + Compose 生產強化設定（含日誌輪替等防爆空間配置） |
| **K8s HA** | [`scripts/install_k8s_ha_ubuntu26.sh`](scripts/install_k8s_ha_ubuntu26.sh) | Kubernetes Multi-Master HA 叢集一鍵初始化 |
| **資料庫 HA** | [`scripts/install_postgres_ha_ubuntu26.sh`](scripts/install_postgres_ha_ubuntu26.sh) | PostgreSQL Streaming Replication（Primary / Standby HA） |
| **日誌平台** | [`scripts/install_elk9_ubuntu26.sh`](scripts/install_elk9_ubuntu26.sh) | ELK 9（Elasticsearch 9 + Logstash 9 + Kibana 9）完整部署 |
| **監控告警** | [`scripts/install_prom_grafana_ubuntu26.sh`](scripts/install_prom_grafana_ubuntu26.sh) | Prometheus + Node Exporter + Grafana OSS 一鍵安裝 |

---

## 快速開始

### 方式 1：互動式選單（推薦）
```bash
git clone https://github.com/kerr20801/ubuntu26-prod-stack.git
cd ubuntu26-prod-stack
chmod +x menu.sh scripts/*.sh
sudo ./menu.sh
```

### 方式 2：直接執行單支腳本（支援環境變數覆蓋）
```bash
# 先預演資安加固（不修改系統）
sudo ./scripts/harden_ubuntu26.sh --dry-run

# 正式套用資安加固
sudo HARDEN_TZ=Asia/Taipei ./scripts/harden_ubuntu26.sh

# 部署 Nginx + 後量子加密 PQC
sudo PQC_DOMAIN=app.example.com ./scripts/install_nginx_pqc_ubuntu26.sh
```

> 各腳本支援的環境變數與詳細參數，請直接查看該腳本頂部註解或執行 `./scripts/<script>.sh --help`。

---

## 安全與相容性提醒
1. **目標系統**：主要針對 **Ubuntu 26.04 LTS**（OpenSSL 3.5+，支援原生後量子 PQC）；多數腳本亦相容 Ubuntu 24.04（但 PQC 需 OpenSSL 3.5+）。
2. **先測再上**：正式環境執行前建議先建立 VM Snapshot，並對支援的腳本先跑 `--dry-run`。
3. **跨平台 LF 保護**：本專案已透過 `.gitattributes` 與 GitHub Actions CI 強制所有 `.sh` 維持 LF 換行並通過 `bash -n` 語法驗證。
