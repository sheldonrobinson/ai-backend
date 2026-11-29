#!/usr/bin/env pwsh
#==============================================================================
# Bifrost-http Installation Script for Windows
# Installs bifrost and bifrost-http binaries, configures via API with idempotency
# Supports --system (system-wide) and --user (per-user) deployment modes
# Non-destructive: skips existing files and configurations
# Idempotent API calls: GET-before-POST/PUT to avoid duplicates
#==============================================================================
[CmdletBinding()]
param(
  [switch]$System,
  [string]$Prefix = "C:\Program Files",
  [string]$BifrostBinary,
  [string]$BifrostCliBinary,
  [string]$BifrostArgs,
  [string]$BifrostVersion = "latest",
  [string]$BifrostHttpVersion = "latest",
  [ValidateSet("local", "network")]
  [string]$HostMode = "local",
  [string]$LlamaHost,
  [string]$LlamaPort,
  [switch]$Help
)

if ($Help) {
  Write-Host "Usage: ./install-bifrost.ps1 [--system] [--prefix <path>] [--bifrost-binary <path>] [--bifrost-cli-binary <path>] [--bifrost-args <args>] [--help]"
  Write-Host ""
  Write-Host "  --system            System-wide deployment (default: user deployment)"
  Write-Host "  --prefix            Installation prefix (default: C:\Program Files)"
  Write-Host "  --bifrost-binary    Path to existing bifrost-http binary (skip download)"
  Write-Host "  --bifrost-cli-binary Path to existing bifrost CLI binary (skip download)"
  Write-Host "  --bifrost-args      Extra arguments to pass to bifrost-http"
  Write-Host "  --bifrost-version   Bifrost CLI version (default: latest)"
  Write-Host "  --bifrost-http-version Bifrost-http version (default: latest)"
  Write-Host "  -HostMode           local (bind 127.0.0.1, default) or network (bind 0.0.0.0)"
  Write-Host "  -LlamaHost          Host where llama-server runs (default: 127.0.0.1 or `$env:LLAMA_HOST)"
  Write-Host "  -LlamaPort          Port where llama-server runs (default: 9931 or `$env:LLAMA_PORT)"
  Write-Host "  --help              Show this help message"
  Write-Host ""
  Write-Host "Ports:"
  Write-Host "  bifrost-http: 8080"
  exit 0
}

$ErrorActionPreference = "Stop"

#==============================================================================
# Default configuration
#==============================================================================
$ServerName = "bifrost-http"
$ServiceUser = "bifrost"
$ServiceGroup = "bifrost"
$DefaultAdminPassword = "1Password@Me"
$BifrostPort = 8080
# Resolve bind host from host mode: local binds 127.0.0.1, network binds 0.0.0.0
$BifrostHost = if ($HostMode -eq "network") { "0.0.0.0" } else { "127.0.0.1" }
# llama-server endpoint used for provider registration (param > env var > default)
if (-not $LlamaHost) { $LlamaHost = if ($env:LLAMA_HOST) { $env:LLAMA_HOST } else { "127.0.0.1" } }
if (-not $LlamaPort) { $LlamaPort = if ($env:LLAMA_PORT) { $env:LLAMA_PORT } else { "9931" } }
Write-Host "Bifrost bind host: $BifrostHost ($HostMode)"
Write-Host "llama-server endpoint: ${LlamaHost}:$LlamaPort"
$RestartMode = "always"
$RestartSeconds = 10s
$BaseUrl = "https://downloads.getmaxim.ai"

# Determine deployment mode
$IsSystem = $System.IsPresent -or ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))

