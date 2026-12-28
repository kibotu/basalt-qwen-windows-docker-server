#requires -RunAsAdministrator
<#
.SYNOPSIS
One-time Windows setup for Basalt: checks Docker/GPU/storage, creates the config from
basalt_config.default.json and a fresh API key, builds the image and downloads the model packs
if missing, configures the firewall, then starts the container through Switch-Basalt.ps1.
Safe to rerun: existing config, key, image, packs, data and firewall rule are reused or updated.
#>
[CmdletBinding()]
param(
    [int]$HostPort = 0,
    [int]$MinimumFreeGB = 140,
    [switch]$SkipGpuTest,
    [switch]$SkipWait,
    [switch]$RegenerateApiKey,
    [switch]$AllowSystemDrive,
    [switch]$RebuildImage
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Basalt-Common.ps1")

if ($HostPort -le 0) { $HostPort = $Script:BasaltHostPort }
$Paths = Get-BasaltPaths
$ContainerName = $Script:BasaltContainer
$Image = $Script:BasaltImage
$FirewallRuleName = "Basalt API TCP $HostPort"

function Step([string]$Message) {
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Fail([string]$Message) {
    Write-Host "`nERROR: $Message" -ForegroundColor Red
    exit 1
}

function Invoke-Native {
    param([scriptblock]$Command)

    $PreviousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Command 2>&1 | ForEach-Object { $_.ToString() }
    }
    finally {
        $ErrorActionPreference = $PreviousEap
    }
}

function New-ApiKey {
    $Bytes = New-Object byte[] 32
    $Rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $Rng.GetBytes($Bytes)
    }
    finally {
        $Rng.Dispose()
    }

    return -join ($Bytes | ForEach-Object { $_.ToString("x2") })
}

function Test-BasaltPack {
    param($Pack)

    $File = Join-Path $Paths.Models $Pack.File
    if (-not (Test-Path -LiteralPath $File)) { return $false }
    return ((Get-Item -LiteralPath $File).Length -eq [int64]$Pack.Size)
}

# The build must use the pinned tag: a stale basalt-src would be compiled and tagged as the new version.
function Set-BasaltSource {
    if (-not (Test-Path -LiteralPath (Join-Path $Paths.Source "Dockerfile"))) {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            Fail "git not found and $($Paths.Source) is missing. Install git, then rerun."
        }
        Write-Host "Cloning $($Script:BasaltRepoUrl) at $($Script:BasaltReleaseTag) ..."
        git clone --depth 1 --branch $Script:BasaltReleaseTag $Script:BasaltRepoUrl $Paths.Source
        if ($LASTEXITCODE -ne 0) { Fail "git clone failed. If $($Paths.Source) exists but is incomplete, delete it and rerun." }
        return
    }

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Fail "git not found, so the version of $($Paths.Source) cannot be verified. Install git, then rerun."
    }

    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $Tag = "$(git -C $Paths.Source describe --tags --exact-match 2>$null)".Trim()
        if ($LASTEXITCODE -ne 0) { $Tag = "" }
        if ($Tag -ne $Script:BasaltReleaseTag) {
            Write-Host "$($Paths.Source) is at '$Tag', but the scripts pin $($Script:BasaltReleaseTag). Fetching that tag ..." -ForegroundColor Yellow
            git -C $Paths.Source fetch --depth 1 origin tag $Script:BasaltReleaseTag
            if ($LASTEXITCODE -ne 0) { Fail "Could not fetch $($Script:BasaltReleaseTag). Delete basalt-src and rerun to re-clone." }
            git -C $Paths.Source checkout $Script:BasaltReleaseTag
            if ($LASTEXITCODE -ne 0) { Fail "Could not check out $($Script:BasaltReleaseTag) in basalt-src (local changes?). Delete the folder and rerun to re-clone." }
        }
    }
    finally {
        $ErrorActionPreference = $Previous
    }
}

Write-Host "==========================================" -ForegroundColor Green
Write-Host "       BASALT WINDOWS INSTALLER"
Write-Host "==========================================" -ForegroundColor Green
Write-Host "Image         : $Image"
Write-Host "Container     : $ContainerName"
Write-Host "Script folder : $($Paths.Root)"
Write-Host "Data folder   : $($Paths.Data)"
Write-Host "Models folder : $($Paths.Models)"
Write-Host "Config folder : $($Paths.Config)"
Write-Host "API port      : $HostPort"

# ------------------------------------------------------------
# 1. PowerShell execution policy
# ------------------------------------------------------------

Step "Checking PowerShell execution policy"

$Policies = Get-ExecutionPolicy -List
$MachinePolicy = ($Policies | Where-Object Scope -eq "MachinePolicy").ExecutionPolicy
$UserPolicy = ($Policies | Where-Object Scope -eq "UserPolicy").ExecutionPolicy

