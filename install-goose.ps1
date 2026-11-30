#!/usr/bin/env pwsh
#==============================================================================
# Goose Installation Script for Windows
# Installs goose as ACP server, configures providers (bifrost, llama-server)
# and MCP servers (bifrost Gateway)
# Supports --system (system-wide) and --user (per-user) deployment modes
# Non-destructive: skips existing files and configurations
#==============================================================================
[CmdletBinding()]
param(
  [switch]$System,
  [string]$GooseBinary,
  [string]$GooseArgs,
  [string]$BifrostHost,
  [string]$BifrostPort,
  [string]$LlamaHost,
  [string]$LlamaPort,
  [ValidateSet("local", "network")]
  [string]$HostMode = "local",
  [switch]$Help
)

if ($Help) {
  Write-Host "Usage: ./install-goose.ps1 [--system] [--goose-binary <path>] [--goose-args <args>] [endpoint options] [--help]"
  Write-Host ""
  Write-Host "  --system         System-wide deployment (default: user deployment)"
  Write-Host "  --goose-binary   Path to existing goose binary (skip download)"
  Write-Host "  --goose-args     Extra arguments to pass to goose serve"
  Write-Host "  -HostMode        local (bind 127.0.0.1, default) or network (bind 0.0.0.0)"
  Write-Host "  --help           Show this help message"
  Write-Host ""
  Write-Host "Endpoint options (default 127.0.0.1; env vars BIFROST_HOST/BIFROST_PORT/LLAMA_HOST/LLAMA_PORT):"
  Write-Host "  -BifrostHost     Host where bifrost-http runs (e.g. 127.0.0.1 or a remote host)"
  Write-Host "  -BifrostPort     Port where bifrost-http runs (default: 8080)"
  Write-Host "  -LlamaHost       Host where llama-server runs (e.g. 127.0.0.1 or a remote host)"
  Write-Host "  -LlamaPort       Port where llama-server runs (default: 9931)"
  Write-Host ""
  Write-Host "Ports:"
  Write-Host "  goose: 3284"
  Write-Host "  bifrost-http: 8080"
  Write-Host "  llama-server: 9931"
  exit 0
}

$ErrorActionPreference = "Stop"

#==============================================================================
# Default configuration
#==============================================================================
$ServerName = "goose"
$ServiceUser = "goose"
$ServiceGroup = "goose"
$GoosePort = 3284
# bifrost/llama endpoints (param > env var > default)
if (-not $BifrostHost) { $BifrostHost = if ($env:BIFROST_HOST) { $env:BIFROST_HOST } else { "127.0.0.1" } }
if (-not $BifrostPort) { $BifrostPort = if ($env:BIFROST_PORT) { $env:BIFROST_PORT } else { "8080" } }
if (-not $LlamaHost) { $LlamaHost = if ($env:LLAMA_HOST) { $env:LLAMA_HOST } else { "127.0.0.1" } }
if (-not $LlamaPort) { $LlamaPort = if ($env:LLAMA_PORT) { $env:LLAMA_PORT } else { "9931" } }
Write-Host "bifrost endpoint: ${BifrostHost}:$BifrostPort"
Write-Host "llama-server endpoint: ${LlamaHost}:$LlamaPort"
# Resolve goose bind host from host mode
$GooseBindHost = if ($HostMode -eq "network") { "0.0.0.0" } else { "127.0.0.1" }
Write-Host "Goose bind host: $GooseBindHost ($HostMode)"
$RestartMode = "always"
$RestartSeconds = 10s

# Determine deployment mode
$IsSystem = $System.IsPresent -or ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))

if ($IsSystem) {
  $BinaryDir = "C:\Program Files\goose"
  $BinaryPath = Join-Path $BinaryDir "goose.exe"
  $WorkingDir = "C:\ProgramData\goose"
  $ConfigDir = "C:\ProgramData\goose\config"
  $ConfigFile = Join-Path $ConfigDir "init-config.yaml"
  $LogPath = Join-Path $WorkingDir "goose.log"
  $EnvFile = Join-Path $ConfigDir "goose.env"
} else {
  $BinaryDir = Join-Path $env:LOCALAPPDATA "bin"
  $BinaryPath = Join-Path $BinaryDir "goose.exe"
  $WorkingDir = Join-Path $env:APPDATA "goose"
  $ConfigDir = Join-Path $env:APPDATA "goose\config"
  $ConfigFile = Join-Path $ConfigDir "init-config.yaml"
  $LogPath = Join-Path $WorkingDir "goose.log"
  $EnvFile = Join-Path $ConfigDir "goose.env"
}