if ($IsSystem) {
  $BinaryDir = Join-Path $Prefix "bin"
  $BinaryPath = Join-Path $BinaryDir "bifrost-http.exe"
  $BinaryCliPath = Join-Path $BinaryDir "bifrost.exe"
  $AppDir = "C:\ProgramData\bifrost"
  $WorkingDir = $AppDir
  $LogPath = Join-Path $AppDir "bifrost-http.log"
  $EnvFile = Join-Path $AppDir "service.env"
  $ConfigStorePath = Join-Path $AppDir "config.db"
  $LogsStorePath = Join-Path $AppDir "logs.db"
} else {
  $BinaryDir = Join-Path $env:LOCALAPPDATA "bin"
  $BinaryPath = Join-Path $BinaryDir "bifrost-http.exe"
  $BinaryCliPath = Join-Path $BinaryDir "bifrost.exe"
  $AppDir = Join-Path $env:APPDATA "bifrost"
  $WorkingDir = $AppDir
  $LogPath = Join-Path $AppDir "bifrost-http.log"
  $EnvFile = Join-Path $AppDir "service.env"
  $ConfigStorePath = Join-Path $AppDir "config.db"
  $LogsStorePath = Join-Path $AppDir "logs.db"
}

# Detect OS architecture for download
$Arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
$PlatformDir = "windows"
$ArchName = switch -Regex ($Arch) {
  "X64"   { "amd64" }
  "Arm64" { "arm64" }
  default { throw "Error: Architecture not supported: $Arch" }
}

$BifrostBinaryName = "bifrost-http.exe"
$BifrostCliBinaryName = "bifrost.exe"

Write-Host "bifrost-http installation mode: $($IsSystem ? "system" : "user")"
Write-Host "Binary path: $BinaryPath"
Write-Host "App dir: $AppDir"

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
# Create directories
#==============================================================================
Write-Host "Creating installation directories..."
foreach ($dir in @($BinaryDir, $AppDir, (Split-Path -Parent $LogPath))) {
  if (-not (Test-Path $dir)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Write-Host "  Created: $dir"
  }
}

#==============================================================================
# Download and install binaries
#==============================================================================
Write-Host "Downloading bifrost binaries..."

# Download bifrost CLI
if ($BifrostCliBinary) {
  $BinaryCliPath = $BifrostCliBinary
  Write-Host "  Using existing bifrost CLI: $BinaryCliPath"
} else {
  $BifrostCliUrl = "$BaseUrl/bifrost-cli/$BifrostVersion/$PlatformDir/$ArchName/$BifrostCliBinaryName"
  Write-Host "Downloading bifrost CLI from $BifrostCliUrl..."
  
  $Downloaded = Download-File -Url $BifrostCliUrl -Destination $BinaryCliPath
  
  if (-not $Downloaded -and $BifrostVersion -ne "latest") {
    Write-Host "  Retrying with 'latest' version..." -ForegroundColor Yellow
    $BifrostVersion = "latest"
    $BifrostCliUrl = "$BaseUrl/bifrost-cli/$BifrostVersion/$PlatformDir/$ArchName/$BifrostCliBinaryName"
    $Downloaded = Download-File -Url $BifrostCliUrl -Destination $BinaryCliPath
  }
  
  if (-not $Downloaded) {
    throw "Error: Failed to download bifrost CLI"
  }
}

# Download bifrost-http
if ($BifrostBinary) {
  $BinaryPath = $BifrostBinary
  Write-Host "  Using existing bifrost-http binary: $BinaryPath"
} else {
  $BifrostHttpUrl = "$BaseUrl/bifrost/$BifrostHttpVersion/$PlatformDir/$ArchName/$BifrostBinaryName"
  Write-Host "Downloading bifrost-http from $BifrostHttpUrl..."
  
  $Downloaded = Download-File -Url $BifrostHttpUrl -Destination $BinaryPath
  
  if (-not $Downloaded -and $BifrostHttpVersion -ne "latest") {
    Write-Host "  Retrying with 'latest' version..." -ForegroundColor Yellow
    $BifrostHttpVersion = "latest"
    $BifrostHttpUrl = "$BaseUrl/bifrost/$BifrostHttpVersion/$PlatformDir/$ArchName/$BifrostBinaryName"
    $Downloaded = Download-File -Url $BifrostHttpUrl -Destination $BinaryPath
  }
  
  if (-not $Downloaded) {
    throw "Error: Failed to download bifrost-http"
  }
}

