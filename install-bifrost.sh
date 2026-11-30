#!/bin/bash
# Bifrost Service Installation Script with --system support
set -euo pipefail

# ---------------------------------------------------------------------------
# Default configuration
# ---------------------------------------------------------------------------
PREFIX="/usr/local"
ServerName="bifrost-http"
ServiceUser="bifrost"
ServiceGroup="bifrost"
SharedGroup="ai-users"
SystemDeployment=false
BinaryDir="${PREFIX}/bin"
BinaryPath="${BinaryDir}/bifrost-http"
BinaryCliPath="${BinaryDir}/bifrost"
WorkingDir="${HOME}/.config/bifrost"
LogPath="${HOME}/.local/state/bifrost/bifrost-http.log"
EnvFile="${WorkingDir}/service.env"
RestartMode="always"
RestartSeconds="10s"

# Bind host: local binds 127.0.0.1, network binds 0.0.0.0
HostMode="local"
HostModeSet=false

# llama-server endpoint used for provider registration (CLI option > env var > default)
LlamaHost="${LLAMA_HOST:-127.0.0.1}"
LlamaPort="${LLAMA_PORT:-9931}"
LlamaHostSet=false
LlamaPortSet=false

BASE_URL="https://downloads.getmaxim.ai"
BifrostVersion="latest"
BifrostHttpVersion="latest"

# Platform detection
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)

case "${ARCH}" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
esac

case "${OS}" in
  linux) PlatformDir="linux" ;;
  darwin) PlatformDir="darwin" ;;
  mingw*|msys*|cygwin*|windows) PlatformDir="windows" ;;
esac

# Binary names based on platform
if [ "${PlatformDir}" = "windows" ]; then
  BifrostBinaryName="bifrost.exe"
  BifrostHttpBinaryName="bifrost-http.exe"
else
  BifrostBinaryName="bifrost"
  BifrostHttpBinaryName="bifrost-http"
fi

# ---------------------------------------------------------------------------
# Parse command line arguments
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      PREFIX="$2"
      BinaryDir="${PREFIX}/bin"
      BinaryPath="${BinaryDir}/bifrost-http"
      BinaryCliPath="${BinaryDir}/bifrost"
      WorkingDir="${HOME}/.config/bifrost"
      LogPath="${HOME}/.local/state/bifrost/bifrost-http.log"
      EnvFile="${WorkingDir}/service.env"
      shift 2
      ;;
    --system)
      SystemDeployment=true
      shift
      ;;
    --bifrost-binary)
      BinaryPath="$2"
      shift 2
      ;;
    --bifrost-cli-binary)
      BinaryCliPath="$2"
      shift 2
      ;;
    --bifrost-args)
      BifrostArgs="$2"
      shift 2
      ;;
    --host-mode)
      case "$2" in
        local|network) HostMode="$2"; HostModeSet=true ;;
        *) echo "Error: --host-mode must be 'local' or 'network'" >&2; exit 1 ;;
      esac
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
  PREFIX="/usr/local"
  BinaryDir="${PREFIX}/bin"
  BinaryPath="${BinaryDir}/bifrost-http"
  BinaryCliPath="${BinaryDir}/bifrost"
  WorkingDir="/var/lib/bifrost"
  LogPath="/var/log/bifrost-http.log"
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

# Resolve bifrost bind host from host mode
if [ "${HostMode}" = "network" ]; then
  BindHost="0.0.0.0"
else
  BindHost="127.0.0.1"
fi
echo "Bifrost bind host: ${BindHost} (${HostMode})"
echo "llama-server endpoint: ${LlamaHost}:${LlamaPort}"


# ---------------------------------------------------------------------------
# Detect bifrost version from latest-release endpoint
# ---------------------------------------------------------------------------
echo "Detecting latest bifrost release version..."
if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  DetectedVersion=$(curl -fsSL "https://getbifrost.ai/latest-release" 2>/dev/null | jq -r '.name // "latest"' 2>/dev/null) || DetectedVersion="latest"
else
  DetectedVersion=""
fi

# Resolve the download version for an artifact: only use the pinned release tag
# if it is actually published on the CDN (the CLI is not always published under
# the same tag as bifrost-http); otherwise fall back to 'latest'.
resolve_version() {
  local artifact="$1" binary="$2" version="$3"
  if [ -n "${version}" ] && [ "${version}" != "latest" ] \
     && curl -fsSI --max-time 15 "${BASE_URL}/${artifact}/${version}/${PlatformDir}/${ARCH}/${binary}" >/dev/null 2>&1; then
    echo "${version}"
  else
    echo "latest"
  fi
}

