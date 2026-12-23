#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

set -euo pipefail

# Open Remote Linux Host (X11 or Wayland) installer for the .tar.gz bundle.
# Usage:
#   ./install.sh [--user | --system] [--no-service]
#   ./install.sh --uninstall [--user | --system]

MODE="user"
UNINSTALL=0
ENABLE_SERVICE=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --user) MODE="user" ;;
    --system) MODE="system" ;;
    --uninstall) UNINSTALL=1 ;;
    --no-service) ENABLE_SERVICE=0 ;;
    -h|--help)
      echo "Usage: $0 [--user | --system] [--no-service] [--uninstall]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ "$MODE" = "system" ]; then
  BIN_DIR="/usr/local/bin"
  LIB_DIR="/usr/local/lib/open-remote"
  DOC_DIR="/usr/local/share/doc/open-remote-linux-host"
  UNIT_DIR="/usr/lib/systemd/user"
else
  BIN_DIR="${HOME}/.local/bin"
  LIB_DIR="${HOME}/.local/lib/open-remote"
  DOC_DIR="${HOME}/.local/share/doc/open-remote-linux-host"
  UNIT_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
fi

UNIT_FILE="${UNIT_DIR}/open-remote-host.service"

if [ "$UNINSTALL" -eq 1 ]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now open-remote-host.service >/dev/null 2>&1 || true
  fi
  rm -f "${BIN_DIR}/open-remote" "${UNIT_FILE}"
  rm -rf "${LIB_DIR}" "${DOC_DIR}"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  echo "Uninstalled Open Remote Linux Host (${MODE} mode)."
  exit 0
fi

for req in "${SCRIPT_DIR}/bin/open-remote" "${SCRIPT_DIR}/lib/open-remote-linux-worker"; do
  if [ ! -f "$req" ]; then
    echo "Missing bundle file: $req" >&2
    exit 1
  fi
done

install -d "${BIN_DIR}" "${LIB_DIR}/ffmpeg/lib" "${DOC_DIR}" "${UNIT_DIR}"
install -m 0755 "${SCRIPT_DIR}/bin/open-remote" "${BIN_DIR}/open-remote"
install -m 0755 "${SCRIPT_DIR}/lib/open-remote-linux-worker" "${LIB_DIR}/open-remote-linux-worker"

if [ -d "${SCRIPT_DIR}/lib/ffmpeg/lib" ]; then
  cp -a "${SCRIPT_DIR}/lib/ffmpeg/lib/." "${LIB_DIR}/ffmpeg/lib/"
fi
if [ -d "${SCRIPT_DIR}/licenses" ]; then
  cp -a "${SCRIPT_DIR}/licenses" "${DOC_DIR}/"
fi
if [ -f "${SCRIPT_DIR}/THIRD_PARTY_LICENSES.txt" ]; then
  install -m 0644 "${SCRIPT_DIR}/THIRD_PARTY_LICENSES.txt" "${DOC_DIR}/THIRD_PARTY_LICENSES.txt"
fi

cat > "${UNIT_FILE}" <<EOF
[Unit]
Description=Open Remote Linux Host (X11 or Wayland)
After=graphical-session.target network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=OPENREMOTE_LINUX_WORKER=${LIB_DIR}/open-remote-linux-worker
Environment=OPENREMOTE_FFMPEG_DIR=${LIB_DIR}/ffmpeg
ExecStart=${BIN_DIR}/open-remote host run
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target default.target
EOF
chmod 0644 "${UNIT_FILE}"

echo "Installed open-remote to ${BIN_DIR}/open-remote"
echo "Installed worker and FFmpeg libs to ${LIB_DIR}"
echo "Installed systemd user service to ${UNIT_FILE}"

if [ "$ENABLE_SERVICE" -eq 1 ] && [ "$MODE" = "user" ] && command -v systemctl >/dev/null 2>&1; then
  if systemctl --user daemon-reload >/dev/null 2>&1; then
    systemctl --user enable open-remote-host.service >/dev/null 2>&1 || true
    echo "Enabled systemd user service: open-remote-host.service"
  fi
fi

echo ""
echo "Next steps:"
echo "  1. Sign in:  ${BIN_DIR}/open-remote host login -server <URL> -user <EMAIL>"
echo "  2. Probe:    ${BIN_DIR}/open-remote host probe"
echo "  3. Start:    systemctl --user enable --now open-remote-host.service"
