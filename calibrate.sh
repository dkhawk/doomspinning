#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${ROOT_DIR}/tools/controller_calibrator"
CAL_FILE="${ROOT_DIR}/controller-calibration.cfg"

if [[ ! -x "${BIN}" ]]; then
  echo "Error: calibrator binary not found at ${BIN}" >&2
  exit 1
fi

export SDL_JOYSTICK_MFI="${SDL_JOYSTICK_MFI:-0}"
exec "${BIN}" "${CAL_FILE}" "$@"