BifrostVersion=$(resolve_version "bifrost-cli" "${BifrostBinaryName}" "${DetectedVersion}")
BifrostHttpVersion=$(resolve_version "bifrost" "${BifrostHttpBinaryName}" "${DetectedVersion}")
echo "Using bifrost version: ${BifrostVersion}"
echo "Using bifrost-http version: ${BifrostHttpVersion}"

# ---------------------------------------------------------------------------
# Download and install binaries
# ---------------------------------------------------------------------------
echo "Downloading bifrost binaries..."

# Create installation directories
mkdir -p "${BinaryDir}"
LogDir=$(dirname "${LogPath}")
if [ ! -d "$LogDir" ]; then
    echo "Creating $LogDir ..."
    mkdir -p "$(dirname "${LogPath}")"
fi
mkdir -p "${WorkingDir}"

# Download bifrost CLI
BifrostUrl="${BASE_URL}/bifrost-cli/${BifrostVersion}/${PlatformDir}/${ARCH}/${BifrostBinaryName}"
echo "Downloading bifrost CLI from ${BifrostUrl}..."
if [ ! -x "${BinaryCliPath}" ]; then
  if ! curl -fsSL -o "${BinaryCliPath}" "${BifrostUrl}"; then
    echo "Warning: Failed to download bifrost CLI from ${BifrostUrl}, trying 'latest' version..."
    BifrostVersion="latest"
    BifrostUrl="${BASE_URL}/bifrost-cli/${BifrostVersion}/${PlatformDir}/${ARCH}/${BifrostBinaryName}"
    if ! curl -fsSL -o "${BinaryCliPath}" "${BifrostUrl}"; then
      echo "Error: Failed to download bifrost CLI from ${BifrostUrl}"
      exit 1
    fi
  fi
fi
chmod +x "${BinaryCliPath}"
echo "Installed bifrost CLI to ${BinaryCliPath}"

# Download bifrost-http
BifrostHttpUrl="${BASE_URL}/bifrost/${BifrostHttpVersion}/${PlatformDir}/${ARCH}/${BifrostHttpBinaryName}"
echo "Downloading bifrost-http from ${BifrostHttpUrl}..."
if [ ! -x "${BinaryPath}" ]; then
  if ! curl -fsSL -o "${BinaryPath}" "${BifrostHttpUrl}"; then
    echo "Warning: Failed to download bifrost-http from ${BifrostHttpUrl}, trying 'latest' version..."
    BifrostHttpVersion="latest"
    BifrostHttpUrl="${BASE_URL}/bifrost/${BifrostHttpVersion}/${PlatformDir}/${ARCH}/${BifrostHttpBinaryName}"
    if ! curl -fsSL -o "${BinaryPath}" "${BifrostHttpUrl}"; then
      echo "Error: Failed to download bifrost-http from ${BifrostHttpUrl}"
      exit 1
    fi
  fi
fi
chmod +x "${BinaryPath}"
echo "Installed bifrost-http to ${BinaryPath}"

# ---------------------------------------------------------------------------
# Configure setup token (reuse the one already provisioned in the service env
# file on re-runs, so the PUT /api/config call matches the running service)
# ---------------------------------------------------------------------------
echo "Configuring BIFROST_SETUP_TOKEN..."
if [ -f "${EnvFile}" ]; then
  BIFROST_SETUP_TOKEN="$(grep -E '^BIFROST_SETUP_TOKEN=' "${EnvFile}" | tail -n1 | cut -d= -f2- || true)"
fi
if [ -z "${BIFROST_SETUP_TOKEN:-}" ]; then
  if command -v openssl >/dev/null 2>&1; then
    BIFROST_SETUP_TOKEN=$(openssl rand -hex 32)
  else
    BIFROST_SETUP_TOKEN=$(head -c 32 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 32)
  fi
  echo "BIFROST_SETUP_TOKEN generated (length: ${#BIFROST_SETUP_TOKEN})"
else
  echo "BIFROST_SETUP_TOKEN reused from existing service.env (length: ${#BIFROST_SETUP_TOKEN})"
