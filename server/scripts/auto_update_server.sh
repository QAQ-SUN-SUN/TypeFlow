#!/usr/bin/env bash
# TypeFlow Host Server 自动更新脚本（带单元测试校验 + /health 自检 + 失败自动回滚）
# 绝不修改或覆盖 config.json、user_memory.json、lexicon_sync.json、logs/ 与 egress_guard.py。
#
# 用法：
#   sudo ./auto_update_server.sh
# 可选环境变量：
#   TYPEFLOW_REPO="QAQ-SUN-SUN/TypeFlow"
#   TYPEFLOW_BRANCH="main"
#   TYPEFLOW_INSTALL_DIR="/opt/typeflow-host"
#   TYPEFLOW_SERVICE="typeflow-host"
#   TYPEFLOW_HEALTH_URL="http://127.0.0.1:8788/health"

set -euo pipefail

REPO="${TYPEFLOW_REPO:-QAQ-SUN-SUN/TypeFlow}"
BRANCH="${TYPEFLOW_BRANCH:-main}"
INSTALL_DIR="${TYPEFLOW_INSTALL_DIR:-/opt/typeflow-host}"
SERVICE_NAME="${TYPEFLOW_SERVICE:-typeflow-host}"
HEALTH_URL="${TYPEFLOW_HEALTH_URL:-http://127.0.0.1:8788/health}"

RAW_BASE="https://raw.githubusercontent.com/${REPO}/${BRANCH}/server"
DEPLOY_FILES=(
  "typeflow_server.py"
  "transform_log.py"
  "user_memory.py"
  "lexicon_sync.py"
  "privacy_redactor.py"
  "learning_engine.py"
  "update_manager.py"
)
TEST_FILES=(
  "test_server.py"
)

log() {
  echo "[typeflow-auto-update] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"
}

if [[ ! -d "${INSTALL_DIR}" ]]; then
  log "ERROR: install directory not found: ${INSTALL_DIR}"
  exit 1
fi

TMP_DIR="$(mktemp -d /tmp/typeflow-update.XXXXXX)"
BACKUP_DIR=""
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

log "Checking updates from ${REPO}@${BRANCH} ..."
GITHUB_TOKEN="${TYPEFLOW_GITHUB_TOKEN:-}"
if [[ -z "${GITHUB_TOKEN}" && -f "${INSTALL_DIR}/config.json" ]]; then
  GITHUB_TOKEN="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); print((d.get("updates") or {}).get("github_token", "").strip())' "${INSTALL_DIR}/config.json" 2>/dev/null || true)"
fi

CURL_AUTH_ARGS=()
if [[ -n "${GITHUB_TOKEN}" ]]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
fi

for f in "${DEPLOY_FILES[@]}" "${TEST_FILES[@]}"; do
  curl -fsSL --connect-timeout 10 --max-time 30 "${CURL_AUTH_ARGS[@]}" "${RAW_BASE}/${f}" -o "${TMP_DIR}/${f}"
done

# 检测是否有文件发生实际变化
CHANGED=0
for f in "${DEPLOY_FILES[@]}"; do
  NEW_HASH="$(sha256sum "${TMP_DIR}/${f}" | awk '{print $1}')"
  if [[ -f "${INSTALL_DIR}/${f}" ]]; then
    OLD_HASH="$(sha256sum "${INSTALL_DIR}/${f}" | awk '{print $1}')"
  else
    OLD_HASH=""
  fi
  if [[ "${NEW_HASH}" != "${OLD_HASH}" ]]; then
    CHANGED=1
    log "Detected change in ${f}: ${OLD_HASH:-<new>} -> ${NEW_HASH}"
  fi
done

if [[ "${CHANGED}" -eq 0 ]]; then
  log "Already up to date. No restart needed."
  exit 0
fi

# 1. 语法编译检查与单元测试验证（在临时目录执行，零污染线上）
log "Running py_compile and unit tests on staged files ..."
COMPILE_TARGETS=()
for f in "${DEPLOY_FILES[@]}"; do
  COMPILE_TARGETS+=("${TMP_DIR}/${f}")
done
python3 -m py_compile "${COMPILE_TARGETS[@]}"
python3 -m unittest discover -s "${TMP_DIR}" -p "test_*.py" -v

# 2. 备份现有文件（只备份要替换的 .py，不动 config.json / user_memory.json / lexicon_sync.json / egress_guard.py）
STAMP="$(date -u '+%Y%m%d%H%M%S')"
BACKUP_DIR="${INSTALL_DIR}/.update-backup-${STAMP}"
mkdir -p "${BACKUP_DIR}"
for f in "${DEPLOY_FILES[@]}"; do
  if [[ -f "${INSTALL_DIR}/${f}" ]]; then
    cp -a "${INSTALL_DIR}/${f}" "${BACKUP_DIR}/${f}"
  fi
done

rollback() {
  log "ERROR: Health check failed! Rolling back from ${BACKUP_DIR} ..."
  for f in "${DEPLOY_FILES[@]}"; do
    if [[ -f "${BACKUP_DIR}/${f}" ]]; then
      cp -a "${BACKUP_DIR}/${f}" "${INSTALL_DIR}/${f}"
    else
      rm -f "${INSTALL_DIR}/${f}"
    fi
  done
  systemctl restart "${SERVICE_NAME}" || true
  log "Rollback completed."
}

# 3. 原子替换并保持权限
for f in "${DEPLOY_FILES[@]}"; do
  MODE="0644"
  if [[ "${f}" == "typeflow_server.py" ]]; then
    MODE="0755"
  fi
  install -m "${MODE}" -o root -g root "${TMP_DIR}/${f}" "${INSTALL_DIR}/${f}.new"
  mv -f "${INSTALL_DIR}/${f}.new" "${INSTALL_DIR}/${f}"
done

# 4. 重启服务并做健康检查
log "Restarting ${SERVICE_NAME} ..."
systemctl restart "${SERVICE_NAME}"

HEALTH_OK=0
for i in 1 2 3 4 5; do
  sleep 1
  if curl -fsS --max-time 3 "${HEALTH_URL}" >/dev/null 2>&1; then
    HEALTH_OK=1
    break
  fi
done

if [[ "${HEALTH_OK}" -ne 1 ]]; then
  rollback
  exit 1
fi

# 清理过旧备份（仅保留最近 3 份）
ls -1dt "${INSTALL_DIR}"/.update-backup-* 2>/dev/null | tail -n +4 | xargs -r rm -rf

log "Update succeeded and ${SERVICE_NAME} passed /health check."
