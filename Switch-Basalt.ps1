<#
.SYNOPSIS
Controls the Basalt container: status, start, stop, restart, logs, or a model alias to load.

  .\Switch-Basalt.ps1              # same as: status
  .\Switch-Basalt.ps1 start        # create/start the container and wait for the first model
  .\Switch-Basalt.ps1 qwen38       # swap to a model now (POST /v1/load); clients would make it wait anyway
  .\Switch-Basalt.ps1 restart      # restart the container (needed after editing basalt_config.json)
  .\Switch-Basalt.ps1 stop         # stop the container and free the GPU
  .\Switch-Basalt.ps1 logs         # follow the container log
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = "status",
    [int]$HostPort = 0,
    [int]$Tail = 100,
    [switch]$SkipWait
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Basalt-Common.ps1")

if ($HostPort -le 0) { $HostPort = $Script:BasaltHostPort }
$Paths = Get-BasaltPaths
$Container = $Script:BasaltContainer
$Image = $Script:BasaltImage
$KeyFile = $Paths.KeyFile

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw "Docker CLI not found. Install Docker Desktop first."
}

# Strata and Basalt both use the one GPU: stop any running strata-* container before Basalt starts.
function Stop-OtherGpuContainers {
    $Previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { $Names = @(docker ps --format '{{.Names}}' 2>$null) }
    finally { $ErrorActionPreference = $Previous }
    foreach ($Name in $Names) {
        if ("$Name" -like "strata-*") {
            Write-Host "Stopping $Name (only one GPU owner) ..."
            docker stop -t 120 $Name | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not stop $Name. Check: docker ps -a" }
        }
    }
}

# Ensures the container exists, matches the scripts and is running. Returns $true when it was started or created.
function Initialize-BasaltContainer {
    param($Config)

    $State = Get-BasaltContainerStatus -Container $Container
    if ($State) {
        $Drift = @(Get-BasaltDrift -Config $Config -HostPort $HostPort)
        if ($Drift.Count -gt 0) {
            Write-Host "$Container differs from the scripts ($($Drift -join '; ')); recreating ..."
            if ($State -in @("running", "restarting", "paused")) {
                docker stop -t 120 $Container | Out-Null
            }
            docker rm $Container | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not remove $Container. Check: docker ps -a" }
            $State = $null
        }
    }

    if ($State -eq "running") {
        Write-Host "$Container is already running."
        return $false
    }

    Stop-OtherGpuContainers
    Wait-BasaltPortFree -Port $HostPort

    if (-not $State) {
        New-Item -ItemType Directory -Force -Path $Paths.Data, $Paths.Models, $Paths.Config | Out-Null
        Write-Host "Creating $Container ($Image) ..."
        $DockerArgs = New-BasaltRunArgs -Image $Image -HostPort $HostPort -ContainerPort $Config.ContainerPort -DataDirectory $Paths.Data -ModelsDirectory $Paths.Models -ConfigDirectory $Paths.Config
        docker @DockerArgs | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Could not create $Container. Is the image built? Run .\Install-Basalt.ps1. Check: docker ps -a"
        }
    }
    else {
        if ($State -notin @("exited", "created")) {
            docker stop -t 120 $Container | Out-Null
        }
        Write-Host "Starting $Container ..."
        docker start $Container | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not start $Container. Check: docker logs --tail 100 $Container" }
    }
    return $true
}

function Complete-BasaltStart {
    param($Config)

    if ($SkipWait) {
        Write-Host "Active: $Container. Watch it: docker logs -f $Container"
        return
    }
    $null = Wait-BasaltApi -HostPort $HostPort
    if ($Config.Lazy) {
        Write-Host "Serving on http://127.0.0.1:$HostPort/v1 ($Container; lazy loading). Load a model: $(@($Config.Aliases) -join ', ')" -ForegroundColor Green
        return
    }
    $Health = Wait-BasaltLoaded -HostPort $HostPort
    Write-Host "Serving: $($Health.model) on http://127.0.0.1:$HostPort/v1 ($Container)" -ForegroundColor Green
}