if ($MachinePolicy -and $MachinePolicy -ne "Undefined") {
    Write-Host "MachinePolicy is enforced: $MachinePolicy" -ForegroundColor Yellow
}

if ($UserPolicy -and $UserPolicy -ne "Undefined") {
    Write-Host "UserPolicy is enforced: $UserPolicy" -ForegroundColor Yellow
}

if (
    (-not $MachinePolicy -or $MachinePolicy -eq "Undefined") -and
    (-not $UserPolicy -or $UserPolicy -eq "Undefined")
) {
    try {
        Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force
        Write-Host "CurrentUser execution policy set to RemoteSigned." -ForegroundColor Green
    }
    catch {
        Write-Host "Could not change CurrentUser policy: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

if ($PSCommandPath) {
    Unblock-File -LiteralPath $PSCommandPath -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------
# 2. Check available storage on the script's drive
# ------------------------------------------------------------

Step "Checking available disk space"

$DriveRoot = [System.IO.Path]::GetPathRoot($Paths.Root)

if ($DriveRoot -notmatch '^[A-Za-z]:') {
    Fail "This script must run from a local Windows drive. Current location: $($Paths.Root)"
}

# Model packs, the image build and the cache land beside this script (~130 GB on a fresh machine).
if ($DriveRoot.TrimEnd('\') -ieq $env:SystemDrive -and -not $AllowSystemDrive) {
    Fail "This script is on the system drive ($DriveRoot), so Basalt data would be written to $($Paths.Data) and fill C:. Move the Basalt folder to a data drive, or rerun with -AllowSystemDrive if C: has the space."
}

$Drive = Get-PSDrive -Name $DriveRoot.Substring(0, 1) -ErrorAction Stop
$FreeGB = [math]::Round($Drive.Free / 1GB, 1)

Write-Host "Available space on $DriveRoot : $FreeGB GB"

if ($FreeGB -lt $MinimumFreeGB) {
    Fail "Only $FreeGB GB is free on this drive. At least $MinimumFreeGB GB is required by this script. Free space or rerun with a lower -MinimumFreeGB value if you have verified your storage requirements."
}

# ------------------------------------------------------------
# 3. Check Docker and NVIDIA
# ------------------------------------------------------------

Step "Checking Docker"

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Fail "Docker CLI not found. Install Docker Desktop first."
}

try {
    Test-BasaltDocker
}
catch {
    Fail $_.Exception.Message
}

Step "Checking where Docker stores images"

$DockerDistros = @(Get-ChildItem "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss" -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ItemProperty $_.PSPath } |
    Where-Object { $_.DistributionName -like "docker-desktop*" })

if (-not $DockerDistros) {
    Fail "Could not locate Docker Desktop's WSL disk, so its storage location cannot be verified. Move it in Settings > Resources > Advanced > Disk image location, then retry."
}

$SystemDriveLetter = $env:SystemDrive.TrimEnd(':')

# The registry records the WSL distro; Docker Desktop's settings record the data folder.
# Either can point at C:, so check both.
$DockerStoragePaths = @(
    $DockerDistros | ForEach-Object { $_.BasePath -replace '^\\\\\?\\', '' }
)

$DockerSettingsFile = Join-Path $env:APPDATA "Docker\settings-store.json"

if (Test-Path $DockerSettingsFile) {
    try {
        $DockerSettings = Get-Content -LiteralPath $DockerSettingsFile -Raw | ConvertFrom-Json

        foreach ($SettingName in "CustomWslDistroDir", "WslDataFolder") {
            $SettingValue = $DockerSettings.$SettingName

            if ($SettingValue -and $DockerStoragePaths -notcontains $SettingValue) {
                $DockerStoragePaths += $SettingValue
            }
        }
    }
    catch {
        Write-Host "Could not read $DockerSettingsFile; relying on the WSL registry only." -ForegroundColor Yellow
    }
}

foreach ($DockerStoragePath in $DockerStoragePaths) {
    $DockerDriveLetter = [System.IO.Path]::GetPathRoot($DockerStoragePath).Substring(0, 1)

    if ($DockerDriveLetter -ieq $SystemDriveLetter) {
        Fail "Docker storage is on ${DockerDriveLetter}: ($DockerStoragePath). Building the image would fill C:. Change Settings > Resources > Advanced > Disk image location, then retry."
    }
}

Write-Host "Docker storage: $($DockerStoragePaths -join ', ')" -ForegroundColor Green

Step "Checking NVIDIA driver"

if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
    Fail "nvidia-smi not found. Install a current NVIDIA Windows driver."
}

nvidia-smi

if ($LASTEXITCODE -ne 0) {
    Fail "NVIDIA driver check failed."
}

# ------------------------------------------------------------
# 4. Create folders, default config and API key
# ------------------------------------------------------------

Step "Creating folders beside this script"

New-Item -ItemType Directory -Path $Paths.Data, $Paths.Models, $Paths.Config -Force | Out-Null

if (Test-Path -LiteralPath $Paths.ConfigFile) {
    Write-Host "Keeping existing config at $($Paths.ConfigFile)" -ForegroundColor Green
}
else {
    $TemplateFile = Join-Path $Paths.Root "basalt_config.default.json"
    if (-not (Test-Path -LiteralPath $TemplateFile)) {
        Fail "Default config template not found: $TemplateFile. Restore it from the repository, then rerun."
    }
    Copy-Item -LiteralPath $TemplateFile -Destination $Paths.ConfigFile
    Write-Host "Default config copied to $($Paths.ConfigFile)" -ForegroundColor Green
}

Step "Preparing API key"

$ApiKey = $null

if (Test-Path -LiteralPath $Paths.KeyFile) {
    $SavedKey = Get-Content -LiteralPath $Paths.KeyFile -Raw

    if ($SavedKey) {
        $ApiKey = $SavedKey.Trim()
    }
}

if ($RegenerateApiKey) {
    $ApiKey = New-ApiKey
    Write-Host "New API key generated. Recreate the container to use it: docker rm -f $ContainerName; .\Switch-Basalt.ps1 start" -ForegroundColor Yellow
}
elseif (-not $ApiKey -or $ApiKey.Length -lt 16) {
    $ApiKey = New-ApiKey
    Write-Host "API key created at $($Paths.KeyFile)" -ForegroundColor Green
}
else {
    Write-Host "Reusing API key at $($Paths.KeyFile)" -ForegroundColor Green
}

Set-Content -LiteralPath $Paths.KeyFile -Value $ApiKey -NoNewline -Encoding ASCII

Invoke-Native {
    icacls.exe $Paths.KeyFile /inheritance:r `
        /grant:r "${env:USERNAME}:(R)" "Administrators:(F)"
} | Out-Null

if ($LASTEXITCODE -ne 0) {
    Write-Host "Could not restrict API key file permissions automatically." -ForegroundColor Yellow
}

# ------------------------------------------------------------
# 5. Build the image if it is missing
# ------------------------------------------------------------

Step "Checking the Basalt image ($Image)"

$Previous = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try { docker image inspect $Image *> $null }
finally { $ErrorActionPreference = $Previous }
$HasImage = ($LASTEXITCODE -eq 0)

if ($RebuildImage -or -not $HasImage) {
    Set-BasaltSource
    Write-Host "Building $Image for sm_89 (Ada) with the qwen4exp engine. This compiles CUDA and can take 20-40 minutes."
    docker build --build-arg BASALT_MODELS="qwen4exp" -t $Image -t basalt-rtx40:latest $Paths.Source
    if ($LASTEXITCODE -ne 0) { Fail "Docker build failed. See the output above." }
    Write-Host "Image built." -ForegroundColor Green
}
else {
    Write-Host "Image $Image is present." -ForegroundColor Green
}

# ------------------------------------------------------------
# 6. Download model packs if they are missing
# ------------------------------------------------------------

Step "Checking model packs in $($Paths.Models)"

# An HF token in .env beside this script (HF_TOKEN or HF_CLI_TOKEN) authenticates downloads; it is never printed.
$PreviousHfToken = $env:HF_TOKEN
$EnvFile = Join-Path $Paths.Root ".env"
if (-not $PreviousHfToken -and (Test-Path -LiteralPath $EnvFile)) {
    $Line = Get-Content -LiteralPath $EnvFile | Where-Object { $_ -match '^\s*HF_(CLI_)?TOKEN\s*=' } | Select-Object -First 1
    if ($Line) {
        $env:HF_TOKEN = (($Line -split '=', 2)[1]).Trim().Trim('"').Trim("'").Trim()
        Write-Host "Using the Hugging Face token from $EnvFile." -ForegroundColor Green
    }
}

foreach ($Pack in $Script:BasaltPacks) {
    if (Test-BasaltPack -Pack $Pack) {
        Write-Host "$($Pack.File) is present." -ForegroundColor Green
        continue
    }
    if (-not (Get-Command hf -ErrorAction SilentlyContinue)) {
        Fail "hf CLI not found, so $($Pack.File) cannot be downloaded. Install it (pip install -U huggingface_hub) or copy the pack into $($Paths.Models), then rerun."
    }
    Write-Host "Downloading $($Pack.File) from $($Pack.Repo) ($([math]::Round($Pack.Size / 1GB, 1)) GB) ..."
    # Keep hf's cache beside the models instead of on C:.
    $PreviousHfHome = $env:HF_HOME
    $env:HF_HOME = Join-Path $Paths.Root ".hf-home"
    try {
        hf download $Pack.Repo $Pack.File --local-dir $Paths.Models | ForEach-Object { $_.ToString() }
        $Code = $LASTEXITCODE
    }
    finally {
        $env:HF_HOME = $PreviousHfHome
    }
    if ($Code -ne 0) { Fail "Download of $($Pack.File) failed (exit $Code). Rerun to retry; a partial pack starts over." }
    if (-not (Test-BasaltPack -Pack $Pack)) {
        Fail "$($Pack.File) in $($Paths.Models) does not have the expected size. Delete it and rerun."
    }
    # Only a fresh download is hashed: re-reading 114 GB on every rerun buys little over the size check.
    Write-Host "Verifying the SHA256 of $($Pack.File) ..."
    $Hash = (Get-FileHash -LiteralPath (Join-Path $Paths.Models $Pack.File) -Algorithm SHA256).Hash
    if ($Hash -ne $Pack.Sha256) {
        Fail "$($Pack.File) has the wrong SHA256 (got $Hash, expected $($Pack.Sha256)). Delete it and rerun."
    }
    Write-Host "$($Pack.File) downloaded and verified." -ForegroundColor Green
}

if ($PreviousHfToken) { $env:HF_TOKEN = $PreviousHfToken } else { Remove-Item Env:\HF_TOKEN -ErrorAction SilentlyContinue }

# ------------------------------------------------------------
# 7. Test the GPU inside Docker
# ------------------------------------------------------------

if (-not $SkipGpuTest) {
    Step "Testing the NVIDIA GPU inside Docker"

    docker run --rm --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=0 --entrypoint basalt $Image doctor

    if ($LASTEXITCODE -ne 0) {
        Fail "The GPU check inside the container failed (basalt doctor, exit $LASTEXITCODE). Check Docker Desktop WSL2 GPU support and the NVIDIA driver."
    }
}

# ------------------------------------------------------------
# 8. Windows Firewall: LAN and Tailscale only
# ------------------------------------------------------------

Step "Configuring Windows Firewall"

try {
    Get-NetFirewallRule -DisplayName $FirewallRuleName `
        -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction SilentlyContinue

    New-NetFirewallRule `
        -DisplayName $FirewallRuleName `
        -Direction Inbound `
        -Action Allow `
        -Protocol TCP `
        -LocalPort $HostPort `
        -RemoteAddress @("LocalSubnet", "100.64.0.0/10") `
        -Profile Any `
        -Enabled True | Out-Null

    Write-Host "Firewall rule '$FirewallRuleName' created for LAN and Tailscale." -ForegroundColor Green
}
catch {
    Write-Host "Firewall rule creation failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

# ------------------------------------------------------------
# 9. Start the container
# ------------------------------------------------------------

Step "Starting Basalt"

try {
    & (Join-Path $Paths.Root "Switch-Basalt.ps1") start -HostPort $HostPort -SkipWait:$SkipWait
    if ($LASTEXITCODE -ne 0) {
        Fail "Switch-Basalt.ps1 exited with code $LASTEXITCODE."
    }
}
catch {
    Fail $_.Exception.Message
}

# ------------------------------------------------------------
# 10. Final information
# ------------------------------------------------------------

Step "Summary"

Write-Host "Container      : $ContainerName"
Write-Host "Image          : $Image"
Write-Host "Model packs    : $($Paths.Models)"
Write-Host "Config         : $($Paths.ConfigFile)"
Write-Host "API key        : $($Paths.KeyFile)"
Write-Host "Local API      : http://127.0.0.1:$HostPort/v1"
Write-Host "Web console    : http://127.0.0.1:$HostPort/"
Write-Host "LAN API        : http://<WINDOWS-LAN-IP>:$HostPort/v1"

Write-Host "`nUseful commands:"
Write-Host "  .\Switch-Basalt.ps1 status"
Write-Host "  .\Switch-Basalt.ps1 qwen4        # swap to qwen4 (also: qwen38)"
Write-Host "  .\Switch-Basalt.ps1 restart      # after editing $($Paths.ConfigFile)"
Write-Host "  .\Switch-Basalt.ps1 stop         # free the GPU, e.g. before using Strata"
Write-Host "  .\Switch-Basalt.ps1 logs"
Write-Host "  docker logs -f $ContainerName"

Write-Host "`nFrom another machine on your LAN: use http://<WINDOWS-LAN-IP>:$HostPort/v1 (find the IP with ipconfig)."
Write-Host "Away from home: install Tailscale on both devices, then run: tailscale serve --bg $HostPort"
Write-Host "Use the HTTPS hostname Tailscale prints, followed by /v1. Do not port-forward this API on your router."

Write-Host "`nBasalt data, config, models and the hf cache live in $($Paths.Root)."
Write-Host "Docker image layers live in Docker Desktop's disk image, which this script verified is off C:."
Write-Host "OpenCode setup, tuning and troubleshooting: see README.md."