fi
export BIFROST_SETUP_TOKEN

# Keep the env file in sync with the resolved token so the service (which
# sources this file at start) and the script always agree - the file may
# predate this run or lack the line entirely
if [ -f "${EnvFile}" ]; then
  if grep -q '^BIFROST_SETUP_TOKEN=' "${EnvFile}"; then
    sed -i "s|^BIFROST_SETUP_TOKEN=.*|BIFROST_SETUP_TOKEN=${BIFROST_SETUP_TOKEN}|" "${EnvFile}"
  else
    echo "BIFROST_SETUP_TOKEN=${BIFROST_SETUP_TOKEN}" >> "${EnvFile}"
  fi
  echo "BIFROST_SETUP_TOKEN written to ${EnvFile}"
fi
# ---------------------------------------------------------------------------
# Create service environment file (only if it doesn't exist)
# ---------------------------------------------------------------------------
echo "Creating service environment file at ${EnvFile}..."

if [ -f "${EnvFile}" ]; then
  echo "  Service environment file already exists, preserving existing config."
else
  cat > "${EnvFile}" << EOF
# Environment variables for ${ServerName}
# These are sourced by the systemd service ExecStart

BIFROST_HOST=${BindHost}
BIFROST_PORT=8080
BIFROST_SETUP_TOKEN=${BIFROST_SETUP_TOKEN}
BIFROST_ADMIN_USERNAME="bifrost"
BIFROST_ADMIN_PASSWORD="1Password@Me"
LLAMA_ARG_HOST=${LlamaHost}
LLAMA_ARG_PORT=${LlamaPort}
LOG_LEVEL=info
BINARY_PATH=${BinaryPath}
HTTP_BINARY_PATH=${BinaryPath}
WORKING_DIR=${WorkingDir}
LOG_PATH=${LogPath}
GOVERNANCE_ADMIN_USERNAME="bifrost"
GOVERNANCE_ADMIN_PASSWORD="1Password@Me"
GOVERNANCE_CHANGE_ON_LOGON=true
EOF
fi

# Keep the file private while writing; system deployments grant shared read
# access after the ai-users group is configured below.
chmod 600 "${EnvFile}"

# If host/llama options were explicitly passed, apply them to an
# already-provisioned service.env as well (fresh installs above embed them)
if [ -f "${EnvFile}" ]; then
  if [ "${HostModeSet}" = true ]; then
    sed -i "s|^BIFROST_HOST=.*|BIFROST_HOST=${BindHost}|" "${EnvFile}"
    echo "  Updated BIFROST_HOST=${BindHost} in ${EnvFile}"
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

# ---------------------------------------------------------------------------
# Build ExecStart command
# ---------------------------------------------------------------------------
# Build extra args string if provided
BifrostArgsStr="${BifrostArgs:-}"

# Build ExecStart command
# Note: systemd expands ${VAR} from the unit's environment (EnvironmentFile
# provides BIFROST_PORT); shell-style ${VAR:-default} is not supported.
ExecStartCmd="bash -c 'source ${EnvFile}; exec ${BinaryPath} -host \${BIFROST_HOST} -port \${BIFROST_PORT}'"

if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  ExecStartCmd="bash -c 'source ${EnvFile}; exec ${BinaryPath} -host \${BIFROST_HOST} -port \${BIFROST_PORT}'"
fi

# ---------------------------------------------------------------------------
# Create systemd service (only if it doesn't exist)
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

# Create basic service file from scratch (only if it doesn't exist)
if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
  if [ ! -f "${ServiceFile}" ]; then
    ${SUDO} tee "${ServiceFile}" > /dev/null << EOF
[Unit]
Description=${ServerName}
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
ReadWritePaths=${WorkingDir} ${LogPath}

[Install]
WantedBy=multi-user.target
EOF
  fi
else
  if [ ! -f "${ServiceFile}" ]; then
    tee "${ServiceFile}" > /dev/null << EOF
