#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
HOST_BIN="${REPO_ROOT}/hw/host/bench_u200"

XCLBIN="${REPO_ROOT}/hw/u200/prebuilt/StreamVFI.xclbin"
MODE="clfc"
WIDTH=3840
HEIGHT=2160
LR_WIDTH=1024
LR_HEIGHT=544
REF_FILE=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --xclbin PATH     Path to StreamVFI.xclbin
  --mode MODE       clfc | raw | selftest (default: clfc)
  --width INT       Frame width (default: 3840)
  --height INT      Frame height (default: 2160)
  --lr-width INT    Low-res width (default: 1024)
  --lr-height INT   Low-res height (default: 544)
  --ref PATH        Reference file for --mode selftest
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --xclbin)    XCLBIN="$2"; shift 2 ;;
    --mode)      MODE="$2"; shift 2 ;;
    --width)     WIDTH="$2"; shift 2 ;;
    --height)    HEIGHT="$2"; shift 2 ;;
    --lr-width)  LR_WIDTH="$2"; shift 2 ;;
    --lr-height) LR_HEIGHT="$2"; shift 2 ;;
    --ref)       REF_FILE="$2"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ ! -x "${HOST_BIN}" ]]; then
  echo "Building host binary..."
  make -C "${REPO_ROOT}/hw/host"
fi

if [[ ! -f "${XCLBIN}" ]]; then
  echo "Error: xclbin not found: ${XCLBIN}" >&2
  exit 1
fi

if [[ "${MODE}" == "selftest" ]]; then
  if [[ -z "${REF_FILE}" ]]; then
    echo "Error: --ref is required for --mode selftest" >&2
    exit 1
  fi
  exec "${HOST_BIN}" "${XCLBIN}" --selftest --ref "${REF_FILE}"
elif [[ "${MODE}" == "clfc" || "${MODE}" == "raw" ]]; then
  exec "${HOST_BIN}" "${XCLBIN}" --bench "${WIDTH}" "${HEIGHT}" "${LR_WIDTH}" "${LR_HEIGHT}" "--${MODE}"
else
  echo "Error: invalid --mode '${MODE}' (expected clfc, raw, or selftest)" >&2
  exit 1
fi