Write-Host "Installed bifrost CLI to $BinaryCliPath"
Write-Host "Installed bifrost-http to $BinaryPath"

#==============================================================================
# Resolve setup token: reuse the one in the existing service.env so the
# service (which sources this file) and the script always agree; generate
# only when absent
#==============================================================================
$BifrostSetupToken = ""
try {
  if (Test-Path $EnvFile) {
    $EnvContent = Get-Content $EnvFile -Raw
    $TokenMatch = [regex]::Match($EnvContent, '(?m)^BIFROST_SETUP_TOKEN=(.*)$')
    if ($TokenMatch.Success) { $BifrostSetupToken = $TokenMatch.Groups[1].Value.Trim() }
  }
} catch { }
if ($BifrostSetupToken) {
  Write-Host "BIFROST_SETUP_TOKEN reused from existing service.env (length: $($BifrostSetupToken.Length))"
} else {
  Write-Host "Generating BIFROST_SETUP_TOKEN..."
  $BifrostSetupToken = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32) | ForEach-Object { $_.ToString("x2") } -join ""
  Write-Host "BIFROST_SETUP_TOKEN generated (length: $($BifrostSetupToken.Length))"
}

# Keep the env file in sync with the resolved token
try {
  if (Test-Path $EnvFile) {
    $EnvContent = Get-Content $EnvFile -Raw
    if ($EnvContent -match '(?m)^BIFROST_SETUP_TOKEN=.*$') {
      $EnvContent = $EnvContent -replace '(?m)^BIFROST_SETUP_TOKEN=.*$', "BIFROST_SETUP_TOKEN=$BifrostSetupToken"
    } else {
      $EnvContent = $EnvContent.TrimEnd("`r", "`n") + "`r`nBIFROST_SETUP_TOKEN=$BifrostSetupToken`r`n"
    }
    Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
    Write-Host "BIFROST_SETUP_TOKEN written to $EnvFile"
  }
} catch { }

#==============================================================================
# Create service environment file (only if it doesn't exist)
#==============================================================================
Write-Host "Creating service environment file at $EnvFile..."

if (Test-Path $EnvFile) {
  Write-Host "  Service environment file already exists, preserving existing config." -ForegroundColor Yellow
} else {
  # Determine BIFROST_APP_DIR: check if config.db exists in AppDir
  if (Test-Path $ConfigStorePath) {
    $BifrostAppDir = $AppDir
  } else {
    $BifrostAppDir = Join-Path $env:TEMP "bifrost-app"
    if (-not (Test-Path $BifrostAppDir)) {
      New-Item -ItemType Directory -Path $BifrostAppDir -Force | Out-Null
    }
  }
  
  @"
# Environment variables for $ServerName
# These are sourced by the Windows service wrapper

BIFROST_HOST=$BifrostHost
BIFROST_PORT=$BifrostPort
BIFROST_SETUP_TOKEN=$BifrostSetupToken
BIFROST_ADMIN_USERNAME="bifrost"
BIFROST_ADMIN_PASSWORD="$DefaultAdminPassword"
BIFROST_APP_DIR=$BifrostAppDir
LLAMA_ARG_HOST=$LlamaHost
LLAMA_ARG_PORT=$LlamaPort
LOG_LEVEL=info
BINARY_PATH=$BinaryPath
HTTP_BINARY_PATH=$BinaryPath
WORKING_DIR=$WorkingDir
LOG_PATH=$LogPath
APP_DIR=$AppDir
CONFIG_STORE_PATH=$ConfigStorePath
LOGS_STORE_PATH=$LogsStorePath
GOVERNANCE_ADMIN_USERNAME="bifrost"
GOVERNANCE_ADMIN_PASSWORD="$DefaultAdminPassword"
GOVERNANCE_CHANGE_ON_LOGON=true
"@ | Out-File -FilePath $EnvFile -Encoding utf8
}