[Unit]
Description=${ServerName}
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
ReadWritePaths=${WorkingDir} ${LogPath}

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
  echo "Creating service account..."
  if ! id "${ServiceUser}" >/dev/null 2>&1; then
    ${SUDO} useradd -r -s /bin/false -m -d /srv/bifrost "${ServiceUser}" 2>/dev/null || true
  fi
  if ! getent group "${SharedGroup}" >/dev/null 2>&1; then
    ${SUDO} groupadd --system "${SharedGroup}"
  fi
  ${SUDO} usermod -a -G "${SharedGroup}" "${ServiceUser}"

  ${SUDO} chown "${ServiceUser}:${ServiceGroup}" "${WorkingDir}" 2>/dev/null || true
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
      useradd -r -s /bin/false -m -d /srv/bifrost "${ServiceUser}" 2>/dev/null || true
    fi

    chown "${ServiceUser}:${ServiceGroup}" "${WorkingDir}" 2>/dev/null || true
    chown "${ServiceUser}:${ServiceGroup}" "$(dirname "${LogPath}")" 2>/dev/null || true
    touch "${LogPath}" 2>/dev/null || true
    chown "${ServiceUser}:${ServiceGroup}" "${LogPath}" 2>/dev/null || true
    if [ -f "${EnvFile}" ]; then
      chown "${ServiceUser}:${ServiceGroup}" "${EnvFile}" 2>/dev/null || true
    fi
  else
    echo "Running as user: $(whoami). Service will run as current user via systemd user service."
    echo "To run as a dedicated 'bifrost' user, re-run with --system or as root."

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
  systemctl --user start "${ServerName}.service"
fi

# ---------------------------------------------------------------------------
# Wait for bifrost-http to be ready
# ---------------------------------------------------------------------------
echo "Waiting for bifrost-http to be ready on port ${BIFROST_PORT:-8080}..."
BifrostPort="${BIFROST_PORT:-8080}"
for i in $(seq 1 30); do
  if curl -fsS -H "X-Bifrost-Setup-Token: ${BIFROST_SETUP_TOKEN}" "http://127.0.0.1:${BifrostPort}/api/config" >/dev/null 2>&1; then
    echo "bifrost-http is ready"
    break
  fi
  echo "Waiting... (${i}/30)"
  sleep 2
done

# ---------------------------------------------------------------------------
# Register llama-server provider + virtual key
# Done BEFORE creating the admin account: while dashboard auth is inactive,
# the X-Bifrost-Setup-Token header authorizes management API calls. Once the
# admin exists, that header stops working (a login session is required).
# Endpoints/payloads verified against bifrost v2.6.0 (maximhq/bifrost).
# ---------------------------------------------------------------------------
SETUP_TOKEN="${BIFROST_SETUP_TOKEN}"
BifrostApiUrl="http://127.0.0.1:${BifrostPort}"
ADMIN_USERNAME="bifrost"
ADMIN_PASSWORD=""

