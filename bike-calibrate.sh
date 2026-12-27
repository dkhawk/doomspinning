#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${ROOT_DIR}/tools/bike_calibrator"
SRC="${ROOT_DIR}/tools/bike_calibrator.m"
CAL_FILE="${ROOT_DIR}/bike-calibration.cfg"

if [[ ! -x "${BIN}" || "${SRC}" -nt "${BIN}" ]]; then
  clang -O2 -Wall -Wextra -fobjc-arc \
    -framework Cocoa -framework CoreBluetooth \
    "${SRC}" -o "${BIN}"
fi

exec "${BIN}" "${CAL_FILE}" "$@"