# --- status / logs: no config or key needed ----------------------------------------------------
if ($Command -ieq "status") {
    try { Test-BasaltDocker }
    catch {
        "{0,-8} {1}" -f $Container, "unknown ($($_.Exception.Message))"
        exit 1
    }
    $State = Get-BasaltContainerStatus -Container $Container
    if (-not $State) {
        "{0,-8} {1}" -f $Container, "not created"
        exit 0
    }
    if ($State -ne "running") {
        "{0,-8} {1}" -f $Container, $State
        exit 0
    }
    $Health = Get-BasaltHealth -HostPort $HostPort
    if (-not $Health) {
        "{0,-8} {1,-8} {2}" -f $Container, $State, "API not answering yet"
        exit 0
    }
    $Detail = "$($Health.model) "
    if ($Health.loaded) { $Detail += "loaded" }
    elseif ($Health.loading) {
        if ($null -ne $Health.percent) { $Detail += "loading $([math]::Round([double]$Health.percent))%" }
        else { $Detail += "loading" }
    }
    elseif ($Health.swap) { $Detail += "swapping $($Health.swap.from) -> $($Health.swap.to)" }
    else { $Detail += "unloaded" }
    "{0,-8} {1,-8} {2}" -f $Container, $State, $Detail
    exit 0
}

if ($Command -ieq "logs") {
    docker logs --tail $Tail -f $Container
    exit $LASTEXITCODE
}

Test-BasaltDocker
$Config = Get-BasaltConfig -Path $Paths.ConfigFile

# --- stop --------------------------------------------------------------------------------------
if ($Command -ieq "stop") {
    $State = Get-BasaltContainerStatus -Container $Container
    if (-not $State) {
        Write-Host "$Container does not exist."
        exit 0
    }
    if ($State -notin @("running", "restarting", "paused")) {
        Write-Host "$Container is already $State."
        exit 0
    }
    docker stop -t 120 $Container | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not stop $Container. Check: docker ps -a" }
    Write-Host "Stopped $Container."
    exit 0
}

# --- start / restart ---------------------------------------------------------------------------
if ($Command -ieq "start") {
    $null = Initialize-BasaltContainer -Config $Config
    Complete-BasaltStart -Config $Config
    exit 0
}

if ($Command -ieq "restart") {
    $State = Get-BasaltContainerStatus -Container $Container
    if (-not $State) {
        throw "$Container does not exist. Run .\Switch-Basalt.ps1 start once, or .\Install-Basalt.ps1 if this is a fresh setup."
    }
    if ($State -in @("running", "restarting", "paused")) {
        Stop-OtherGpuContainers
        Write-Host "Restarting $Container ..."
        docker restart -t 120 $Container | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not restart $Container. Check: docker logs --tail 100 $Container" }
        Complete-BasaltStart -Config $Config
    }
    else {
        $null = Initialize-BasaltContainer -Config $Config
        Complete-BasaltStart -Config $Config
    }
    exit 0
}

# --- <alias>: swap the loaded model now --------------------------------------------------------
$Alias = Resolve-BasaltAlias -Config $Config -Name $Command
$ApiKey = Get-BasaltApiKey -KeyFile $KeyFile

$null = Initialize-BasaltContainer -Config $Config
$null = Wait-BasaltApi -HostPort $HostPort

Write-Host "Loading $Alias ..."
try {
    $null = Invoke-RestMethod `
        -Method Post `
        -Uri "http://127.0.0.1:$HostPort/v1/load" `
        -Headers @{ Authorization = "Bearer $ApiKey" } `
        -ContentType "application/json" `
        -Body (@{ model = $Alias } | ConvertTo-Json -Compress) `
        -TimeoutSec 1800
}
catch {
    $Detail = $_.ErrorDetails.Message
    if (-not $Detail) { $Detail = $_.Exception.Message }
    throw "Could not load '$Alias' on ${Container}: $Detail`nIf basalt_config.json was edited, restart first: .\Switch-Basalt.ps1 restart"
}

Write-Host "Serving: $Alias on http://127.0.0.1:$HostPort/v1 ($Container)" -ForegroundColor Green