Write-Host "goose installation mode: $($IsSystem ? "system" : "user")"
Write-Host "Binary path: $BinaryPath"
Write-Host "Config file: $ConfigFile"
Write-Host "Working dir: $WorkingDir"

#==============================================================================
# Download helper
#==============================================================================
function Download-File {
  param(
    [string]$Url,
    [string]$Destination
  )
  
  if (Test-Path $Destination) {
    Write-Host "  File already exists at $Destination, skipping download."
    return $true
  }
  
  Write-Host "  Downloading from $Url..."
  try {
    $ProgressPreference = "SilentlyContinue"
    Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -ErrorAction Stop
    $ProgressPreference = "Continue"
    return $true
  } catch {
    Write-Host "  Failed to download $Url : $_" -ForegroundColor Yellow
    return $false
  }
}

#==============================================================================
# Detect and install goose binary
#==============================================================================
Write-Host "Detecting goose binary..."

$GooseBinaryFound = $false

# Check for existing goose binary
if ($GooseBinary) {
  $BinaryPath = $GooseBinary
  $GooseBinaryFound = $true
  Write-Host "  Using existing goose binary: $BinaryPath"
} elseif (Get-Command goose -ErrorAction SilentlyContinue) {
  $BinaryPath = (Get-Command goose).Source
  $GooseBinaryFound = $true
  Write-Host "Found goose in PATH: $BinaryPath"
} elseif (Test-Path "$env:LOCALAPPDATA\bin\goose.exe") {
  $BinaryPath = "$env:LOCALAPPDATA\bin\goose.exe"
  $GooseBinaryFound = $true
  Write-Host "Found goose at $env:LOCALAPPDATA\bin\goose.exe"
} elseif (Test-Path "C:\Program Files\goose\goose.exe") {
  $BinaryPath = "C:\Program Files\goose\goose.exe"
  $GooseBinaryFound = $true
  Write-Host "Found goose at C:\Program Files\goose\goose.exe"
}

# If not found, download from GitHub releases
if (-not $GooseBinaryFound) {
  Write-Host "Goose binary not found. Downloading from GitHub releases..."
  
  $Arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
  $OsName = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
  
  $GooseArch = switch -Regex ($Arch) {
    "X64"   { "x86_64" }
    "Arm64" { "aarch64" }
    default { throw "Error: Architecture not supported: $Arch" }
  }
  
  $GooseOs = "windows"

  # Map arch to the release target triple (no 'stable' tag exists on the repo;
  # resolve the latest release tag from the GitHub API instead)
  $GooseTarget = switch ($GooseArch) {
    "x86_64"  { "x86_64-pc-windows-msvc" }
    default   { throw "Error: No published Windows release asset for architecture: $GooseArch (only x86_64 is published)" }
  }

  $GooseRepo = "aaif-goose/goose"
  try {
    $LatestRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/$GooseRepo/releases/latest" -ErrorAction Stop
    $GooseTag = $LatestRelease.tag_name
  } catch {
    $GooseTag = $null
  }
  if (-not $GooseTag) {
    Write-Host "Warning: Could not detect latest goose release, falling back to pinned version v1.61.1" -ForegroundColor Yellow
    $GooseTag = "v1.61.1"
  }

  $GooseUrl = "https://github.com/$GooseRepo/releases/download/$GooseTag/goose-$GooseTarget.zip"

  $TempDir = Join-Path $env:TEMP "goose-install-$(Get-Random)"
  New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

  $GooseArchiveDest = Join-Path $TempDir "goose.zip"

  if (-not (Download-File -Url $GooseUrl -Destination $GooseArchiveDest)) {
    throw "Error: Failed to download goose from $GooseUrl"
  }

  Expand-Archive -Path $GooseArchiveDest -DestinationPath $TempDir -Force
  $ExtractedGoose = Get-ChildItem -Path $TempDir -Recurse -Filter "goose.exe" | Select-Object -First 1
  if (-not $ExtractedGoose) {
    throw "Error: 'goose.exe' not found inside downloaded archive $GooseArchiveDest"
  }
  $GooseDownloadDest = $ExtractedGoose.FullName

  $BinaryPathForInstall = $GooseDownloadDest
} else {
  $BinaryPathForInstall = $BinaryPath
}

