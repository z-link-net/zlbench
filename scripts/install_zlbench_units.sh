#!/usr/bin/env bash
# 安装 zlbench-ui / zlbench-agent 的 systemd 单元（评审 P2-11）。
#
# 为什么需要它：发压机上的 agent 此前只能靠人手敲 `zlbench agent &` 起了就跑，
# 没有开机自启、没有崩溃重拉、日志散在某个终端里 —— 出了事无从取证。单元把
# 生命周期交给 systemd，日志统一交接给 journald。
#
# fail-closed：非 root、无 systemd、二进制缺失、env 文件权限过宽，任一项直接退出 1。
#
# 用法：
#   sudo bash scripts/install_zlbench_units.sh [选项]
#     --component ui|agent|both   安装哪个服务（默认 both）
#     --bin <path>                zlbench 二进制（默认 ./zig-out/bin/zlbench）
#     --user <name>               运行用户（默认 zlbench，不存在则创建系统用户）
#     --no-start                  只装单元不 enable/start
#     --dry-run                   只打印将要执行的动作
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_SRC_DIR="${SCRIPT_DIR}/systemd"
INSTALL_DIR="/usr/local/bin/zlbench"
UNIT_DIR="/etc/systemd/system"
ENV_DIR="${ZLBENCH_ENV_DIR:-/etc/zlbench}" # 门禁可用临时目录验证权限门，不碰真机配置

COMPONENT="both"
BIN_SRC="${ZLBENCH_BIN:-${SCRIPT_DIR}/../zig-out/bin/zlbench}"
RUN_USER="zlbench"
DO_START=1
DRY_RUN=0

err() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
run() {
  if [ "${DRY_RUN}" -eq 1 ]; then printf '+ %s\n' "$*"; else "$@"; fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --component) COMPONENT="${2:-}"; shift 2 ;;
    --component=*) COMPONENT="${1#*=}"; shift ;;
    --bin) BIN_SRC="${2:-}"; shift 2 ;;
    --bin=*) BIN_SRC="${1#*=}"; shift ;;
    --user) RUN_USER="${2:-}"; shift 2 ;;
    --user=*) RUN_USER="${1#*=}"; shift ;;
    --no-start) DO_START=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) err "未知参数：$1" ;;
  esac
done

case "${COMPONENT}" in ui|agent|both) ;; *) err "--component 只接受 ui|agent|both" ;; esac
# --dry-run 不落任何盘，因此不要求 root（门禁据此能在普通用户下验证权限门）
if [ "${DRY_RUN}" -eq 0 ]; then
  [ "$(id -u)" -eq 0 ] || err "需要 root（写 ${UNIT_DIR} 与 ${ENV_DIR}）"
fi
command -v systemctl >/dev/null 2>&1 || err "本机没有 systemctl，非 systemd 环境不适用"
# 目标机已有可执行就沿用；否则必须能给到一个可读的源二进制
if [ ! -x "${INSTALL_DIR}" ]; then
  [ -f "${BIN_SRC}" ] && [ -r "${BIN_SRC}" ] || err "找不到可读的二进制：${BIN_SRC}（用 --bin 指定）"
fi
[ -d "${UNIT_SRC_DIR}" ] || err "单元模板目录缺失：${UNIT_SRC_DIR}"

# env 文件承载 token，权限过宽等于把 token 摊给本机所有用户 —— 直接拒绝安装。
check_env_file() {
  local f="$1"
  [ -f "${f}" ] || return 0
  local mode; mode="$(stat -c '%a' "${f}")"
  case "${mode}" in
    600|400) : ;;
    *) err "${f} 权限为 ${mode}，含 token 的 env 文件必须 0600：chmod 600 ${f}" ;;
  esac
}

install_one() {
  local name="$1" unit="${1}.service" envfile="${1}.env" state_dir="/var/lib/${1}"
  [ -f "${UNIT_SRC_DIR}/${unit}" ] || err "单元模板缺失：${UNIT_SRC_DIR}/${unit}"

  run install -d -m 0755 "${ENV_DIR}"
  if [ ! -f "${ENV_DIR}/${envfile}" ]; then
    run install -m 0600 "${UNIT_SRC_DIR}/${envfile}.example" "${ENV_DIR}/${envfile}"
    printf '  [NEW] %s/%s（从 example 生成，权限 0600；token 需自行填入）\n' "${ENV_DIR}" "${envfile}"
  else
    check_env_file "${ENV_DIR}/${envfile}"
  fi

  if [ "${DRY_RUN}" -eq 0 ]; then
    id -u "${RUN_USER}" >/dev/null 2>&1 || useradd --system --home-dir "${state_dir}" --shell /usr/sbin/nologin "${RUN_USER}"
    install -d -o "${RUN_USER}" -g "${RUN_USER}" -m 0750 "${state_dir}"
  fi
  run install -m 0644 "${UNIT_SRC_DIR}/${unit}" "${UNIT_DIR}/${unit}"
  printf '  [OK] %s -> %s（状态目录 %s，属主 %s）\n' "${unit}" "${UNIT_DIR}" "${state_dir}" "${RUN_USER}"

  if [ "${DO_START}" -eq 1 ] && [ "${DRY_RUN}" -eq 0 ]; then
    systemctl daemon-reload
    systemctl enable --now "${unit}"
    printf '  [OK] 已 enable+start；看日志：journalctl -u %s -f\n' "${name}"
  fi
}

if [ "${DRY_RUN}" -eq 0 ] && [ ! -x "${INSTALL_DIR}" ]; then
  install -m 0755 "${BIN_SRC}" "${INSTALL_DIR}"
  printf '  [OK] 二进制安装：%s -> %s\n' "${BIN_SRC}" "${INSTALL_DIR}"
fi

case "${COMPONENT}" in
  ui) install_one zlbench-ui ;;
  agent) install_one zlbench-agent ;;
  both) install_one zlbench-ui; install_one zlbench-agent ;;
esac

printf '日志交接：journalctl -u zlbench-agent -f / journalctl -u zlbench-ui -f\n'
printf '改参数：systemctl edit 生成 drop-in，或直接编辑 %s/*.env 后 systemctl restart\n' "${ENV_DIR}"
exit 0
