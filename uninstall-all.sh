#!/bin/bash
# All-in-One Uninstall Script for goose + bifrost-http + llama-server
# Removes the complete stack in the correct reverse order
set -euo pipefail

# ---------------------------------------------------------------------------
# Default configuration
# ---------------------------------------------------------------------------
SystemDeployment=false
Purge=false
SharedGroup="ai-users"

# ---------------------------------------------------------------------------
# Parse command line arguments
# ---------------------------------------------------------------------------
usage() {
  echo "Usage: $0 [--system] [--purge] [--help]"
  echo ""
  echo "  --system   System-wide uninstallation (default: user deployment)"
  echo "  --purge    Purge all data directories (models, configs, caches)"
  echo "  --help     Show this help message"
  echo ""
  echo "Uninstall order: goose → bifrost-http → llama-server"
}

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
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

# Match the individual uninstallers: root and sudo imply system deployment.
if [ "${SystemDeployment}" = true ] || [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
  SystemDeployment=true
fi

# Use sudo only when not already running as root (containers often lack sudo)
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
else
  SUDO="sudo"
fi

# ---------------------------------------------------------------------------
# Resolve script directory for sibling scripts
# ---------------------------------------------------------------------------
RAW_BASE="https://raw.githubusercontent.com/sheldonrobinson/ai-backend/main"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"

# Detect if running from a URL download (curl | bash) where BASH_SOURCE is empty
# or the directory doesn't contain the sibling scripts
if [ -z "${SCRIPT_DIR}" ] || [ ! -f "${SCRIPT_DIR}/uninstall-goose.sh" ]; then
  echo "Running from remote download, fetching sibling scripts to temp directory..."
  TMP_SCRIPT_DIR=$(mktemp -d)
  trap 'rm -rf "${TMP_SCRIPT_DIR}"' EXIT
  
  for script in uninstall-goose.sh uninstall-bifrost.sh uninstall-llama-server.sh; do
    if ! curl -fsSL "${RAW_BASE}/${script}" -o "${TMP_SCRIPT_DIR}/${script}"; then
      echo "Error: Failed to download ${script} from ${RAW_BASE}" >&2
      exit 1
    fi
    chmod +x "${TMP_SCRIPT_DIR}/${script}"
  done
  
  SCRIPT_DIR="${TMP_SCRIPT_DIR}"
fi

echo "============================================="
echo "  All-in-One Bifrost Stack Uninstallation"
echo "============================================="
echo ""
if [ "${SystemDeployment}" = true ]; then
  ModeStr="system"
else
  ModeStr="user"
fi
if [ "${Purge}" = true ]; then
  PurgeStr=" purge"
else
  PurgeStr=""
fi
echo "Mode: ${ModeStr}${PurgeStr}"
echo ""

# ---------------------------------------------------------------------------
# Step 1: Uninstall goose
# ---------------------------------------------------------------------------
echo ""
echo "============================================="
echo "  Step 1: Uninstalling goose"
echo "============================================="
echo ""

GooseArgs=""
if [ "${SystemDeployment}" = true ]; then
  GooseArgs="--system"
fi
if [ "${Purge}" = true ]; then
  GooseArgs="${GooseArgs} --purge"
fi

bash "${SCRIPT_DIR}/uninstall-goose.sh" ${GooseArgs}

echo ""
echo "=== Step 1 Complete: goose uninstalled ==="

# ---------------------------------------------------------------------------
# Step 2: Uninstall bifrost-http
# ---------------------------------------------------------------------------
echo ""
echo "============================================="
echo "  Step 2: Uninstalling bifrost-http"
echo "============================================="
echo ""

BifrostArgs=""
if [ "${SystemDeployment}" = true ]; then
  BifrostArgs="--system"
fi
if [ "${Purge}" = true ]; then
  BifrostArgs="${BifrostArgs} --purge"
fi

bash "${SCRIPT_DIR}/uninstall-bifrost.sh" ${BifrostArgs}

echo ""
echo "=== Step 2 Complete: bifrost-http uninstalled ==="

# ---------------------------------------------------------------------------
# Step 3: Uninstall llama-server
# ---------------------------------------------------------------------------
echo ""
echo "============================================="
echo "  Step 3: Uninstalling llama-server"
echo "============================================="
echo ""

LlamaArgs=""
if [ "${SystemDeployment}" = true ]; then
  LlamaArgs="--system"
fi
if [ "${Purge}" = true ]; then
  LlamaArgs="${LlamaArgs} --purge"
fi

bash "${SCRIPT_DIR}/uninstall-llama-server.sh" ${LlamaArgs}

echo ""
echo "=== Step 3 Complete: llama-server uninstalled ==="

# ---------------------------------------------------------------------------
# Remove the shared AI service group after all service accounts are removed
# ---------------------------------------------------------------------------
if [ "${SystemDeployment}" = true ] && getent group "${SharedGroup}" >/dev/null 2>&1; then
  echo ""
  echo "Removing shared group ${SharedGroup}..."
  if ! ${SUDO} groupdel "${SharedGroup}"; then
    echo "Warning: Could not remove shared group ${SharedGroup}." >&2
  fi
fi

# ---------------------------------------------------------------------------
# Final summary
# ---------------------------------------------------------------------------
echo ""
echo "============================================="
echo "  All-in-One Uninstallation Complete"
echo "============================================="
echo ""
echo "All services removed:"
echo "  - goose (ACP server)"
echo "  - bifrost-http (AI Gateway)"
echo "  - llama-server (local inference)"
if [ "${Purge}" = true ]; then
  echo "  All data directories purged"
fi