# Verify binary
if (-not (Test-Path $BinaryPathForInstall)) {
  throw "Error: Goose binary not found at $BinaryPathForInstall"
}

Write-Host "Goose binary: $BinaryPathForInstall"

#==============================================================================
# Install binary
#==============================================================================
Write-Host "Installing goose binary..."

if (-not (Test-Path $BinaryDir)) {
  New-Item -ItemType Directory -Path $BinaryDir -Force | Out-Null
}

if (Test-Path $BinaryPath) {
  Write-Host "  Binary already exists at $BinaryPath, keeping existing." -ForegroundColor Yellow
} else {
  Write-Host "Installing goose to $BinaryPath..."
  Copy-Item -Path $BinaryPathForInstall -Destination $BinaryPath -Force
}

if (-not (Test-Path $BinaryPath)) {
  throw "Error: Goose not installed at $BinaryPath"
}

Write-Host "Goose binary found at $BinaryPath"

#==============================================================================
# Create directories
#==============================================================================
foreach ($dir in @($WorkingDir, $ConfigDir, (Split-Path -Parent $LogPath))) {
  if (-not (Test-Path $dir)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
  }
}

#==============================================================================
# Discover bifrost virtual key and llama-server model dynamically
#==============================================================================
$BifrostBaseUrl = "http://${BifrostHost}:$BifrostPort"
$LlamaBaseUrl = "http://${LlamaHost}:$LlamaPort"
$JqCommand = Get-Command jq -ErrorAction SilentlyContinue

# Read BIFROST_SETUP_TOKEN and BIFROST_VK from bifrost env file if available
# (the VK is persisted there by install-bifrost.ps1 at creation time; reading
# it avoids the API because the setup-token header stops working once an
# admin account exists)
$BifrostSetupToken = ""
$BifrostVkFromFile = ""
$BifrostEnvFile = Join-Path $env:APPDATA "bifrost\service.env"
if (-not (Test-Path $BifrostEnvFile)) {
  $BifrostEnvFile = "C:\ProgramData\bifrost\service.env"
}
if (Test-Path $BifrostEnvFile) {
  $EnvContent = Get-Content $BifrostEnvFile -Raw
  $Match = [regex]::Match($EnvContent, '(?m)^BIFROST_SETUP_TOKEN=(.*)$')
  if ($Match.Success) {
    $BifrostSetupToken = $Match.Groups[1].Value.Trim()
  }
  $VkMatch = [regex]::Match($EnvContent, '(?m)^BIFROST_VK=(.*)$')
  if ($VkMatch.Success) {
    $BifrostVkFromFile = $VkMatch.Groups[1].Value.Trim()
  }
}

# Use the VK persisted in bifrost's service.env when available; otherwise
# fall back to the governance API (works only before an admin account exists)
$BifrostVk = $BifrostVkFromFile
if ($BifrostVk) {
  Write-Host "BIFROST_VK loaded from $BifrostEnvFile"
} else {
Write-Host "Discovering bifrost virtual key from $BifrostBaseUrl..."

try {
  $VkResponse = Invoke-WebRequest -Uri "$BifrostBaseUrl/api/governance/virtual-keys" `
    -Headers @{ "X-Bifrost-Setup-Token" = $BifrostSetupToken } `
    -UseBasicParsing -ErrorAction Stop
  if ($JqCommand) {
    $JqVkFilter = 'if type == "array" then .[0].value // empty elif type == "object" then .keys[0].value // empty else empty end'
    $DiscoveredVk = $VkResponse.Content | & $JqCommand -r $JqVkFilter 2>$null
    if ($LASTEXITCODE -eq 0 -and $DiscoveredVk) {
      $BifrostVk = ([string]($DiscoveredVk | Select-Object -First 1)).Trim()
      Write-Host "  Discovered BIFROST_VK from API using jq"
    }
  } else {
    $VkData = $VkResponse.Content | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
    if ($VkData) {
      # Native PowerShell fallback; jq remains the preferred structured parser.
      $Keys = $null
      if ($VkData.PSObject.Properties.Name -contains "keys") {
        $Keys = $VkData.keys
      } elseif ($VkData -is [array]) {
        $Keys = $VkData
      }
      if ($Keys -and $Keys.Count -gt 0) {
        $BifrostVk = $Keys[0].value
        Write-Host "  Discovered BIFROST_VK from API"
      }
    }
  }
} catch {
  Write-Host "  Warning: Could not discover BIFROST_VK from bifrost-http API" -ForegroundColor Yellow
}

if (-not $BifrostVk) {
  Write-Host "  Warning: Could not discover BIFROST_VK from bifrost-http API" -ForegroundColor Yellow
  Write-Host "  Ensure bifrost-http is running and setup is complete"
  Write-Host "  goose will start, but bifrost inference calls will fail auth until the"
  Write-Host "  key is set in the goose config (api_key / x-bf-vk) and $EnvFile."
  $BifrostVk = "CHANGE_ME"
}
}

