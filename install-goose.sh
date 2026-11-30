#!/bin/bash
# Goose Service Installation Script with --system support
# Installs goose as ACP server, configures providers (bifrost, llama-server) and MCP servers (bifrost Gateway)
set -euo pipefail

# ---------------------------------------------------------------------------
# Default configuration
# ---------------------------------------------------------------------------
ServerName="goose"
ServiceUser="goose"
ServiceGroup="goose"
SharedGroup="ai-users"
WorkingDir="${HOME}/.local/share/goose"
BinaryPath=""
ConfigDir="${HOME}/.config/goose"
ConfigFile="${ConfigDir}/init-config.yaml"
LogPath="${HOME}/.local/state/goose/goose.log"
EnvFile="${WorkingDir}/service.env"
SystemDeployment=false
SYSTEM_DEPLOYMENT=false

# Service ports / endpoints (CLI option > env var > default)
GoosePort="3284"
BifrostHost="${BIFROST_HOST:-127.0.0.1}"
BifrostPort="${BIFROST_PORT:-8080}"
LlamaHost="${LLAMA_HOST:-127.0.0.1}"
LlamaPort="${LLAMA_PORT:-9931}"
BifrostHostSet=false
BifrostPortSet=false
LlamaHostSet=false
LlamaPortSet=false

# Bind host for the goose ACP server: local binds 127.0.0.1, network binds 0.0.0.0
HostMode="local"
HostModeSet=false

# Service restart settings
RestartMode="always"
RestartSeconds="10s"

# ---------------------------------------------------------------------------
# Parse command line arguments
# ---------------------------------------------------------------------------
usage() {
  echo "Usage: $0 [--system] [--goose-binary <path>] [--goose-args <args>] [endpoint options] [--help]"
  echo ""
  echo "  --system         System-wide deployment (default: user deployment)"
  echo "  --goose-binary   Path to existing goose binary (skip download)"
  echo "  --goose-args     Extra arguments to pass to goose serve"
  echo "  --host-mode      local (bind 127.0.0.1, default) or network (bind 0.0.0.0)"
  echo "  --help           Show this help message"
  echo ""
  echo "Endpoint options (default 127.0.0.1; env vars BIFROST_HOST/BIFROST_PORT/LLAMA_HOST/LLAMA_PORT):"
  echo "  --bifrost-host   Host where bifrost-http runs (e.g. 127.0.0.1 or a remote host)"
  echo "  --bifrost-port   Port where bifrost-http runs (default: 8080)"
  echo "  --llama-host     Host where llama-server runs (e.g. 127.0.0.1 or a remote host)"
  echo "  --llama-port     Port where llama-server runs (default: 9931)"
  echo ""
  echo "Ports:"
  echo "  goose:        3284"
  echo "  bifrost-http: 8080"
  echo "  llama-server: 9931"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --system)
      SystemDeployment=true
      shift
      ;;
    --goose-binary)
      BinaryPath="$2"
      shift 2
      ;;
    --goose-args)
      GooseArgs="$2"
      shift 2
      ;;
    --host-mode)
      case "$2" in
        local|network) HostMode="$2"; HostModeSet=true ;;
        *) echo "Error: --host-mode must be 'local' or 'network'" >&2; exit 1 ;;
      esac
      shift 2
      ;;
    --bifrost-host)
      BifrostHost="$2"; BifrostHostSet=true
      shift 2
      ;;
    --bifrost-port)
      BifrostPort="$2"; BifrostPortSet=true
      shift 2
      ;;
    --llama-host)
      LlamaHost="$2"; LlamaHostSet=true
      shift 2
      ;;
    --llama-port)
      LlamaPort="$2"; LlamaPortSet=true
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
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
  WorkingDir="/var/lib/goose"
  ConfigDir="/srv/goose/.config/goose"
  ConfigFile="${ConfigDir}/init-config.yaml"
  LogPath="/var/log/goose.log"
  EnvFile="${WorkingDir}/service.env"
fi

# Use sudo only when not already running as root (containers often lack sudo)
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
else
  SUDO="sudo"
fi

