#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${ROOT_DIR}/tools/bike_sensor"
SRC="${ROOT_DIR}/tools/bike_sensor.m"

if [[ ! -x "${BIN}" || "${SRC}" -nt "${BIN}" ]]; then
  clang -O2 -Wall -Wextra -fobjc-arc \
    -framework Foundation -framework CoreBluetooth \
    "${SRC}" -o "${BIN}"
fi

exec "${BIN}" "$@"