Write-Host "BIFROST_VK: $BifrostVk"

# Discover llama-server model from /v1/models endpoint
$LlamaModel = "ggml-org/gemma-4-E2B-it-GGUF:Q4_0"
Write-Host "Discovering llama-server model from $LlamaBaseUrl/v1/models..."

try {
  $ModelsResponse = Invoke-WebRequest -Uri "$LlamaBaseUrl/v1/models" -UseBasicParsing -ErrorAction Stop
  if ($JqCommand) {
    $DiscoveredModel = $ModelsResponse.Content | & $JqCommand -r '.data[0].id // empty' 2>$null
    if ($LASTEXITCODE -eq 0 -and $DiscoveredModel) {
      $LlamaModel = ([string]($DiscoveredModel | Select-Object -First 1)).Trim()
      Write-Host "  Discovered model using jq: $LlamaModel"
    }
  } else {
    $ModelsData = $ModelsResponse.Content | ConvertFrom-Json -ErrorAction Stop
    if ($ModelsData -and $ModelsData.PSObject.Properties.Name -contains "data") {
      $FirstModel = $ModelsData.data[0]
      if ($FirstModel -and $FirstModel.id) {
        $LlamaModel = $FirstModel.id
        Write-Host "  Discovered model: $LlamaModel"
      }
    }
  }
} catch {
  Write-Host "  Warning: Could not discover model from llama-server, using default: $LlamaModel" -ForegroundColor Yellow
}

Write-Host "Llama model: $LlamaModel"

# Configure ACP authentication, preserving the existing secret on reruns.
$GooseServerSecretKey = ""
$GooseSecretGenerated = $false
if (Test-Path $EnvFile) {
  $SecretMatch = Select-String -Path $EnvFile -Pattern '^GOOSE_SERVER__SECRET_KEY=(.*)$' | Select-Object -Last 1
  if ($SecretMatch) {
    $GooseServerSecretKey = $SecretMatch.Matches[0].Groups[1].Value.Trim()
  }
}
if ([string]::IsNullOrWhiteSpace($GooseServerSecretKey)) {
  $SecretBytes = New-Object byte[] 32
  $Random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $Random.GetBytes($SecretBytes)
  } finally {
    $Random.Dispose()
  }
  $GooseServerSecretKey = "sk-goi-" + (($SecretBytes | ForEach-Object { $_.ToString("x2") }) -join "")
  $GooseSecretGenerated = $true
  Write-Host "Generated GOOSE_SERVER__SECRET_KEY for ACP authentication."
} else {
  Write-Host "Reusing GOOSE_SERVER__SECRET_KEY from the existing service environment."
}

#==============================================================================
# Create service environment file (only if it doesn't exist)
#==============================================================================
Write-Host "Creating service environment file at $EnvFile..."

if (Test-Path $EnvFile) {
  Write-Host "  Service environment file already exists, preserving existing config." -ForegroundColor Yellow
} else {
  @"
# Environment variables for $ServerName
# Sourced by the Windows service wrapper

GOOSE_PORT=$GoosePort
GOOSE_HOST=$GooseBindHost
GOOSE_PATH_ROOT=$WorkingDir
GOOSE_WORKING_DIR=$WorkingDir
GOOSE_CONFIG_DIR=$ConfigDir
GOOSE_LOG_PATH=$LogPath
GOOSE_SERVER__SECRET_KEY=$GooseServerSecretKey
BIFROST_HOST=$BifrostHost
BIFROST_PORT=$BifrostPort
BIFROST_VK=$BifrostVk
LLAMA_ARG_HOST=$LlamaHost
LLAMA_ARG_PORT=$LlamaPort
LOG_LEVEL=info
"@ | Out-File -FilePath $EnvFile -Encoding utf8
}