# Load a previously provisioned admin password from the env file (stored
# quoted); ignore the placeholder default since it fails bifrost's password
# policy (>=12 chars, one number, one special character)
if [ -f "${EnvFile}" ]; then
  ADMIN_PASSWORD="$(grep -E '^BIFROST_ADMIN_PASSWORD=' "${EnvFile}" | tail -n1 | cut -d= -f2- | tr -d '"' || true)"
  case "${ADMIN_PASSWORD}" in
    ChangeMe) ADMIN_PASSWORD="" ;;
  esac
  [ ${#ADMIN_PASSWORD} -ge 12 ] || ADMIN_PASSWORD=""
fi

# If dashboard auth is already active (admin exists), the setup-token header
# no longer authorizes management calls - skip reconfiguration entirely.
AuthEnabled=""
if command -v curl >/dev/null 2>&1; then
  AuthEnabled=$(curl -s --max-time 10 "${BifrostApiUrl}/api/session/is-auth-enabled" 2>/dev/null | grep -o '"is_auth_enabled"[[:space:]]*:[[:space:]]*true' | head -n1 || true)
fi

if [ "${AuthEnabled}" = "true" ]; then
  echo "Dashboard auth is already enabled (admin account exists); skipping provider/virtual-key/admin setup."
elif command -v curl >/dev/null 2>&1; then
  # Generate a strong admin password if none was provisioned yet
  if [ -z "${ADMIN_PASSWORD}" ]; then
    if command -v openssl >/dev/null 2>&1; then
      ADMIN_PASSWORD="Bf!$(openssl rand -hex 10)"
    else
      ADMIN_PASSWORD="Bf!$(head -c 24 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 16)"
    fi
    echo "Generated admin password (>=12 chars, number, special character)."
  fi

  # 1. Register llama-server as a keyless custom OpenAI-compatible provider
  echo "Registering llama-server as a provider..."
  ProviderPayload=$(cat << EOF
{
  "provider": "llama-server",
  "network_config": {
    "base_url": "http://${LlamaHost}:${LlamaPort}/v1",
    "allow_private_network": true
  },
  "custom_provider_config": {
    "base_provider_type": "openai",
    "is_key_less": true
  }
}
EOF
)
  ProviderResponse=$(curl -s -w "\n%{http_code}" -X POST "${BifrostApiUrl}/api/providers" \
    -H "X-Bifrost-Setup-Token: ${SETUP_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "${ProviderPayload}" 2>/dev/null) || true
  ProviderCode=$(echo "${ProviderResponse}" | tail -n1)
  ProviderBody=$(echo "${ProviderResponse}" | sed '$d')
  echo "  Provider registration HTTP code: ${ProviderCode}"
  if [ "${ProviderCode}" != "200" ] && [ "${ProviderCode}" != "201" ]; then
    echo "  Provider registration response: ${ProviderBody}"
  fi

  # 2. Ask the provider to publish its model list into the catalog
  echo "  Refreshing llama-server model catalog..."
  curl -s -X POST "${BifrostApiUrl}/api/providers/llama-server/refresh-models" \
    -H "X-Bifrost-Setup-Token: ${SETUP_TOKEN}" \
    -H "Content-Type: application/json" >/dev/null 2>&1 || true

  # 3. Virtual key: reuse an existing one (avoid duplicates on re-runs);
  #    the server generates the value
  echo "Configuring virtual key..."
  VK_VALUE=""
  VKsResponse=$(curl -s "${BifrostApiUrl}/api/governance/virtual-keys" \
    -H "X-Bifrost-Setup-Token: ${SETUP_TOKEN}" 2>/dev/null) || true
  VK_VALUE=$(echo "${VKsResponse}" | grep -o '"value"[: ]*"[^"]*"' | head -n1 | sed 's/.*: *"//; s/"$//' || true)
  if [ -n "${VK_VALUE}" ]; then
    echo "  Existing virtual key found; reusing it."
  fi
  if [ -z "${VK_VALUE}" ]; then
  VkPayload='{"name": "llama-server-vk", "is_active": true, "allow_all_providers": true}'
  VkResponse=$(curl -s -w "\n%{http_code}" -X POST "${BifrostApiUrl}/api/governance/virtual-keys" \
    -H "X-Bifrost-Setup-Token: ${SETUP_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "${VkPayload}" 2>/dev/null) || true
  VkCode=$(echo "${VkResponse}" | tail -n1)
  VkBody=$(echo "${VkResponse}" | sed '$d')
  echo "  Virtual key creation HTTP code: ${VkCode}"

  VK_VALUE=""
  if [ "${VkCode}" = "200" ] || [ "${VkCode}" = "201" ]; then
    if command -v jq >/dev/null 2>&1; then
      VK_VALUE=$(echo "${VkBody}" | jq -r '.value // .virtual_key.value // empty' 2>/dev/null) || true
    fi
    if [ -z "${VK_VALUE}" ]; then
      VK_VALUE=$(echo "${VkBody}" | grep -o '"value"[: ]*"[^"]*"' | head -n1 | sed 's/.*: *"//; s/"$//' || true)
    fi
  fi
  fi
  if [ -n "${VK_VALUE}" ]; then
    echo "  Virtual key configured: ${VK_VALUE}"
    # Persist for the goose installer (it reads this env file)
    if [ -f "${EnvFile}" ]; then
      if grep -q '^BIFROST_VK=' "${EnvFile}"; then
        sed -i "s|^BIFROST_VK=.*|BIFROST_VK=${VK_VALUE}|" "${EnvFile}"
      else
        echo "BIFROST_VK=${VK_VALUE}" >> "${EnvFile}"
      fi
      echo "  BIFROST_VK written to ${EnvFile}"
    fi
  else
    echo "  Warning: could not obtain virtual key value from response: ${VkBody}"
  fi
  # ---------------------------------------------------------------------------
  # Complete setup via PUT /api/config (creates the admin account; done LAST -
  # once the admin exists, dashboard auth activates and the setup-token header
  # no longer authorizes management calls)
  # ---------------------------------------------------------------------------
  echo "Creating admin account via PUT /api/config..."

CONFIG_PAYLOAD=$(cat << EOF
{
  "client_config": {
    "enforce_auth_on_inference": true,
    "log_retention_days": 365
  },
  "auth_config": {
    "setup_token": "${SETUP_TOKEN}",
    "admin_username": "${ADMIN_USERNAME}",
    "admin_password": "${ADMIN_PASSWORD}",
    "is_enabled": true
  }
}
EOF
)

  SetupResponse=$(curl -s -w "\n%{http_code}" -X PUT "${BifrostApiUrl}/api/config" \
    -H "X-Bifrost-Setup-Token: ${SETUP_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "${CONFIG_PAYLOAD}" 2>/dev/null) || true

  SetupHttpCode=$(echo "${SetupResponse}" | tail -n1)
  SetupBody=$(echo "${SetupResponse}" | sed '$d')

  echo "Setup response HTTP code: ${SetupHttpCode}"
  echo "Setup response body: ${SetupBody}"

  if [ "${SetupHttpCode}" = "200" ] || [ "${SetupHttpCode}" = "201" ] || [ "${SetupHttpCode}" = "204" ]; then
    echo "Bifrost setup completed successfully (admin account created)!"
  else
    echo "Warning: Setup call returned HTTP ${SetupHttpCode}. You may need to complete setup manually."
  fi
else
  echo "curl not available. Skipping provider/virtual-key/admin setup."
fi

# Persist the admin password to the env file for the record (and re-runs)
if [ -n "${ADMIN_PASSWORD}" ] && [ -f "${EnvFile}" ]; then
  if grep -q '^BIFROST_ADMIN_PASSWORD=' "${EnvFile}"; then
    sed -i "s|^BIFROST_ADMIN_PASSWORD=.*|BIFROST_ADMIN_PASSWORD=\"${ADMIN_PASSWORD}\"|" "${EnvFile}"
  else
    echo "BIFROST_ADMIN_PASSWORD=\"${ADMIN_PASSWORD}\"" >> "${EnvFile}"
  fi
  echo "Admin password persisted to ${EnvFile}"
fi

# Re-apply shared access after all in-place environment file updates.
if [ "${SYSTEM_DEPLOYMENT}" = true ] && [ -f "${EnvFile}" ]; then
  ${SUDO} chown "${ServiceUser}:${SharedGroup}" "${EnvFile}"
  ${SUDO} chmod 640 "${EnvFile}"
  apply_env_selinux_context
fi

# ---------------------------------------------------------------------------
# Final status
# ---------------------------------------------------------------------------
echo ""
echo "Bifrost service installation complete!"
echo ""
echo "Installation summary:"
echo "  Binary:          ${BinaryPath}"
echo "  CLI Binary:      ${BinaryCliPath}"
echo "  Working Dir:     ${WorkingDir}"
echo "  Log Path:        ${LogPath}"
echo "  Env File:        ${EnvFile}"
echo "  Service File:    ${ServiceFile}"
echo "  Setup Token:     ${BIFROST_SETUP_TOKEN}"
echo "  Admin User:      ${ADMIN_USERNAME}"
echo "  Admin Password:  ${ADMIN_PASSWORD}"
echo ""
echo "To complete setup manually (if not done above):"
echo "  curl -X PUT http://127.0.0.1:${BifrostPort}/api/config \\"
echo "    -H \"X-Bifrost-Setup-Token: ${BIFROST_SETUP_TOKEN}\" \\"
echo "    -H \"Content-Type: application/json\" \\"
echo "    -d '{\"client_config\": {\"enforce_auth_on_inference\": true, \"log_retention_days\": 365}, \"auth_config\": {\"setup_token\": \"${BIFROST_SETUP_TOKEN}\", \"admin_username\": \"bifrost\", \"admin_password\": \"${ADMIN_PASSWORD}\", \"is_enabled\": true}}'"
echo ""
if command -v systemctl >/dev/null 2>&1; then
  echo "Service status:"
  if [ "${SYSTEM_DEPLOYMENT}" = true ]; then
    ${SUDO} systemctl status "${ServerName}" --no-pager 2>/dev/null || echo "Could not retrieve service status"
  else
    systemctl --user status "${ServerName}" --no-pager 2>/dev/null || echo "Could not retrieve service status"
  fi
fi
