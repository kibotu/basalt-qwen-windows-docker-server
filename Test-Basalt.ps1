# Self-check for config parsing, run arguments and container drift detection. No Docker calls.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Basalt-Common.ps1")

$Checks = 0
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:Checks++
}

$Paths = Get-BasaltPaths
$TemplateFile = Join-Path $Paths.Root "basalt_config.default.json"
$ConfigPath = $Paths.ConfigFile
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    # Fresh clone or CI: no live data yet, so check the template the installer copies.
    $ConfigPath = $TemplateFile
}
$Config = Get-BasaltConfig -Path $ConfigPath

# --- config ------------------------------------------------------------------------------------
$Template = Get-BasaltConfig -Path $TemplateFile
Assert ($Template.Aliases.Count -eq 2) "default template parses and lists two models"
Assert ($Config.Aliases.Count -ge 2) "config has at least two models"
Assert ($Config.Aliases -contains "qwen4") "qwen4 alias present"
Assert ($Config.Aliases -contains "qwen38") "qwen38 alias present"
Assert ($Config.FirstAlias -eq "qwen4") "first entry (preloaded at start) is qwen4"
Assert (-not $Config.Lazy) "lazy is off by default"
Assert ($Config.ContainerPort -eq 8080) "container port parsed"
Assert ((Resolve-BasaltAlias -Config $Config -Name "QWEN4") -eq "qwen4") "aliases resolve case-insensitively"
Assert ($Config.Models["qwen4"].kv -eq "int8") "qwen4 kv is int8"
Assert ($Config.Models["qwen4"]."max-context" -eq 655360) "qwen4 context parsed as integer"
Assert ($Config.Models["qwen38"]."max-context" -eq 262144) "qwen38 context parsed as integer"
Assert ("$($Config.Models["qwen4"].model)" -like "/models/*.basalt") "qwen4 model path points at /models"
Assert ("$($Config.Models["qwen38"].model)" -like "/models/*.basalt") "qwen38 model path points at /models"

$Resolved = $false
try { $null = Resolve-BasaltAlias -Config $Config -Name "nope" } catch { $Resolved = ("$($_.Exception.Message)" -match "Unknown model 'nope'") }
Assert $Resolved "unknown alias is refused"

# --- docker run arguments ----------------------------------------------------------------------
$RunArgs = @(New-BasaltRunArgs -HostPort 8898 -ContainerPort 8080 -DataDirectory $Paths.Data -ModelsDirectory $Paths.Models -ConfigDirectory $Paths.Config)
$Joined = $RunArgs -join " "
Assert ($RunArgs -contains "--read-only") "run args include --read-only"
Assert ($RunArgs -contains "--runtime=nvidia") "run args use the nvidia runtime"
Assert ($RunArgs -contains "--name" -and $RunArgs[$RunArgs.IndexOf("--name") + 1] -eq $Script:BasaltContainer) "container is named $($Script:BasaltContainer)"
Assert ($Joined -match "0\.0\.0\.0:8898:8080") "run args publish the host port"
Assert ($Joined -match 'target=/models,readonly') "models mount is read-only"
Assert ($Joined -match 'target=/run/secrets,readonly') "secrets mount is read-only"
Assert ($RunArgs[-2] -eq "--api-key-file" -and $RunArgs[-1] -eq "/run/secrets/api-key.txt") "api key comes from the secrets mount"
Assert ($RunArgs[-3] -eq $Script:BasaltImage) "image is pinned to $($Script:BasaltImage)"

# --- drift detection ---------------------------------------------------------------------------
function New-FakeInfo {
    param([int]$HostPort = 8898, [int]$ContainerPort = 8080)

    return ([pscustomobject]@{
        Config     = @{ Image = $Script:BasaltImage; Env = @("NVIDIA_VISIBLE_DEVICES=0"); Cmd = @("--api-key-file", "/run/secrets/api-key.txt") }
        HostConfig = @{ PortBindings = @{ "$ContainerPort/tcp" = @(@{ HostIp = "0.0.0.0"; HostPort = "$HostPort" }) } }
        Mounts     = @(
            @{ Source = $Paths.Data.Replace("\", "/"); Destination = "/data"; RW = $true }
            @{ Source = $Paths.Models.Replace("\", "/"); Destination = "/models"; RW = $false }
            @{ Source = $Paths.Config.Replace("\", "/"); Destination = "/run/secrets"; RW = $false }
        )
    } | ConvertTo-Json -Depth 8 | ConvertFrom-Json)
}

function Get-TestDrift($Info) {
    return @(Compare-BasaltContainer -Info $Info -Image $Script:BasaltImage -HostPort 8898 -ContainerPort 8080 `
        -DataDirectory $Paths.Data -ModelsDirectory $Paths.Models -ConfigDirectory $Paths.Config)
}

Assert ((Get-TestDrift $null) -join "; " -eq "not created") "missing container is reported as not created"

$Info = New-FakeInfo
$Drift = Get-TestDrift $Info
Assert ($Drift.Count -eq 0) "matching container has no drift (got: $($Drift -join '; '))"

$Info.Config.Image = "basalt-rtx40:0.0.1"
$Info.HostConfig.PortBindings."8080/tcp"[0].HostPort = "9000"
$Info.Config.Env = @("NVIDIA_VISIBLE_DEVICES=1")
$Info.Config.Cmd = @("--api-key", "leaked")
$Info.Mounts[0].Source = "C:/other"
$Info.Mounts[1].RW = $true
$Info.Mounts = @($Info.Mounts | Where-Object { $_.Destination -ne "/run/secrets" })
$Joined = (Get-TestDrift $Info) -join "; "
Assert ($Joined -match "image ") "image drift reported"
Assert ($Joined -match "NVIDIA_VISIBLE_DEVICES=1") "env drift reported"
Assert ($Joined -match "command ") "command drift reported"
Assert ($Joined -match "port ") "port drift reported"
Assert ($Joined -match "mount /data C:/other") "data mount drift reported"
Assert ($Joined -match "mount /models writable") "read-only mount drift reported"
Assert ($Joined -match "missing /run/secrets mount") "missing secrets mount reported"

# --- pinned upstream and model packs -----------------------------------------------------------------
Assert ($Script:BasaltReleaseTag -eq "Basalt-RTX40-v$($Script:BasaltVersion)") "release tag derives from the pinned version"
Assert ($Script:BasaltImage -eq "basalt-rtx40:$($Script:BasaltVersion)") "image name derives from the pinned version"
Assert ($Script:BasaltPacks.Count -eq 2) "two model packs are pinned"
foreach ($Pack in $Script:BasaltPacks) {
    Assert ("$($Pack.File)" -like "*.basalt") "pack file is a .basalt pack: $($Pack.File)"
    Assert ("$($Pack.Repo)" -like "FahadAlAlawi/*") "pack downloads from the pinned HF org: $($Pack.Repo)"
    Assert ([int64]$Pack.Size -gt 0) "pack has a size: $($Pack.File)"
    Assert ("$($Pack.Sha256)" -cmatch '^[0-9a-f]{64}$') "pack has a lowercase SHA256: $($Pack.File)"
}

Write-Host "All $Checks checks passed."