# Add the secret to installations created before ACP authentication was
# configured, and replace an empty placeholder if one was present.
if ($GooseSecretGenerated) {
  $EnvContent = Get-Content $EnvFile -Raw
  if ($EnvContent -match '(?m)^GOOSE_SERVER__SECRET_KEY=.*$') {
    $EnvContent = $EnvContent -replace '(?m)^GOOSE_SERVER__SECRET_KEY=.*$', "GOOSE_SERVER__SECRET_KEY=$GooseServerSecretKey"
    Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
  } else {
    Add-Content -Path $EnvFile -Value "GOOSE_SERVER__SECRET_KEY=$GooseServerSecretKey" -Encoding utf8
  }
}

# If endpoint options were explicitly passed, apply them to an
# already-provisioned goose.env as well (fresh installs above embed them)
if ((($PSBoundParameters.ContainsKey("HostMode")) -or ($PSBoundParameters.ContainsKey("BifrostHost")) -or ($PSBoundParameters.ContainsKey("BifrostPort")) -or ($PSBoundParameters.ContainsKey("LlamaHost")) -or ($PSBoundParameters.ContainsKey("LlamaPort"))) -and (Test-Path $EnvFile)) {
$EnvContent = Get-Content $EnvFile -Raw
  if ($PSBoundParameters.ContainsKey("HostMode")) {
    $EnvContent = $EnvContent -replace '(?m)^GOOSE_HOST=.*$', "GOOSE_HOST=$GooseBindHost"
    Write-Host "  Updated GOOSE_HOST=$GooseBindHost in $EnvFile"
    if (Test-Path $ConfigFile) {
      $ConfigContent = Get-Content $ConfigFile -Raw
      $ConfigContent = $ConfigContent -replace '(?m)^GOOSE_HOST:.*$', "GOOSE_HOST: $GooseBindHost"
      Set-Content -Path $ConfigFile -Value $ConfigContent -Encoding utf8 -NoNewline
      Write-Host "  Updated GOOSE_HOST: $GooseBindHost in $ConfigFile"
    }
  }
  if ($PSBoundParameters.ContainsKey("BifrostHost")) {
    $EnvContent = $EnvContent -replace '(?m)^BIFROST_HOST=.*$', "BIFROST_HOST=$BifrostHost"
    Write-Host "  Updated BIFROST_HOST=$BifrostHost in $EnvFile"
  }
  if ($PSBoundParameters.ContainsKey("BifrostPort")) {
    $EnvContent = $EnvContent -replace '(?m)^BIFROST_PORT=.*$', "BIFROST_PORT=$BifrostPort"
    Write-Host "  Updated BIFROST_PORT=$BifrostPort in $EnvFile"
  }
  if ($PSBoundParameters.ContainsKey("LlamaHost")) {
    $EnvContent = $EnvContent -replace '(?m)^LLAMA_ARG_HOST=.*$', "LLAMA_ARG_HOST=$LlamaHost"
    Write-Host "  Updated LLAMA_ARG_HOST=$LlamaHost in $EnvFile"
  }
  if ($PSBoundParameters.ContainsKey("LlamaPort")) {
    $EnvContent = $EnvContent -replace '(?m)^LLAMA_ARG_PORT=.*$', "LLAMA_ARG_PORT=$LlamaPort"
    Write-Host "  Updated LLAMA_ARG_PORT=$LlamaPort in $EnvFile"
  }
  Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
}

