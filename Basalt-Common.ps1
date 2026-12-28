# Shared helpers for the Basalt scripts: config, Docker state, drift checks.
# Dot-source from a script in this folder: . (Join-Path $PSScriptRoot "Basalt-Common.ps1")

$Script:BasaltHome = $PSScriptRoot
$Script:BasaltContainer = "basalt"
$Script:BasaltVersion = "0.3.20"
$Script:BasaltImage = "basalt-rtx40:$($Script:BasaltVersion)"
$Script:BasaltReleaseTag = "Basalt-RTX40-v$($Script:BasaltVersion)"
$Script:BasaltRepoUrl = "https://github.com/FahadAlAlawi/Basalt-RTX40.git"
$Script:BasaltHostPort = 8898

# --- Files -------------------------------------------------------------------------------------
function Get-BasaltPaths {
    param([string]$Root = $Script:BasaltHome)

    $Data = Join-Path $Root "basalt-data"
    $Models = Join-Path $Root "basalt-models"
    $Config = Join-Path $Root "basalt-config"
    return @{
        Root       = $Root
        Data       = $Data
        Models     = $Models
        Config     = $Config
        ConfigFile = Join-Path $Data "basalt_config.json"
        KeyFile    = Join-Path $Config "api-key.txt"
        Source     = Join-Path $Root "basalt-src"
    }
}

# Model packs installed into basalt-models: file name, exact size in bytes and SHA256. The hashes are the
# LFS oids Hugging Face publishes for these files; re-check them whenever the packs change.
$Script:BasaltPacks = @(
    @{ File = "Qwen4-35B-A3B-NVFP4.basalt"; Repo = "FahadAlAlawi/Qwen4-35B-A3B-Basalt-RTX40"; Size = 34384266513; Sha256 = "09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0" }
    @{ File = "Qwen3.8-FN-UD-IQ3_XXS.basalt"; Repo = "FahadAlAlawi/Qwen3.8-Flash-Next-Basalt-RTX40"; Size = 87602085467; Sha256 = "b59b35000409e7a0f1ecaaae2d6c1cbbd4a933697183cffa4724f5dcf1dd9a11" }
)

# --- Config ------------------------------------------------------------------------------------
function Get-BasaltConfig {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Config not found: $Path. Run Install-Basalt.ps1 once to create it."
    }
    try {
        $Raw = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    }
    catch {
        throw "Config $Path is not valid JSON: $($_.Exception.Message)"
    }
    if ("$($Raw.version)" -ne "2") {
        throw "Config $Path must have `"version`": 2."
    }
    $Entries = @($Raw.models)
    if ($Entries.Count -eq 0) {
        throw "Config $Path lists no models."
    }

    $Models = [ordered]@{}
    foreach ($Entry in $Entries) {
        if (-not $Entry.model) {
            throw "Config ${Path}: a model entry has no `"model`" file."
        }
        $Alias = "$($Entry.alias)".Trim()
        if (-not $Alias) {
            throw "Config ${Path}: model entry '$($Entry.model)' has no `"alias`"."
        }
        if ($Models.Contains($Alias)) {
            throw "Config ${Path}: alias '$Alias' is used twice."
        }
        $Models[$Alias] = $Entry
    }

    # Defaults follow the server: port 8080, lazy off (the first entry loads at start).
    $Port = 8080
    if ($Raw.server -and $Raw.server.port) { $Port = [int]$Raw.server.port }
    $Lazy = [bool]($Raw.server -and $Raw.server.lazy)
    return @{
        Path          = $Path
        Raw           = $Raw
        Aliases       = @($Models.Keys)
        Models        = $Models
        FirstAlias    = @($Models.Keys)[0]
        ContainerPort = $Port
        Lazy          = $Lazy
    }
}

function Resolve-BasaltAlias {
    param($Config, [string]$Name)

    if ($Name) {
        foreach ($Alias in $Config.Aliases) {
            if ($Alias -ieq $Name) { return $Alias }
        }
    }
    $List = @($Config.Aliases) -join ", "
    if (-not $Name) {
        throw "No model given. Pick one of: $List. See $($Config.Path)."
    }
    throw "Unknown model '$Name'. Pick one of: $List. See $($Config.Path)."
}

# --- Docker ------------------------------------------------------------------------------------
function Test-BasaltDocker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw "Docker CLI not found. Install Docker Desktop first."
    }
    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { docker version --format '{{.Server.Version}}' 2>$null | Out-Null }
    finally { $ErrorActionPreference = $Previous }
    if ($LASTEXITCODE -ne 0) {
        throw "Docker Desktop is not running. Start Docker Desktop, wait for its engine, then rerun."
    }
}

function Get-BasaltContainerStatus {
    param([string]$Container = $Script:BasaltContainer)

    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $Value = docker inspect --format '{{.State.Status}}' $Container 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return "$Value".Trim()
    }
    finally { $ErrorActionPreference = $Previous }
}

function Get-BasaltContainerInfo {
    param([string]$Container = $Script:BasaltContainer)

    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $Json = docker inspect $Container 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $Json) { return $null }
        return (@(($Json -join "`n") | ConvertFrom-Json))[0]
    }
    finally { $ErrorActionPreference = $Previous }
}