# PID 1 can be denied access to configuration files outside standard config
# locations when SELinux is enforcing, even when Unix permissions are correct.
apply_env_selinux_context() {
  if [ "${SYSTEM_DEPLOYMENT}" != true ] || ! command -v getenforce >/dev/null 2>&1; then
    return 0
  fi
  if [ "$(getenforce)" != "Enforcing" ]; then
    return 0
  fi

  if command -v semanage >/dev/null 2>&1 && command -v restorecon >/dev/null 2>&1; then
    ${SUDO} semanage fcontext -a -t etc_t "${EnvFile}" 2>/dev/null ||
      ${SUDO} semanage fcontext -m -t etc_t "${EnvFile}"
    ${SUDO} restorecon "${EnvFile}"
  elif command -v chcon >/dev/null 2>&1; then
    ${SUDO} chcon -t etc_t "${EnvFile}"
  fi
}

echo "Goose installation mode: $( [ "${SYSTEM_DEPLOYMENT}" = true ] && echo system || echo user )"

# Resolve goose bind host from host mode
if [ "${HostMode}" = "network" ]; then
  GooseBindHost="0.0.0.0"
else
  GooseBindHost="127.0.0.1"
fi
echo "Goose bind host: ${GooseBindHost} (${HostMode})"
echo "Config file: ${ConfigFile}"
echo "Working dir: ${WorkingDir}"

# ---------------------------------------------------------------------------
# Detect and install goose binary
# ---------------------------------------------------------------------------
echo "Detecting goose binary..."

GOOSE_BINARY="${BinaryPath}"

# Check for an existing goose binary only when --goose-binary was not provided.
if [ -z "${GOOSE_BINARY}" ]; then
  if command -v goose >/dev/null 2>&1; then
    GOOSE_BINARY="$(command -v goose)"
    echo "Found goose in PATH: ${GOOSE_BINARY}"
  elif [ -x "${HOME}/.local/bin/goose" ]; then
    GOOSE_BINARY="${HOME}/.local/bin/goose"
    echo "Found goose at ${HOME}/.local/bin/goose"
  elif [ -x "/usr/local/bin/goose" ]; then
    GOOSE_BINARY="/usr/local/bin/goose"
    echo "Found goose at /usr/local/bin/goose"
  fi
fi

