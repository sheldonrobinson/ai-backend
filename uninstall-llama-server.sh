#!/bin/bash
# llama-server Uninstall Script with --system and --purge support
set -euo pipefail

# ---------------------------------------------------------------------------
# Default configuration (must match install script defaults)
# ---------------------------------------------------------------------------
ServerName="llama-server"
ServiceUser="llama"
ServiceGroup="llama"
WorkingDir="${HOME}/.local/share/llama"
ConfigDir="${HOME}/.config/llama-server"
BinaryPath="/usr/local/bin/llama"
LogPath="${HOME}/.local/state/llama/llama-server.log"
SystemDeployment=false
Purge=false

# ---------------------------------------------------------------------------
# Parse command line arguments
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --system)
      SystemDeployment=true
      shift
      ;;
    --purge)
      Purge=true
      shift
      ;;
    *)
      shift
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Adjust paths for system deployment
# ---------------------------------------------------------------------------
if [ "${SystemDeployment}" = true ] || [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
  SYSTEM_DEPLOYMENT=true
  WorkingDir="/var/local/llama"
  BinaryPath="/usr/local/bin/llama"
  LogPath="/var/log/llama-server.log"
fi

# Use sudo only when not already running as root (containers often lack sudo)
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
else
  SUDO="sudo"
fi

echo "llama-server uninstallation mode: ${SYSTEM_DEPLOYMENT:+system} ${Purge:+purge}"

# ---------------------------------------------------------------------------
# Stop and disable service
# ---------------------------------------------------------------------------
echo "Stopping and disabling llama-server service..."

if command -v systemctl >/dev/null 2>&1; then
  if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
    ${SUDO} systemctl stop "${ServerName}.service" 2>/dev/null || true
    ${SUDO} systemctl disable "${ServerName}.service" 2>/dev/null || true
  else
    systemctl --user stop "${ServerName}.service" 2>/dev/null || true
    systemctl --user disable "${ServerName}.service" 2>/dev/null || true
  fi
fi

# ---------------------------------------------------------------------------
# Remove service file
# ---------------------------------------------------------------------------
echo "Removing service file..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ${SUDO} rm -f "/etc/systemd/system/${ServerName}.service" 2>/dev/null || true
  ${SUDO} systemctl daemon-reload 2>/dev/null || true
else
  rm -f "${HOME}/.config/systemd/user/${ServerName}.service" 2>/dev/null || true
  systemctl --user daemon-reload 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Remove logrotate configuration
# ---------------------------------------------------------------------------
echo "Removing logrotate configuration..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ${SUDO} rm -f "/etc/logrotate.d/${ServerName}" 2>/dev/null || true
else
  rm -f "/etc/logrotate.d/${ServerName}" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Remove binary
# ---------------------------------------------------------------------------
echo "Removing binary..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ${SUDO} rm -f "${BinaryPath}" 2>/dev/null || true
else
  rm -f "${BinaryPath}" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Remove directories
# ---------------------------------------------------------------------------
echo "Removing directories..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ${SUDO} rm -rf "${WorkingDir}" 2>/dev/null || true
  ${SUDO} rm -f "${LogPath}" 2>/dev/null || true
else
  rm -rf "${WorkingDir}" 2>/dev/null || true
  rm -f "${LogPath}" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Purge all data directories (--purge flag)
# ---------------------------------------------------------------------------
if [ "${Purge}" = true ]; then
  echo "Purging all data directories..."

  if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
    ${SUDO} rm -rf "/var/lib/llama" 2>/dev/null || true
    ${SUDO} rm -rf "/var/log/llama" 2>/dev/null || true
    ${SUDO} rm -rf "/srv/llama" 2>/dev/null || true
    # Remove any additional model/data directories
    ${SUDO} rm -rf "/usr/local/share/llama" 2>/dev/null || true
    ${SUDO} rm -rf "/usr/local/etc/llama" 2>/dev/null || true
    ${SUDO} rm -rf "/usr/local/var/llama" 2>/dev/null || true
  else
    rm -rf "${HOME}/.local/share/llama" 2>/dev/null || true
    rm -rf "${HOME}/.local/state/llama" 2>/dev/null || true
    # Remove any additional model/data directories
    rm -rf "${HOME}/.local/share/llama.cpp" 2>/dev/null || true
    rm -rf "${HOME}/.local/share/llama.cpp-server" 2>/dev/null || true
    rm -rf "${HOME}/.cache/llama" 2>/dev/null || true
    rm -rf "${HOME}/.cache/llama.cpp" 2>/dev/null || true
  fi
fi

# ---------------------------------------------------------------------------
# Remove service account (system deployment only)
# ---------------------------------------------------------------------------
if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  echo "Removing service account ${ServiceUser}..."
  ${SUDO} userdel "${ServiceUser}" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Final status
# ---------------------------------------------------------------------------
echo ""
echo "llama-server uninstallation complete!"
echo ""
echo "Removed:"
echo "  Service:   ${ServerName}"
echo "  Binary:    ${BinaryPath}"
echo "  Working Dir: ${WorkingDir}"
echo "  Log Path:  ${LogPath}"
if [ "${Purge}" = true ]; then
  echo "  All data directories purged"
fi
echo ""
if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  echo "Service account ${ServiceUser} removed."
fi