# The full `docker run` argument list for the container. Kept free of Docker calls so Test-Basalt.ps1 can check it.
function New-BasaltRunArgs {
    param(
        [string]$Image = $Script:BasaltImage,
        [int]$HostPort = $Script:BasaltHostPort,
        [int]$ContainerPort = 8080,
        [string]$DataDirectory,
        [string]$ModelsDirectory,
        [string]$ConfigDirectory
    )

    $Data = $DataDirectory.Replace("\", "/")
    $Models = $ModelsDirectory.Replace("\", "/")
    $Secrets = $ConfigDirectory.Replace("\", "/")
    return @(
        "run", "-d",
        "--name", $Script:BasaltContainer,
        "--restart", "unless-stopped",
        "--runtime=nvidia",
        "-e", "NVIDIA_VISIBLE_DEVICES=0",
        "--read-only",
        "--tmpfs", "/tmp",
        "--cap-drop", "ALL",
        "--security-opt", "no-new-privileges",
        "--pids-limit", "2048",
        "--ulimit", "memlock=-1:-1",
        "--stop-timeout", "120",
        "-p", "0.0.0.0:${HostPort}:${ContainerPort}",
        "--mount", "type=bind,source=$Data,target=/data",
        "--mount", "type=bind,source=$Models,target=/models,readonly",
        "--mount", "type=bind,source=$Secrets,target=/run/secrets,readonly",
        $Image,
        "--api-key-file", "/run/secrets/api-key.txt"
    )
}

# Compares a parsed `docker inspect` object with what the scripts expect. Returns human-readable differences.
function Compare-BasaltContainer {
    param(
        $Info,
        [string]$Image = $Script:BasaltImage,
        [int]$HostPort = $Script:BasaltHostPort,
        [int]$ContainerPort = 8080,
        [string]$DataDirectory,
        [string]$ModelsDirectory,
        [string]$ConfigDirectory
    )

    if (-not $Info) { return @("not created") }
    $Reasons = @()

    if ($Info.Config.Image -ne $Image) {
        $Reasons += "image $($Info.Config.Image) -> $Image"
    }

    $ActualEnv = @{}
    foreach ($Entry in @($Info.Config.Env)) {
        $Pair = "$Entry" -split '=', 2
        if ($Pair.Count -eq 2) { $ActualEnv[$Pair[0]] = $Pair[1] }
    }
    if ("$($ActualEnv['NVIDIA_VISIBLE_DEVICES'])" -ne "0") {
        $Reasons += "NVIDIA_VISIBLE_DEVICES=$($ActualEnv['NVIDIA_VISIBLE_DEVICES']) -> 0"
    }

    if ((@($Info.Config.Cmd) -join " ") -ne "--api-key-file /run/secrets/api-key.txt") {
        $Reasons += "command -> --api-key-file /run/secrets/api-key.txt"
    }

    $PortOk = $false
    if ($Info.HostConfig.PortBindings) {
        $Binding = $Info.HostConfig.PortBindings."$ContainerPort/tcp"
        foreach ($Candidate in @($Binding)) {
            if ($Candidate -and "$($Candidate.HostPort)" -eq "$HostPort" -and @("0.0.0.0", "") -contains "$($Candidate.HostIp)") {
                $PortOk = $true
            }
        }
    }
    if (-not $PortOk) { $Reasons += "port -> 0.0.0.0:${HostPort}:${ContainerPort}" }

    $WantedMounts = @(
        @{ Destination = "/data"; Source = $DataDirectory; ReadOnly = $false }
        @{ Destination = "/models"; Source = $ModelsDirectory; ReadOnly = $true }
        @{ Destination = "/run/secrets"; Source = $ConfigDirectory; ReadOnly = $true }
    )
    foreach ($Want in $WantedMounts) {
        $Seen = $false
        foreach ($Mount in @($Info.Mounts)) {
            if (-not $Mount -or $Mount.Destination -ne $Want.Destination) { continue }
            $Seen = $true
            $ActualSource = "$($Mount.Source)".Replace("\", "/").TrimEnd("/")
            $WantedSource = "$($Want.Source)".Replace("\", "/").TrimEnd("/")
            if ($ActualSource -ine $WantedSource) {
                $Reasons += "mount $($Want.Destination) $ActualSource -> $WantedSource"
            }
            if ($Want.ReadOnly -and $Mount.RW) {
                $Reasons += "mount $($Want.Destination) writable -> read-only"
            }
            if (-not $Want.ReadOnly -and -not $Mount.RW) {
                $Reasons += "mount $($Want.Destination) read-only -> writable"
            }
        }
        if (-not $Seen) { $Reasons += "missing $($Want.Destination) mount" }
    }

    return $Reasons
}

function Get-BasaltDrift {
    param($Config, [int]$HostPort = $Script:BasaltHostPort, [string]$Root = $Script:BasaltHome)

    $Paths = Get-BasaltPaths -Root $Root
    $Info = Get-BasaltContainerInfo
    return @(Compare-BasaltContainer `
        -Info $Info `
        -Image $Script:BasaltImage `
        -HostPort $HostPort `
        -ContainerPort $Config.ContainerPort `
        -DataDirectory $Paths.Data `
        -ModelsDirectory $Paths.Models `
        -ConfigDirectory $Paths.Config)
}

# --- Host helpers ------------------------------------------------------------------------------
function Get-BasaltPortListeners {
    param([int]$Port)

    return @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
}

function Test-BasaltContainerPublishesPort {
    param([int]$Port)

    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $Ids = @(docker ps --filter "publish=$Port" --quiet 2>$null)
        if ($LASTEXITCODE -ne 0) { return $true }
        return $Ids.Count -gt 0
    }
    finally { $ErrorActionPreference = $Previous }
}

# A stopped container can leave WSL's port relay listening until that relay process is killed.
function Wait-BasaltPortFree {
    param([int]$Port)

    $Deadline = (Get-Date).AddSeconds(60)
    $RelayStopped = $false
    while ($true) {
        $Listeners = @(Get-BasaltPortListeners -Port $Port)
        if ($Listeners.Count -eq 0) { return }

        $HolderPids = @($Listeners | ForEach-Object { $_.OwningProcess } | Select-Object -Unique)
        if (-not $RelayStopped) {
            $OnlyRelays = $true
            foreach ($HolderPid in $HolderPids) {
                $Process = Get-Process -Id $HolderPid -ErrorAction SilentlyContinue
                if (-not $Process -or $Process.ProcessName -ne "wslrelay") { $OnlyRelays = $false; break }
            }
            if ($OnlyRelays -and -not (Test-BasaltContainerPublishesPort -Port $Port)) {
                $RelayStopped = $true
                Write-Host "Port $Port is held by a stale WSL relay (PID $($HolderPids -join ', ')). Stopping it ..." -ForegroundColor Yellow
                foreach ($HolderPid in $HolderPids) {
                    Stop-Process -Id $HolderPid -Force -ErrorAction SilentlyContinue
                }
                Start-Sleep -Seconds 2
                continue
            }
        }

        if ((Get-Date) -ge $Deadline) { break }
        Start-Sleep -Seconds 2
    }

    $Listener = (Get-BasaltPortListeners -Port $Port)[0]
    $Process = Get-Process -Id $Listener.OwningProcess -ErrorAction SilentlyContinue
    $ProcessName = if ($Process) { $Process.ProcessName } else { "unknown" }
    if ($ProcessName -eq "wslrelay") {
        throw "Port $Port is still held by WSL relay (PID $($Listener.OwningProcess)). Run this script elevated, run 'wsl --shutdown' and restart Docker Desktop, or change the host port and rerun."
    }
    throw "Port $Port is still held by PID $($Listener.OwningProcess) ($ProcessName). Stop that process, or change the host port and rerun."
}

function Get-BasaltApiKey {
    param([string]$KeyFile)

    if (-not (Test-Path -LiteralPath $KeyFile)) {
        throw "API key not found: $KeyFile. Run Install-Basalt.ps1 once to create it."
    }
    $Key = (Get-Content -LiteralPath $KeyFile -Raw).Trim()
    if ($Key.Length -lt 16) {
        throw "API key in $KeyFile looks truncated. Run Install-Basalt.ps1 -RegenerateApiKey, then recreate the container (docker rm basalt; .\Switch-Basalt.ps1 start)."
    }
    return $Key
}

# --- Server API --------------------------------------------------------------------------------
# /health needs no API key. $null while the server is starting or not reachable.
function Get-BasaltHealth {
    param([int]$HostPort = $Script:BasaltHostPort)

    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        return Invoke-RestMethod -Uri "http://127.0.0.1:$HostPort/health" -TimeoutSec 8 -ErrorAction Stop
    }
    catch {
        return $null
    }
    finally { $ErrorActionPreference = $Previous }
}

# Waits until the server answers /health (the container must be running).
function Wait-BasaltApi {
    param([int]$HostPort = $Script:BasaltHostPort, [string]$Container = $Script:BasaltContainer)

    Write-Host "Waiting for http://127.0.0.1:$HostPort/health ..."
    $Deadline = (Get-Date).AddMinutes(30)
    while ($true) {
        $Health = Get-BasaltHealth -HostPort $HostPort
        if ($Health) { return $Health }

        $State = Get-BasaltContainerStatus -Container $Container
        if ($State -ne "running") {
            throw "$Container is $State before the API was ready. Check: docker logs --tail 100 $Container"
        }
        if ((Get-Date) -ge $Deadline) {
            throw "Timed out waiting for the API on port $HostPort. Check: docker logs --tail 200 $Container"
        }
        Start-Sleep -Seconds 3
    }
}

# Waits until a model is loaded (the server preloads the first config entry at start unless lazy is on).
function Wait-BasaltLoaded {
    param([int]$HostPort = $Script:BasaltHostPort, [string]$Container = $Script:BasaltContainer, [int]$TimeoutMinutes = 30)

    $Deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $IdlePolls = 0
    while ($true) {
        $Health = Get-BasaltHealth -HostPort $HostPort
        if ($Health) {
            if ($Health.loaded) { return $Health }
            if ($Health.loading -or $Health.swap) {
                $IdlePolls = 0
                $Percent = if ($null -ne $Health.percent) { "$([math]::Round([double]$Health.percent))%" } else { "loading" }
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $($Health.model) $Percent"
            }
            else {
                $IdlePolls++
                if ($IdlePolls -ge 6) {
                    throw "No model is loaded or loading on $Container. Load one: .\Switch-Basalt.ps1 <alias>. Or check: docker logs --tail 100 $Container"
                }
            }
        }

        $State = Get-BasaltContainerStatus -Container $Container
        if ($State -ne "running") {
            throw "$Container is $State before a model was loaded. Check: docker logs --tail 100 $Container"
        }
        if ((Get-Date) -ge $Deadline) {
            throw "Timed out waiting for $Container to load a model. Check: docker logs --tail 200 $Container"
        }
        Start-Sleep -Seconds 5
    }
}