# Sync the discovered virtual key into existing env/config files. Bifrost may
# regenerate it (for example after a DB reset), leaving stale credentials here.
if ((Test-Path $EnvFile) -and $BifrostVk -and $BifrostVk -ne "CHANGE_ME") {
  $EnvContent = Get-Content $EnvFile -Raw
  $VkLine = [regex]::Match($EnvContent, '(?m)^BIFROST_VK=(.*)$')
  if ($VkLine.Success) {
    if ($VkLine.Groups[1].Value.Trim() -ne $BifrostVk) {
      $EnvContent = $EnvContent -replace '(?m)^BIFROST_VK=.*$', "BIFROST_VK=$BifrostVk"
      Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
      Write-Host "  Updated BIFROST_VK in $EnvFile"
    }
  } else {
    Add-Content -Path $EnvFile -Value "BIFROST_VK=$BifrostVk" -Encoding utf8
    Write-Host "  Added BIFROST_VK to $EnvFile"
  }

  if (Test-Path $ConfigFile) {
    $ConfigContent = Get-Content $ConfigFile -Raw
    $UpdatedConfig = $ConfigContent -replace 'api_key: "sk-bf-[^"]*"', "api_key: `"$BifrostVk`""
    $UpdatedConfig = $UpdatedConfig -replace 'x-bf-vk: "[^"]*"', "x-bf-vk: `"$BifrostVk`""
    if ($UpdatedConfig -ne $ConfigContent) {
      Set-Content -Path $ConfigFile -Value $UpdatedConfig -Encoding utf8 -NoNewline
      Write-Host "  Updated BIFROST_VK in $ConfigFile"
    }
  }
}

#==============================================================================
# Create goose configuration YAML (only if it doesn't exist)
#==============================================================================
Write-Host "Creating goose configuration at $ConfigFile..."

if (Test-Path $ConfigFile) {
  Write-Host "  Service config file already exists, preserving existing config." -ForegroundColor Yellow
} else {
  $ConfigContent = @"
# Goose Configuration
# Generated by install-goose.ps1

GOOSE_TELEMETRY_ENABLED: false
GOOSE_PORT: $GoosePort
GOOSE_HOST: $GooseBindHost

# Provider: bifrost (AI Gateway)
providers:
  bifrost:
    enabled: true
    model: default
    base_url: http://${BifrostHost}:$BifrostPort/v1
    api_key: "$BifrostVk"
    configured: true

# Provider: llama-server (local inference)
  llama-server:
    enabled: true
    model: $LlamaModel
    base_url: http://${LlamaHost}:$LlamaPort/v1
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
    url: http://${BifrostHost}:$BifrostPort/mcp
    headers:
      x-bf-vk: "$BifrostVk"
    timeout: 300
    bundled: null

OPENAI_BASE_URL: http://${BifrostHost}:$BifrostPort/v1
OPENAI_HOST: http://${BifrostHost}:$BifrostPort
OPENAI_TIMEOUT: '600'
OPENAI_BASE_PATH: v1/chat/completions
LLAMA_HOST: http://${LlamaHost}:$LlamaPort
GOOSE_THINKING_EFFORT: max
GOOSE_AUTO_COMPACT_TOKEN_LIMIT: 800000
"@
  $ConfigContent | Out-File -FilePath $ConfigFile -Encoding utf8
}

Write-Host "Goose configuration written to $ConfigFile"

#==============================================================================
# Create Windows service using NSSM
#==============================================================================
Write-Host "Creating Windows service..."

$NssmPath = Get-Command nssm -ErrorAction SilentlyContinue
if (-not $NssmPath) {
  Write-Host "NSSM not found. Installing via winget..." -ForegroundColor Yellow
    if ($System) {
      winget install nssm --scope machine --accept-package-agreements --accept-source-agreements 2>$null
    } else {
      winget install nssm --accept-package-agreements --accept-source-agreements 2>$null
    }
  $NssmPath = Get-Command nssm -ErrorAction SilentlyContinue
  if (-not $NssmPath) {
    Write-Host "Warning: NSSM installation via winget failed. Service will not be created automatically." -ForegroundColor Yellow
  }
}

