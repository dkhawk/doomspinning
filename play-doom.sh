#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WOOF_BIN="${ROOT_DIR}/engine/bin/woof"
WADS_DIR="${ROOT_DIR}/wads"

find_wad() {
  local target_lower="$1"
  local f base
  shopt -s nullglob
  for f in "${WADS_DIR}"/*; do
    base="$(basename "$f")"
    if [[ "$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')" == "$target_lower" ]]; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}

if [[ ! -x "${WOOF_BIN}" ]]; then
  echo "Error: Woof! binary not found at ${WOOF_BIN}" >&2
  exit 1
fi

IWAD="$(find_wad "doom.wad" || find_wad "doomu.wad" || true)"
if [[ -z "${IWAD}" ]]; then
  echo "DOOM.WAD not found in: ${WADS_DIR}" >&2
  echo "Copy your official DOOM.WAD (or DOOMU.WAD) file into ${WADS_DIR}/ and run this script again." >&2
  exit 1
fi

export DOOMWADDIR="${WADS_DIR}"
# Use macOS IOKit HID instead of MFi/GameController so ASUS Gamepad (TV500BG)
# reports true analog trigger axes (instead of digital buttons) and deadzone works.
# If controller-calibration.cfg exists (saved by ./calibrate.sh), load its learned mapping.
CAL_FILE="${ROOT_DIR}/controller-calibration.cfg"
DEFAULT_MAPPING="0300aed3050b00000045000031000000,ASUS Gamepad,a:b0,b:b1,x:b2,y:b3,back:b9,guide:b10,start:b8,leftstick:b6,rightstick:b7,leftshoulder:b4,rightshoulder:b5,dpup:h0.1,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,leftx:a0,lefty:a1,rightx:a2,righty:a3,lefttrigger:a5,righttrigger:a4,platform:macOS,crc:d3ae,"
if [[ -f "${CAL_FILE}" ]]; then
  CFG_MFI="$(sed -n 's/^sdl_joystick_mfi[[:space:]]*=[[:space:]]*//p' "${CAL_FILE}" | head -n 1)"
  CFG_MAP="$(sed -n 's/^mapping[[:space:]]*=[[:space:]]*//p' "${CAL_FILE}" | head -n 1)"
  export SDL_JOYSTICK_MFI="${SDL_JOYSTICK_MFI:-${CFG_MFI:-0}}"
  export SDL_GAMECONTROLLERCONFIG="${SDL_GAMECONTROLLERCONFIG:-${CFG_MAP:-${DEFAULT_MAPPING}}}"
else
  export SDL_JOYSTICK_MFI="${SDL_JOYSTICK_MFI:-0}"
  export SDL_GAMECONTROLLERCONFIG="${SDL_GAMECONTROLLERCONFIG:-${DEFAULT_MAPPING}}"
fi
BIKE_SENSOR="${ROOT_DIR}/bike-sensor.sh"
BIKE_PID=""
cleanup() {
  if [[ -n "${BIKE_PID}" ]] && kill -0 "${BIKE_PID}" 2>/dev/null; then
    kill "${BIKE_PID}" 2>/dev/null || true
    wait "${BIKE_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if [[ "${NO_BIKE_SENSOR:-0}" != "1" && -x "${BIKE_SENSOR}" ]]; then
  if ! pgrep -x bike_sensor >/dev/null 2>&1 && ! pgrep -x bike_calibrator >/dev/null 2>&1; then
    "${BIKE_SENSOR}" >/tmp/woof-bike-sensor.log 2>&1 &
    BIKE_PID=$!
    echo "Started bike sensor bridge in background (pid ${BIKE_PID}, log: /tmp/woof-bike-sensor.log)."
  fi
fi

"${WOOF_BIN}" -iwad "${IWAD}" "$@"
