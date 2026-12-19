#!/usr/bin/env bash
# 主机端编译并运行固件纯逻辑单元测试（无需 ESP-IDF 硬件）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_DIR="${SCRIPT_DIR}/../main"
STUB_DIR="${SCRIPT_DIR}/stubs"
CC_BIN="${CC:-cc}"
OUT_DIR="${TMPDIR:-/tmp}/t3pro-host-tests"
mkdir -p "${OUT_DIR}"
# EXTRA_CFLAGS 有意按空格拆词（兼容 macOS 自带 bash 3.2 的 set -u）
EXTRA_CFLAGS_VALUE="${EXTRA_CFLAGS:-}"

echo "==> test_history_log"
# shellcheck disable=SC2086
"${CC_BIN}" -std=c11 -Wall -Wextra -Werror -pedantic -O2 ${EXTRA_CFLAGS_VALUE} \
    -I"${MAIN_DIR}" \
    "${SCRIPT_DIR}/test_history_log.c" \
    "${MAIN_DIR}/history_log.c" \
    -o "${OUT_DIR}/test_history_log"
"${OUT_DIR}/test_history_log"

echo "==> test_history_store"
# shellcheck disable=SC2086
"${CC_BIN}" -std=c11 -Wall -Wextra -Werror -O2 ${EXTRA_CFLAGS_VALUE} \
    -I"${STUB_DIR}" -I"${MAIN_DIR}" \
    "${SCRIPT_DIR}/test_history_store.c" \
    "${MAIN_DIR}/history_store.c" \
    "${MAIN_DIR}/history_log.c" \
    -o "${OUT_DIR}/test_history_store"
"${OUT_DIR}/test_history_store"

echo "==> test_pm_schedule"
# shellcheck disable=SC2086
"${CC_BIN}" -std=c11 -Wall -Wextra -Werror -pedantic -O2 ${EXTRA_CFLAGS_VALUE} \
    -I"${MAIN_DIR}" \
    "${SCRIPT_DIR}/test_pm_schedule.c" \
    -o "${OUT_DIR}/test_pm_schedule"
"${OUT_DIR}/test_pm_schedule"