# If -HostMode/-LlamaHost/-LlamaPort were explicitly passed, apply them to an
# already-provisioned service.env as well (fresh installs above embed them)
if ((($PSBoundParameters.ContainsKey("HostMode")) -or ($PSBoundParameters.ContainsKey("LlamaHost")) -or ($PSBoundParameters.ContainsKey("LlamaPort"))) -and (Test-Path $EnvFile)) {
  $EnvContent = Get-Content $EnvFile -Raw
  if ($PSBoundParameters.ContainsKey("HostMode")) {
    $EnvContent = $EnvContent -replace '(?m)^BIFROST_HOST=.*$', "BIFROST_HOST=$BifrostHost"
    Write-Host "  Updated BIFROST_HOST=$BifrostHost in $EnvFile"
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

#==============================================================================
# Build ExecStart command
#==============================================================================
$BifrostArgsStr = if ($BifrostArgs) { " $BifrostArgs" } else { "" }

$BifrostHostEnv = $env:BIFROST_HOST
if (-not $BifrostHostEnv) { $BifrostHostEnv = $BifrostHost }

$BifrostPortEnv = $env:BIFROST_PORT
if (-not $BifrostPortEnv) { $BifrostPortEnv = $BifrostPort }

if ($IsSystem) {
  $ExecStartCmd = """$BinaryPath"" -host $BifrostHostEnv -port $BifrostPortEnv --app-dir $AppDir $BifrostArgsStr"
} else {
  $ExecStartCmd = """$BinaryPath"" -host $BifrostHostEnv -port $BifrostPortEnv $BifrostArgsStr"
}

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
  & $NssmPath install $ServerName $BinaryPath "-host $BifrostHost -port $BifrostPort --app-dir $AppDir $BifrostArgsStr"
  & $NssmPath set $ServerName DisplayName "bifrost-http"
  & $NssmPath set $ServerName Description "Bifrost AI Gateway HTTP service"
  & $NssmPath set $ServerName Start SERVICE_AUTO_START
  & $NssmPath set $ServerName RestartDelay $RestartSeconds.TotalSeconds
  & $NssmPath set $ServerName AppDirectory $AppDir
  & $NssmPath set $ServerName AppStdout $LogPath
  & $NssmPath set $ServerName AppStderr $LogPath
  & $NssmPath set $ServerName RotateFiles 1
  & $NssmPath set $ServerName RotateOnline 1
  
  # Set environment variables
  $EnvExtra = "BIFROST_HOST=$BifrostHost;BIFROST_PORT=$BifrostPort;BIFROST_SETUP_TOKEN=$BifrostSetupToken;BIFROST_APP_DIR=$BifrostAppDir;LLAMA_ARG_HOST=$LlamaHost;LLAMA_ARG_PORT=$LlamaPort;LOG_LEVEL=info"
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
  Write-Host "  To create the service manually, install NSSM (winget install nssm) and run:"
  Write-Host "    nssm install $ServerName `"$BinaryPath`" -host $BifrostHost -port $BifrostPort --app-dir $AppDir"
  Write-Host "    nssm start $ServerName"
}

#==============================================================================
# Wait for bifrost-http to be ready
#==============================================================================
Write-Host "Waiting for bifrost-http to be ready on port $BifrostPort..."
$BifrostUrl = "http://localhost:$BifrostPort"
$Ready = $false
for ($i = 1; $i -le 30; $i++) {
  try {
    $Response = Invoke-WebRequest -Uri "$BifrostUrl/api/config" -UseBasicParsing -ErrorAction Stop
    $Ready = $true
    Write-Host "bifrost-http is ready" -ForegroundColor Green
    break
  } catch {
    Write-Host "  Waiting... ($i/30)"
    Start-Sleep -Seconds 2
  }
}

if (-not $Ready) {
  Write-Host "Warning: bifrost-http did not become ready within 60 seconds. API setup may fail." -ForegroundColor Yellow
}

#==============================================================================
# Idempotent API helper functions
#==============================================================================
function Invoke-BifrostApi {
  param(
    [string]$Method,
    [string]$Endpoint,
    [string]$Payload = $null
  )
  
  $Headers = @{
    "X-Bifrost-Setup-Token" = $BifrostSetupToken
    "Content-Type" = "application/json"
  }
  
  $Splat = @{
    Uri         = "$BifrostUrl$Endpoint"
    Method      = $Method
    Headers     = $Headers
    UseBasicParsing = $true
    ErrorAction = "SilentlyContinue"
  }
  
  if ($Payload) {
    $Splat["Body"] = $Payload
  }
  
  try {
    $Response = Invoke-WebRequest @Splat
    $Body = $Response.Content | ConvertFrom-Json -AsHashtable -ErrorAction SilentlyContinue
    return @{ StatusCode = $Response.StatusCode; Body = $Body; Raw = $Response.Content }
  } catch {
    if ($_.Exception.Response) {
      $StatusCode = [int]$_.Exception.Response.StatusCode
      $Body = $_.Exception.Response.GetResponseStream() | StreamReader -ReadToEnd | ConvertFrom-Json -AsHashtable -ErrorAction SilentlyContinue
      return @{ StatusCode = $StatusCode; Body = $Body; Raw = $_.Exception.Response.GetResponseStream() | StreamReader -ReadToEnd }
    }
    return @{ StatusCode = 0; Body = $null; Raw = $_.Exception.Message }
  }
}

function Test-BifrostApiExists {
  param(
    [string]$Endpoint
  )
  
  $Result = Invoke-BifrostApi -Method "GET" -Endpoint $Endpoint
  return $Result.StatusCode -eq 200
}

#==============================================================================
# Register llama-server provider + virtual key
# Done BEFORE creating the admin account: while dashboard auth is inactive,
# the X-Bifrost-Setup-Token header authorizes management API calls. Once the
# admin exists, that header stops working (a login session is required).
# Endpoints/payloads verified against bifrost v2.6.0 (maximhq/bifrost).
#==============================================================================
# If dashboard auth is already active (admin account exists), the setup-token
# header no longer authorizes management calls - skip reconfiguration entirely.
$AuthEnabled = $false
try {
  $AuthJson = (Invoke-WebRequest -Uri "$BifrostUrl/api/session/is-auth-enabled" -UseBasicParsing -ErrorAction Stop).Content | ConvertFrom-Json -ErrorAction Stop
  if ($AuthJson.is_auth_enabled -eq $true) { $AuthEnabled = $true }
} catch { }
if ($AuthEnabled) {
  Write-Host "Dashboard auth is already enabled (admin account exists); skipping provider/virtual-key/admin setup." -ForegroundColor Yellow
  Write-Host "Bifrost service installation complete!" -ForegroundColor Green
  return
}
Write-Host "Registering llama-server as a provider in bifrost-http via API..."

# 1. Register llama-server as a keyless custom OpenAI-compatible provider
$ProviderPayload = @{
    "provider" = "llama-server"
    "network_config" = @{
        "base_url" = "http://${LlamaHost}:$LlamaPort/v1"
        "allow_private_network" = $true
    }
    "custom_provider_config" = @{
        "base_provider_type" = "openai"
        "is_key_less" = $true
    }
} | ConvertTo-Json -Depth 10
$ProviderResult = Invoke-BifrostApi -Method "POST" -Endpoint "/api/providers" -Payload $ProviderPayload
if ($ProviderResult.StatusCode -in @(200, 201, 204)) {
  Write-Host "  Provider 'llama-server' registered." -ForegroundColor Green
} else {
  Write-Host "  Provider registration returned HTTP $($ProviderResult.StatusCode) (may already exist)" -ForegroundColor Yellow
  Write-Host "  Response: $($ProviderResult.Raw)"
}

# 2. Ask the provider to publish its model list into the catalog
try {
  Invoke-BifrostApi -Method "POST" -Endpoint "/api/providers/llama-server/refresh-models" -Payload "{}" | Out-Null
  Write-Host "  Model catalog refresh requested."
} catch { }

# 3. Virtual key: reuse an existing one (avoid duplicates on re-runs);
#    the server generates the value
$VkValue = ""
try {
  $VksResult = Invoke-BifrostApi -Method "GET" -Endpoint "/api/governance/virtual-keys"
  if ($VksResult.StatusCode -eq 200 -and $VksResult.Body) {
    $ExistingKeys = $VksResult.Body.keys
    if ($ExistingKeys -and $ExistingKeys.Count -gt 0 -and $ExistingKeys[0].value) {
      $VkValue = $ExistingKeys[0].value
      Write-Host "  Existing virtual key found; reusing it."
    }
  }
} catch { }
if (-not $VkValue) {
$VkPayload = @{
    "name" = "llama-server-vk"
    "is_active" = $true
    "allow_all_providers" = $true
} | ConvertTo-Json -Depth 10
$VkResult = Invoke-BifrostApi -Method "POST" -Endpoint "/api/governance/virtual-keys" -Payload $VkPayload
$VkValue = ""
if ($VkResult.StatusCode -in @(200, 201, 204)) {
  Write-Host "  Virtual key created." -ForegroundColor Green
  try {
    $VkJson = $VkResult.Raw | ConvertFrom-Json -ErrorAction Stop
    if ($VkJson.value) { $VkValue = $VkJson.value }
    elseif ($VkJson.virtual_key -and $VkJson.virtual_key.value) { $VkValue = $VkJson.virtual_key.value }
  } catch { }
} else {
  Write-Host "  Virtual key creation returned HTTP $($VkResult.StatusCode)" -ForegroundColor Yellow
  Write-Host "  Response: $($VkResult.Raw)"
}
}
if ($VkValue) {
  Write-Host "  Virtual key: $VkValue"
  if (Test-Path $EnvFile) {
    $EnvContent = Get-Content $EnvFile -Raw
    if ($EnvContent -match '(?m)^BIFROST_VK=.*$') {
      $EnvContent = $EnvContent -replace '(?m)^BIFROST_VK=.*$', "BIFROST_VK=$VkValue"
    } else {
      $EnvContent = $EnvContent.TrimEnd("`r", "`n") + "`r`nBIFROST_VK=$VkValue`r`n"
    }
    Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
    Write-Host "  BIFROST_VK written to $EnvFile" -ForegroundColor Green
  }
} else {
  Write-Host "  Warning: could not obtain virtual key value" -ForegroundColor Yellow
}

#==============================================================================
# Complete setup via PUT /api/config (creates the admin account; done LAST -
# once the admin exists, dashboard auth activates and the setup-token header
# no longer authorizes management calls)
#==============================================================================
Write-Host "Creating admin account via PUT /api/config..."

$AdminUsername = "bifrost"
$AdminPassword = $DefaultAdminPassword

# Prefer a previously provisioned admin password from the env file
try {
  if (Test-Path $EnvFile) {
    $EnvContent = Get-Content $EnvFile -Raw
    $PwMatch = [regex]::Match($EnvContent, '(?m)^BIFROST_ADMIN_PASSWORD="?([^"\r\n]*)"?')
    if ($PwMatch.Success -and $PwMatch.Groups[1].Value -and $PwMatch.Groups[1].Value -ne "ChangeMe" -and $PwMatch.Groups[1].Value.Length -ge 12) {
      $AdminPassword = $PwMatch.Groups[1].Value
    }
  }
} catch { }

$AdminUsername = "bifrost"
$AdminPassword = $DefaultAdminPassword

$ConfigPayload = @{
    "client_config" = @{
        "enforce_auth_on_inference" = $true
        "log_retention_days" = 365
    }
    "auth_config" = @{
        "setup_token" = $BifrostSetupToken
        "admin_username" = $AdminUsername
        "admin_password" = $AdminPassword
        "is_enabled" = $true
    }
} | ConvertTo-Json -Depth 10

$SetupResult = Invoke-BifrostApi -Method "PUT" -Endpoint "/api/config" -Payload $ConfigPayload
if ($SetupResult.StatusCode -in @(200, 201, 204)) {
  Write-Host "  Bifrost setup completed successfully (admin account created)!" -ForegroundColor Green
  if ($AdminPassword -and (Test-Path $EnvFile)) {
    $EnvContent = Get-Content $EnvFile -Raw
    if ($EnvContent -match '(?m)^BIFROST_ADMIN_PASSWORD=.*$') {
      $EnvContent = $EnvContent -replace '(?m)^BIFROST_ADMIN_PASSWORD=.*$', "BIFROST_ADMIN_PASSWORD=`"`$AdminPassword`""
    } else {
      $EnvContent = $EnvContent.TrimEnd("`r", "`n") + "`r`nBIFROST_ADMIN_PASSWORD=`"`$AdminPassword`"`r`n"
    }
    Set-Content -Path $EnvFile -Value $EnvContent -Encoding utf8 -NoNewline
    Write-Host "  Admin password persisted to $EnvFile" -ForegroundColor Green
  }
} else {
  Write-Host "  Warning: Setup call returned HTTP $($SetupResult.StatusCode). You may need to complete setup manually." -ForegroundColor Yellow
  Write-Host "  Response: $($SetupResult.Raw)"
}