# If not found, download from GitHub releases
if [ -z "${GOOSE_BINARY}" ]; then
  echo "Goose binary not found. Downloading from GitHub releases..."

  OS=$(uname -s | tr '[:upper:]' '[:lower:]')
  ARCH=$(uname -m)

  case "${ARCH}" in
    x86_64|amd64) ARCH="x86_64" ;;
    aarch64|arm64) ARCH="aarch64" ;;
  esac

  case "${OS}" in
    linux) Platform="linux" ;;
    darwin) Platform="darwin" ;;
    *) echo "Unsupported OS: ${OS}" >&2; exit 1 ;;
  esac

  # Map platform/arch to the release target triple
  case "${Platform}/${ARCH}" in
    linux/x86_64)   Target="x86_64-unknown-linux-gnu" ;;
    linux/aarch64)  Target="aarch64-unknown-linux-gnu" ;;
    darwin/aarch64) Target="aarch64-apple-darwin" ;;
    darwin/x86_64)  Target="x86_64-apple-darwin" ;;
    *) echo "Error: Unsupported platform/arch: ${Platform}/${ARCH}" >&2; exit 1 ;;
  esac

  # Resolve the latest release tag from the GitHub API (no 'stable' tag exists)
  GOOSE_REPO="aaif-goose/goose"
  LatestJson=$(curl -fsSL "https://api.github.com/repos/${GOOSE_REPO}/releases/latest" 2>/dev/null) || LatestJson=""
  if command -v jq >/dev/null 2>&1; then
    GOOSE_TAG=$(echo "${LatestJson}" | jq -r '.tag_name // ""' 2>/dev/null) || GOOSE_TAG=""
  else
    GOOSE_TAG=$(echo "${LatestJson}" | grep -m1 '"tag_name"' | sed 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/') || GOOSE_TAG=""
  fi
  if [ -z "${GOOSE_TAG}" ]; then
    echo "Warning: Could not detect latest goose release, falling back to pinned version v1.61.1"
    GOOSE_TAG="v1.61.1"
  fi

  GOOSE_URL="https://github.com/${GOOSE_REPO}/releases/download/${GOOSE_TAG}/goose-${Target}.tar.gz"
  TMP_DL_DIR=$(mktemp -d)
  trap 'rm -rf "${TMP_DL_DIR}"' EXIT

  echo "Downloading goose from ${GOOSE_URL}..."
  if ! curl -fsSL -o "${TMP_DL_DIR}/goose.tar.gz" "${GOOSE_URL}"; then
    echo "Error: Failed to download goose from ${GOOSE_URL}" >&2
    exit 1
  fi
  tar -xzf "${TMP_DL_DIR}/goose.tar.gz" -C "${TMP_DL_DIR}"
  if [ ! -f "${TMP_DL_DIR}/goose" ]; then
    FoundBinary=$(find "${TMP_DL_DIR}" -type f -name goose | head -n1)
    if [ -z "${FoundBinary}" ]; then
      echo "Error: 'goose' binary not found inside downloaded archive" >&2
      exit 1
    fi
    mv "${FoundBinary}" "${TMP_DL_DIR}/goose"
  fi
  chmod +x "${TMP_DL_DIR}/goose"
  GOOSE_BINARY="${TMP_DL_DIR}/goose"
fi

# Verify binary
if [ ! -x "${GOOSE_BINARY}" ]; then
  echo "Error: Goose binary not executable at ${GOOSE_BINARY}" >&2
  exit 1
fi

# A service must not depend on the installer's working directory for a
# relative --goose-binary path.
if [ -n "${BinaryPath}" ] && [[ "${GOOSE_BINARY}" != /* ]]; then
  GOOSE_BINARY="$(cd "$(dirname "${GOOSE_BINARY}")" && pwd -P)/$(basename "${GOOSE_BINARY}")"
  BinaryPath="${GOOSE_BINARY}"
fi

echo "Goose binary: ${GOOSE_BINARY}"

# ---------------------------------------------------------------------------
# Install binary
# ---------------------------------------------------------------------------
echo "Installing goose binary..."

if [ -n "${BinaryPath}" ]; then
  BinaryPath="${GOOSE_BINARY}"
  echo "Using provided goose binary at ${BinaryPath}; skipping binary installation."
elif [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  InstallDir="/usr/local/bin"
  BinaryPath="${InstallDir}/goose"
  echo "Installing goose (superuser) to ${BinaryPath}..."
  if [ ! -x "${BinaryPath}" ]; then
    ${SUDO} mkdir -p "${InstallDir}"
    ${SUDO} cp "${GOOSE_BINARY}" "${BinaryPath}"
    ${SUDO} chmod +x "${BinaryPath}"
  else
    echo "  Binary already exists at ${BinaryPath}, keeping existing."
  fi
else
  InstallDir="${HOME}/.local/bin"
  BinaryPath="${InstallDir}/goose"
  echo "Installing goose (user) to ${BinaryPath}..."
  if [ ! -x "${BinaryPath}" ]; then
    mkdir -p "${InstallDir}"
    cp "${GOOSE_BINARY}" "${BinaryPath}"
    chmod +x "${BinaryPath}"
  else
    echo "  Binary already exists at ${BinaryPath}, keeping existing."
  fi
fi

if [ ! -x "${BinaryPath}" ]; then
  echo "Error: Goose not installed at ${BinaryPath}" >&2
  exit 1
fi

echo "Goose binary found at ${BinaryPath}"

# ---------------------------------------------------------------------------
# Create directories
# ---------------------------------------------------------------------------
mkdir -p "${WorkingDir}"
mkdir -p "${ConfigDir}"
LogDir=$(dirname "${LogPath}")
if [ ! -d "$LogDir" ]; then
    echo "Creating $LogDir ..."
    mkdir -p "$(dirname "${LogPath}")"
fi

# ---------------------------------------------------------------------------
# Discover bifrost virtual key and llama-server model dynamically
# ---------------------------------------------------------------------------

# Load BIFROST_SETUP_TOKEN and BIFROST_VK from the bifrost service env file
# (the VK is persisted there by install-bifrost.sh at creation time; reading
# it avoids the API because the setup-token header stops working once an
# admin account exists)
# When invoked via sudo, the invoking user's home is more likely to hold a
# user-mode bifrost install than root's
BifrostEnvCandidates="/var/lib/bifrost/service.env ${HOME}/.config/bifrost/service.env"

# Bifrost restricts service.env because it contains credentials. Read it
# directly when permitted, otherwise use the installer's existing elevation.
read_bifrost_env_value() {
  local key="$1"
  local file="$2"

  if [ -r "${file}" ]; then
    grep -E "^${key}=" "${file}" | tail -n1 | cut -d= -f2-
  else
    ${SUDO} grep -E "^${key}=" "${file}" | tail -n1 | cut -d= -f2-
  fi
}
if [ -n "${SUDO_USER:-}" ]; then
  SudoUserHome="$(getent passwd "${SUDO_USER}" 2>/dev/null | cut -d: -f6 || true)"
  [ -n "${SudoUserHome}" ] && BifrostEnvCandidates="${BifrostEnvCandidates} ${SudoUserHome}/.config/bifrost/service.env"
fi
if [ -z "${BIFROST_SETUP_TOKEN:-}" ] || [ -z "${BIFROST_VK:-}" ]; then
  for BifrostEnvCandidate in ${BifrostEnvCandidates}; do
    if [ -f "${BifrostEnvCandidate}" ]; then
      if [ -z "${BIFROST_SETUP_TOKEN:-}" ]; then
        BIFROST_SETUP_TOKEN="$(read_bifrost_env_value BIFROST_SETUP_TOKEN "${BifrostEnvCandidate}" || true)"
      fi
      if [ -z "${BIFROST_VK:-}" ]; then
        BIFROST_VK="$(read_bifrost_env_value BIFROST_VK "${BifrostEnvCandidate}" || true)"
      fi
      if [ -n "${BIFROST_SETUP_TOKEN}" ] || [ -n "${BIFROST_VK}" ]; then
        echo "Loaded bifrost credentials from ${BifrostEnvCandidate}"
        break
      fi
    fi
  done
fi

# Discover BIFROST_VK from the bifrost-http governance API (fallback for
# installs where the VK was not persisted to service.env)
if [ -z "${BIFROST_VK:-}" ]; then
BIFROST_VK=""
BifrostBaseUrl="http://${BifrostHost}:${BifrostPort}"
if command -v curl >/dev/null 2>&1; then
  echo "Discovering bifrost virtual key from ${BifrostBaseUrl}..."
  VKResponse=$(curl -s "${BifrostBaseUrl}/api/governance/virtual-keys" \
    -H "X-Bifrost-Setup-Token: ${BIFROST_SETUP_TOKEN:-}" 2>/dev/null) || true

  if [ -n "${VKResponse}" ]; then
    # Extract the first virtual key value (jq preferred, grep fallback)
    if command -v jq >/dev/null 2>&1; then
      BIFROST_VK=$(printf '%s\n' "${VKResponse}" | jq -r '
        if type == "array" then .[0].value // empty
        elif type == "object" then .keys[0].value // empty
        else empty
        end
      ' 2>/dev/null) || true
    else
      BIFROST_VK=$(printf '%s\n' "${VKResponse}" | grep -o '"value"[: ]*"[^"]*"' | head -n1 | sed 's/.*: *"//; s/"$//' || true)
    fi
  fi
fi

# If not discovered from API, generate one (will be registered by bifrost install)
if [ -z "${BIFROST_VK}" ]; then
  echo "Warning: Could not discover BIFROST_VK from bifrost-http API"
  echo "  Ensure bifrost-http is running and setup is complete"
  echo "  goose will start, but bifrost inference calls will fail auth until the"
  echo "  key is set in the goose config (api_key / x-bf-vk) and ${EnvFile}."
  BIFROST_VK="CHANGE_ME"
fi
fi

echo "BIFROST_VK: ${BIFROST_VK}"

# Discover llama-server model from /v1/models endpoint
LlamaModel="ggml-org/gemma-4-E2B-it-GGUF:Q4_0"
LlamaBaseUrl="http://${LlamaHost}:${LlamaPort}"

if command -v curl >/dev/null 2>&1; then
  echo "Discovering llama-server model from ${LlamaBaseUrl}/v1/models..."
  ModelsResponse=$(curl -s "${LlamaBaseUrl}/v1/models" 2>/dev/null) || true

  if [ -n "${ModelsResponse}" ]; then
    # Extract the first model id (jq preferred, grep fallback)
    if command -v jq >/dev/null 2>&1; then
      DiscoveredModel=$(printf '%s\n' "${ModelsResponse}" | jq -r '.data[0].id // empty' 2>/dev/null) || true
    else
      DiscoveredModel=$(printf '%s\n' "${ModelsResponse}" | grep -o '"id"[: ]*"[^"]*"' | head -n1 | sed 's/.*: *"//; s/"$//' || true)
    fi

    if [ -n "${DiscoveredModel}" ]; then
      LlamaModel="${DiscoveredModel}"
    fi
  fi
fi

echo "Llama model: ${LlamaModel:-NOT_FOUND}"

# Configure ACP authentication. Reuse the existing secret on reruns so clients
# do not need to be reconfigured after an installer upgrade.
GOOSE_SERVER__SECRET_KEY=""
GooseSecretGenerated=false
if [ -f "${EnvFile}" ]; then
  GOOSE_SERVER__SECRET_KEY="$(grep -E '^GOOSE_SERVER__SECRET_KEY=' "${EnvFile}" | tail -n1 | cut -d= -f2- || true)"
fi
if [ -z "${GOOSE_SERVER__SECRET_KEY}" ]; then
  if command -v openssl >/dev/null 2>&1; then
    GOOSE_SERVER__SECRET_KEY="sk-goi-$(openssl rand -hex 32)"
  else
    GOOSE_SERVER__SECRET_KEY="sk-goi-$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  GooseSecretGenerated=true
  echo "Generated GOOSE_SERVER__SECRET_KEY for ACP authentication."
else
  echo "Reusing GOOSE_SERVER__SECRET_KEY from the existing service environment."
fi

# ---------------------------------------------------------------------------
# Create service environment file (only if it doesn't exist)
# ---------------------------------------------------------------------------
echo "Creating service environment file at ${ConfigDir}/goose.env..."

if [ -f "${EnvFile}" ]; then
  echo "  Service environment file already exists, preserving existing config."
else
  cat > "${EnvFile}" << EOF
# Environment variables for ${ServerName}
# Sourced by the systemd service ExecStart

GOOSE_PORT=${GoosePort}
GOOSE_HOST=${GooseBindHost}
GOOSE_WORKING_DIR=${WorkingDir}
GOOSE_LOG_PATH=${LogPath}
GOOSE_SERVER__SECRET_KEY=${GOOSE_SERVER__SECRET_KEY}
BIFROST_HOST=${BifrostHost}
BIFROST_PORT=${BifrostPort}
BIFROST_VK=${BIFROST_VK}
LLAMA_ARG_HOST=${LlamaHost}
LLAMA_ARG_PORT=${LlamaPort}
LOG_LEVEL=info
EOF
fi

# Add the secret to installations created before ACP authentication was
# configured, and replace an empty placeholder if one was present.
if [ "${GooseSecretGenerated}" = true ]; then
  if grep -q '^GOOSE_SERVER__SECRET_KEY=' "${EnvFile}"; then
    sed -i "s|^GOOSE_SERVER__SECRET_KEY=.*|GOOSE_SERVER__SECRET_KEY=${GOOSE_SERVER__SECRET_KEY}|" "${EnvFile}"
  else
    echo "GOOSE_SERVER__SECRET_KEY=${GOOSE_SERVER__SECRET_KEY}" >> "${EnvFile}"
  fi
fi

# Keep the file private while writing; system deployments grant shared read
# access after the ai-users group is configured below.
chmod 600 "${EnvFile}"

# If bifrost/llama endpoint options were explicitly passed, apply them to an
# already-provisioned goose.env as well (fresh installs above embed them)
if [ -f "${EnvFile}" ]; then
  if [ "${HostModeSet}" = true ]; then
    sed -i "s|^GOOSE_HOST=.*|GOOSE_HOST=${GooseBindHost}|" "${EnvFile}"
    echo "  Updated GOOSE_HOST=${GooseBindHost} in ${EnvFile}"
    if [ -f "${ConfigFile}" ]; then
      sed -i "s|^GOOSE_HOST:.*|GOOSE_HOST: ${GooseBindHost}|" "${ConfigFile}"
      echo "  Updated GOOSE_HOST: ${GooseBindHost} in ${ConfigFile}"
    fi
  fi
  if [ "${BifrostHostSet}" = true ]; then
    sed -i "s|^BIFROST_HOST=.*|BIFROST_HOST=${BifrostHost}|" "${EnvFile}"
    echo "  Updated BIFROST_HOST=${BifrostHost} in ${EnvFile}"
  fi
  if [ "${BifrostPortSet}" = true ]; then
    sed -i "s|^BIFROST_PORT=.*|BIFROST_PORT=${BifrostPort}|" "${EnvFile}"
    echo "  Updated BIFROST_PORT=${BifrostPort} in ${EnvFile}"
  fi
  if [ "${LlamaHostSet}" = true ]; then
    sed -i "s|^LLAMA_ARG_HOST=.*|LLAMA_ARG_HOST=${LlamaHost}|" "${EnvFile}"
    echo "  Updated LLAMA_ARG_HOST=${LlamaHost} in ${EnvFile}"
  fi
  if [ "${LlamaPortSet}" = true ]; then
    sed -i "s|^LLAMA_ARG_PORT=.*|LLAMA_ARG_PORT=${LlamaPort}|" "${EnvFile}"
    echo "  Updated LLAMA_ARG_PORT=${LlamaPort} in ${EnvFile}"
  fi
fi

# Sync the discovered virtual key into existing env/config files - bifrost
# may have regenerated it (e.g. after a DB reset); stale keys cause auth
# failures between goose and bifrost
if [ -f "${EnvFile}" ] && [ -n "${BIFROST_VK}" ] && [ "${BIFROST_VK}" != "CHANGE_ME" ]; then
  if grep -q '^BIFROST_VK=' "${EnvFile}"; then
    if ! grep -qF "BIFROST_VK=${BIFROST_VK}" "${EnvFile}"; then
      sed -i "s|^BIFROST_VK=.*|BIFROST_VK=${BIFROST_VK}|" "${EnvFile}"
      echo "  Updated BIFROST_VK in ${EnvFile}"
    fi
  else
    echo "BIFROST_VK=${BIFROST_VK}" >> "${EnvFile}"
  fi
  if [ -f "${ConfigFile}" ]; then
    if ! grep -qF "api_key: \"${BIFROST_VK}\"" "${ConfigFile}"; then
      sed -i "s|api_key: \"sk-bf-[^\"]*\"|api_key: \"${BIFROST_VK}\"|" "${ConfigFile}"
      sed -i "s|x-bf-vk: \"[^\"]*\"|x-bf-vk: \"${BIFROST_VK}\"|" "${ConfigFile}"
      echo "  Updated BIFROST_VK in ${ConfigFile}"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Create goose configuration YAML (only if it doesn't exist)
# ---------------------------------------------------------------------------
echo "Creating goose configuration at ${ConfigFile}..."

if [ -f "${ConfigFile}" ]; then
  echo "  Service config file already exists, preserving existing config."
else
  # Build the new config
  cat > "${ConfigFile}" << YAMLEOF
# Goose Configuration
# Generated by install-goose.sh

GOOSE_TELEMETRY_ENABLED: false
GOOSE_PORT: ${GoosePort}
GOOSE_HOST: ${GooseBindHost}

# Provider: bifrost (AI Gateway)
providers:
  bifrost:
    enabled: true
    model: default
    base_url: http://${BifrostHost}:${BifrostPort}/v1
    api_key: "${BIFROST_VK}"
    configured: true

# Provider: llama-server (local inference)
  llama-server:
    enabled: true
    model: ${LlamaModel}
    base_url: http://${LlamaHost}:${LlamaPort}/v1
    api_key: ""
    configured: true

active_provider: bifrost

# MCP Server: bifrost (Gateway mode - connects to bifrost-http MCP Gateway endpoint)
extensions:
  bifrost-mcp:
    enabled: true
    type: http
    name: Bifrost MCP Gateway
    description: Bifrost AI Gateway as MCP server (Gateway mode)
    url: http://${BifrostHost}:${BifrostPort}/mcp
    headers:
      x-bf-vk: "${BIFROST_VK}"
    timeout: 300
    bundled: null

OPENAI_BASE_URL: http://${BifrostHost}:${BifrostPort}/v1
OPENAI_HOST: http://${BifrostHost}:${BifrostPort}
OPENAI_TIMEOUT: '600'
OPENAI_BASE_PATH: v1/chat/completions
LLAMA_HOST: http://${LlamaHost}:${LlamaPort}
GOOSE_THINKING_EFFORT: max
GOOSE_AUTO_COMPACT_TOKEN_LIMIT: 800000
YAMLEOF
fi

chmod 600 "${ConfigFile}"

echo "Goose configuration written to ${ConfigFile}"

# ---------------------------------------------------------------------------
# Create systemd service file (only if it doesn't exist)
# ---------------------------------------------------------------------------
echo "Creating systemd service..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ServiceFile="/etc/systemd/system/${ServerName}.service"
  echo "Installing system service"
else
  ServiceFile="${HOME}/.config/systemd/user/${ServerName}.service"
  echo "Installing user service"
fi

echo "Creating service file at ${ServiceFile}"
mkdir -p "$(dirname "${ServiceFile}")"

# Build ExecStart command
# Goose serve runs ACP server over HTTP and WebSocket
# Note: systemd expands ${VAR} from the unit's environment (EnvironmentFile
# provides GOOSE_HOST/GOOSE_PORT); shell-style ${VAR:-default} is not supported.
ExecStartCmd="bash -c 'source ${EnvFile}; exec ${BinaryPath} serve --host \${GOOSE_HOST} --port \${GOOSE_PORT}${GooseArgs:+ ${GooseArgs}}'"

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  if [ ! -f "${ServiceFile}" ]; then
    ${SUDO} tee "${ServiceFile}" > /dev/null << EOF
[Unit]
Description=${ServerName} ACP Server
After=network.target

[Service]
Type=simple
User=${ServiceUser}
Group=${ServiceGroup}
WorkingDirectory=${WorkingDir}
EnvironmentFile=${EnvFile}
ExecStart=${ExecStartCmd}
Restart=${RestartMode}
RestartSec=${RestartSeconds}
StandardOutput=journal
StandardError=journal
ReadWritePaths=${WorkingDir} ${LogPath} ${ConfigDir}

[Install]
WantedBy=multi-user.target
EOF
  fi
else
  if [ ! -f "${ServiceFile}" ]; then
    tee "${ServiceFile}" > /dev/null << EOF
[Unit]
Description=${ServerName} ACP Server
After=network.target

[Service]
Type=simple
WorkingDirectory=${WorkingDir}
EnvironmentFile=${EnvFile}
ExecStart=${ExecStartCmd}
Restart=${RestartMode}
RestartSec=${RestartSeconds}
StandardOutput=journal
StandardError=journal
ReadWritePaths=${WorkingDir} ${LogPath} ${ConfigDir}

[Install]
WantedBy=default.target
EOF
  fi
fi

# ---------------------------------------------------------------------------
# Create logrotate configuration (only if it doesn't exist)
# ---------------------------------------------------------------------------
echo "Creating logrotate configuration..."

LOGROTATE_FILE="/etc/logrotate.d/${ServerName}"

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  if [ ! -f "${LOGROTATE_FILE}" ]; then
    ${SUDO} tee "${LOGROTATE_FILE}" > /dev/null << EOF
${LogPath} {
    daily
    rotate 7
    maxsize 100M
    missingok
    notifempty
    copytruncate
    compress
    delaycompress
    create 644 ${ServiceUser} ${ServiceGroup}
    postrotate
        systemctl restart ${ServerName} > /dev/null 2>&1 || true
    endscript
}
EOF
  else
    echo "  Logrotate config already exists, skipping."
  fi
else
  echo "  Skipping logrotate (requires root access to /etc/logrotate.d/)"
fi

# ---------------------------------------------------------------------------
# Create service account if needed
# ---------------------------------------------------------------------------
if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  echo "Creating system user ${ServiceUser} and setting ownership..."
  if ! id "${ServiceUser}" >/dev/null 2>&1; then
    ${SUDO} useradd -r -s /bin/false -m -d /srv/goose "${ServiceUser}" 2>/dev/null || true
  fi
  if ! getent group "${SharedGroup}" >/dev/null 2>&1; then
    ${SUDO} groupadd --system "${SharedGroup}"
  fi
  ${SUDO} usermod -a -G "${SharedGroup}" "${ServiceUser}"

  ${SUDO} mkdir -p "${WorkingDir}"
  ${SUDO} chown -R "${ServiceUser}:${ServiceGroup}" "${WorkingDir}" 2>/dev/null || true
  ${SUDO} mkdir -p "${ConfigDir}"
  ${SUDO} chown -R "${ServiceUser}:${ServiceGroup}" "${ConfigDir}" 2>/dev/null || true
  GooseHome="$(getent passwd "${ServiceUser}" 2>/dev/null | cut -d: -f6 || true)"
  if [ -n "${GooseHome}" ]; then
    ${SUDO} chown "${ServiceUser}:${ServiceGroup}" "${GooseHome}" 2>/dev/null || true
  fi
  ${SUDO} chown "${ServiceUser}:${ServiceGroup}" "$(dirname "${LogPath}")" 2>/dev/null || true
  ${SUDO} touch "${LogPath}" 2>/dev/null || true
  ${SUDO} chown "${ServiceUser}:${ServiceGroup}" "${LogPath}" 2>/dev/null || true
  if [ -f "${EnvFile}" ]; then
    ${SUDO} chown "${ServiceUser}:${SharedGroup}" "${EnvFile}"
    ${SUDO} chmod 640 "${EnvFile}"
  fi
  apply_env_selinux_context
else
  if [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
    echo "Creating system user ${ServiceUser} (running with privileges)"
    if ! id "${ServiceUser}" >/dev/null 2>&1; then
      ${SUDO} useradd -r -s /bin/false -m -d /srv/goose "${ServiceUser}" 2>/dev/null || true
    fi

    mkdir -p "${WorkingDir}"
    chown -R "${ServiceUser}:${ServiceGroup}" "${WorkingDir}" 2>/dev/null || true
    mkdir -p "${ConfigDir}"
    chown -R "${ServiceUser}:${ServiceGroup}" "${ConfigDir}" 2>/dev/null || true
    GooseHome="$(getent passwd "${ServiceUser}" 2>/dev/null | cut -d: -f6 || true)"
    if [ -n "${GooseHome}" ]; then
      chown "${ServiceUser}:${ServiceGroup}" "${GooseHome}" 2>/dev/null || true
    fi
    chown "${ServiceUser}:${ServiceGroup}" "$(dirname "${LogPath}")" 2>/dev/null || true
    touch "${LogPath}" 2>/dev/null || true
    chown "${ServiceUser}:${ServiceGroup}" "${LogPath}" 2>/dev/null || true
  else
    echo "Running as user: $(whoami). Service will run as current user via systemd user service."
    echo "To run as a dedicated 'goose' user, re-run with --system or as root."
    mkdir -p "${ConfigDir}"
    chown -R "$(whoami):$(id -gn)" "${ConfigDir}" 2>/dev/null || true
    chown "$(whoami):$(id -gn)" "$(dirname "${LogPath}")" 2>/dev/null || true
    touch "${LogPath}" 2>/dev/null || true
    chown "$(whoami):$(id -gn)" "${LogPath}" 2>/dev/null || true
  fi
fi

# ---------------------------------------------------------------------------
# Enable and start service
# ---------------------------------------------------------------------------
echo "Enabling and starting service..."

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ${SUDO} systemctl --system daemon-reload
  ${SUDO} systemctl enable "${ServerName}.service"
  ${SUDO} systemctl restart "${ServerName}.service"
else
  systemctl --user daemon-reload
  systemctl --user enable "${ServerName}.service"
  systemctl --user restart "${ServerName}.service"
fi

# ---------------------------------------------------------------------------
# Wait for goose to be ready
# ---------------------------------------------------------------------------
echo "Waiting for goose ACP server to be ready on port ${GoosePort}..."
GooseReady=false
for i in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${GoosePort}/status" >/dev/null 2>&1; then
    echo "goose ACP server is ready"
    GooseReady=true
    break
  fi
  echo "Waiting... (${i}/30)"
  sleep 2
done
if [ "${GooseReady}" != true ]; then
  echo "Warning: goose did not become ready within 60s."
  if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
    echo "  Check: journalctl -u ${ServerName} -n 50"
  else
    echo "  Check: journalctl --user -u ${ServerName} -n 50"
  fi
fi

# ---------------------------------------------------------------------------
# Final status
# ---------------------------------------------------------------------------
echo ""
echo "Goose service installation complete!"
echo ""
echo "Installation summary:"
echo "  Binary:       ${BinaryPath}"
echo "  Working Dir:  ${WorkingDir}"
echo "  Config Dir:   ${ConfigDir}"
echo "  Config File:  ${ConfigFile}"
echo "  Env File:     ${EnvFile}"
echo "  Log Path:     ${LogPath}"
echo "  Service File: ${ServiceFile}"
echo "  Service User: ${ServiceUser}"
echo "  Service Group: ${ServiceGroup}"
echo "  Goose Port:   ${GoosePort}"
echo "  GOOSE_SERVER__SECRET_KEY: ${GOOSE_SERVER__SECRET_KEY}"
echo "  Bifrost Port: ${BifrostPort}"
echo "  Llama Port:   ${LlamaPort}"
echo "  BIFROST_VK:   ${BIFROST_VK}"
echo "  Llama Model:  ${LlamaModel}"
echo ""
echo "Providers configured:"
echo "  - bifrost (AI Gateway): http://${BifrostHost}:${BifrostPort}/v1"
echo "  - llama-server: http://${LlamaHost}:${LlamaPort}/v1 (model: ${LlamaModel})"
echo ""
echo "MCP servers configured:"
echo "  - bifrost-mcp: http://${BifrostHost}:${BifrostPort}/mcp (Gateway mode)"
echo ""
echo "To start manually:"
echo "  set -a; source \"${EnvFile}\"; set +a; ${BinaryPath} serve --host ${GooseBindHost} --port ${GoosePort}"
echo ""
if command -v systemctl >/dev/null 2>&1; then
  echo "Service status:"
  if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
    ${SUDO} systemctl status "${ServerName}" --no-pager 2>/dev/null || echo "Could not retrieve service status"
  else
    systemctl --user status "${ServerName}" --no-pager 2>/dev/null || echo "Could not retrieve service status"
  fi
fi