if ($NssmPath) {
  Write-Host "  Using NSSM at $NssmPath to create service $ServerName..."
  
  # Stop and remove existing service
  & $NssmPath stop $ServerName 2>$null
  & $NssmPath remove $ServerName -confirm 2>$null
  
  # Create service
  $GooseArgsStr = if ($GooseArgs) { " $GooseArgs" } else { "" }
  & $NssmPath install $ServerName $BinaryPath "serve --host $GooseBindHost --port $GoosePort$GooseArgsStr"
  & $NssmPath set $ServerName DisplayName "goose ACP Server"
  & $NssmPath set $ServerName Description "Goose AI Agent ACP server"
  & $NssmPath set $ServerName Start SERVICE_AUTO_START
  & $NssmPath set $ServerName RestartDelay $RestartSeconds.TotalSeconds
  & $NssmPath set $ServerName AppDirectory $WorkingDir
  & $NssmPath set $ServerName AppStdout $LogPath
  & $NssmPath set $ServerName AppStderr $LogPath
  & $NssmPath set $ServerName RotateFiles 1
  & $NssmPath set $ServerName RotateOnline 1
  
  # Set environment variables
  $EnvExtra = "GOOSE_SERVER__SECRET_KEY=$GooseServerSecretKey;GOOSE_PORT=$GoosePort;GOOSE_HOST=$GooseBindHost;GOOSE_PATH_ROOT=$WorkingDir;BIFROST_HOST=$BifrostHost;BIFROST_PORT=$BifrostPort;BIFROST_VK=$BifrostVk;LLAMA_ARG_HOST=$LlamaHost;LLAMA_ARG_PORT=$LlamaPort;LOG_LEVEL=info"
  & $NssmPath set $ServerName EnvExtra $EnvExtra
  
  # Start the service
  try {
    & $NssmPath start $ServerName
    Write-Host "  Service $ServerName started." -ForegroundColor Green
  } catch {
    Write-Host "  Warning: Could not start service $ServerName. You may need to start it manually." -ForegroundColor Yellow
  }
} else {
  Write-Host "  NSSM not available. Service not created automatically." -ForegroundColor Yellow
  Write-Host "  Install NSSM (winget install nssm), then rerun this installer to create the service."
}

#==============================================================================
# Wait for goose to be ready
#==============================================================================
Write-Host "Waiting for goose ACP server to be ready on port $GoosePort..."
$Ready = $false
for ($i = 1; $i -le 30; $i++) {
  try {
    $Response = Invoke-WebRequest -Uri "http://127.0.0.1:$GoosePort/status" -UseBasicParsing -ErrorAction Stop
    $Ready = $true
    Write-Host "goose ACP server is ready" -ForegroundColor Green
    break
  } catch {
    Write-Host "  Waiting... ($i/30)"
    Start-Sleep -Seconds 2
  }
}

if (-not $Ready) {
  Write-Host "Warning: goose did not become ready within 60 seconds." -ForegroundColor Yellow
  Write-Host "  Check the goose log at $LogPath"
}

#==============================================================================
# Final status
#==============================================================================
Write-Host ""
Write-Host "Goose service installation complete!" -ForegroundColor Green
Write-Host ""
Write-Host "Installation summary:"
Write-Host "  Binary:       $BinaryPath"
Write-Host "  Working Dir:  $WorkingDir"
Write-Host "  Config Dir:   $ConfigDir"
Write-Host "  Config File:  $ConfigFile"
Write-Host "  Env File:     $EnvFile"
Write-Host "  Log Path:     $LogPath"
Write-Host "  Goose Port:   $GoosePort"
Write-Host "  GOOSE_SERVER__SECRET_KEY: $GooseServerSecretKey"
Write-Host "  Bifrost Port: $BifrostPort"
Write-Host "  Llama Port:   $LlamaPort"
Write-Host "  BIFROST_VK:   $BifrostVk"
Write-Host "  Llama Model:  $LlamaModel"
Write-Host ""
Write-Host "Providers configured:"
Write-Host "  - bifrost (AI Gateway): http://${BifrostHost}:$BifrostPort/v1"
Write-Host "  - llama-server: http://${LlamaHost}:$LlamaPort/v1 (model: $LlamaModel)"
Write-Host ""
Write-Host "MCP servers configured:"
Write-Host "  - bifrost-mcp: http://${BifrostHost}:$BifrostPort/mcp (Gateway mode)"
Write-Host ""
Write-Host "To start manually:"
Write-Host "  `$env:GOOSE_SERVER__SECRET_KEY = (Get-Content '$EnvFile' | Select-String '^GOOSE_SERVER__SECRET_KEY=(.*)$').Matches.Groups[1].Value"
Write-Host "  & `"$BinaryPath`" serve --host $GooseBindHost --port $GoosePort"
Write-Host ""
Write-Host "Service status:"
Write-Host "  Get-Service -Name $ServerName -ErrorAction SilentlyContinue"