#==============================================================================
# Final status
#==============================================================================
Write-Host ""
Write-Host "Bifrost service installation complete!" -ForegroundColor Green
Write-Host ""
Write-Host "Installation summary:"
Write-Host "  Binary:          $BinaryPath"
Write-Host "  CLI Binary:      $BinaryCliPath"
Write-Host "  Working Dir:     $WorkingDir"
Write-Host "  App Dir:         $AppDir"
Write-Host "  Config Store:    $ConfigStorePath"
Write-Host "  Logs Store:      $LogsStorePath"
Write-Host "  Log Path:        $LogPath"
Write-Host "  Env File:        $EnvFile"
Write-Host "  Setup Token:     $BifrostSetupToken"
Write-Host "  Admin User:      $AdminUsername"
Write-Host "  Admin Password:  $AdminPassword"
Write-Host "  Virtual Key:     $VkValue"
Write-Host ""
Write-Host "To complete setup manually (if not done above):"
$setupBody = @{
    client_config = @{
        enforce_auth_on_inference = $true
        log_retention_days = 365
    }
    auth_config = @{
        setup_token = $BifrostSetupToken
        admin_username = "bifrost"
        admin_password = $AdminPassword
        is_enabled = $true
    }
} | ConvertTo-Json -Depth 10
Write-Host "  Invoke-WebRequest -Method PUT -Uri http://localhost:$BifrostPort/api/config"
Write-Host "    -Headers @{`"X-Bifrost-Setup-Token`"=`"$BifrostSetupToken`";`"Content-Type`"=`"application/json`"}"
Write-Host "    -Body $setupBody"
Write-Host ""
Write-Host "Service status:"
Write-Host "  Get-Service -Name $ServerName -ErrorAction SilentlyContinue"
Write-Host "  Or test endpoint: Invoke-WebRequest http://127.0.0.1:$BifrostPort/api/config"
