#!/usr/bin/env bash
# 一键安装 TypeFlow Host Server 自动更新 systemd service + timer（默认每 30 分钟静默检查）

set -euo pipefail

INSTALL_DIR="${TYPEFLOW_INSTALL_DIR:-/opt/typeflow-host}"
SCRIPT_SRC="$(cd "$(dirname "$0")" && pwd)/auto_update_server.sh"
SCRIPT_DST="${INSTALL_DIR}/auto_update_server.sh"
INTERVAL="${TYPEFLOW_UPDATE_INTERVAL:-30m}"
HEALTH_URL="${TYPEFLOW_HEALTH_URL:-http://127.0.0.1:8788/health}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (sudo)." >&2
  exit 1
fi

SRC_REAL="$(readlink -f "${SCRIPT_SRC}" 2>/dev/null || echo "${SCRIPT_SRC}")"
DST_REAL="$(readlink -f "${SCRIPT_DST}" 2>/dev/null || echo "${SCRIPT_DST}")"
if [[ "${SRC_REAL}" != "${DST_REAL}" ]]; then
  install -m 0755 -o root -g root "${SCRIPT_SRC}" "${SCRIPT_DST}"
else
  chmod 0755 "${SCRIPT_DST}"
fi

cat >/etc/systemd/system/typeflow-auto-update.service <<EOF
[Unit]
Description=TypeFlow Host Server Auto-Updater
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=TYPEFLOW_INSTALL_DIR=${INSTALL_DIR}
Environment=TYPEFLOW_HEALTH_URL=${HEALTH_URL}
ExecStart=${SCRIPT_DST}
EOF

cat >/etc/systemd/system/typeflow-auto-update.timer <<EOF
[Unit]
Description=Periodically check and update TypeFlow Host Server

[Timer]
OnBootSec=5m
OnUnitActiveSec=${INTERVAL}
RandomizedDelaySec=2m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now typeflow-auto-update.timer
systemctl status typeflow-auto-update.timer --no-pager
