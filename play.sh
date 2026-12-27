#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WADS_DIR="${ROOT_DIR}/wads"
SETUP_BIN="${ROOT_DIR}/engine/bin/woof-setup"

case "${1:-}" in
  doom2|2)
    shift || true
    exec "${ROOT_DIR}/play-doom2.sh" "$@"
    ;;
  doom|doom1|1)
    shift || true
    exec "${ROOT_DIR}/play-doom.sh" "$@"
    ;;
  setup)
    shift || true
    export DOOMWADDIR="${WADS_DIR}"
    exec "${SETUP_BIN}" "$@"
    ;;
  -h|--help)
    cat <<EOF
Usage: ./play.sh [doom2|doom|setup] [extra woof args...]

Examples:
  ./play.sh              Interactive menu
  ./play.sh doom2        Launch Doom II (DOOM2.WAD)
  ./play.sh doom         Launch Doom / Ultimate Doom (DOOM.WAD)
  ./play.sh setup        Launch Woof! setup utility
EOF
    exit 0
    ;;
esac

echo "=== Woof! 16.0.0 Doom Launcher ==="
echo "WAD folder: ${WADS_DIR}"
echo ""
echo "  1) Doom II  (DOOM2.WAD)"
echo "  2) Doom     (DOOM.WAD)"
echo "  3) Woof! Setup"
echo ""
read -r -p "Select an option [1-3]: " choice

case "${choice}" in
  1) exec "${ROOT_DIR}/play-doom2.sh" "$@" ;;
  2) exec "${ROOT_DIR}/play-doom.sh" "$@" ;;
  3) export DOOMWADDIR="${WADS_DIR}"; exec "${SETUP_BIN}" "$@" ;;
  *) echo "Invalid selection." >&2; exit 1 ;;
esac
