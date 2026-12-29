param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("main", "test")]
    [string]$Net,

    [Parameter(Mandatory = $true, Position = 1)]
    [ValidateSet("0", "1")]
    [string]$RestartFlag,

    [Parameter(Mandatory = $false, Position = 2)]
    [string]$MetricsHost = $env:CKB_SYNC_METRICS_HOST,

    [Parameter(Mandatory = $false, Position = 3)]
    [ValidateSet("ckb", "ckb-private")]
    [string]$ReleaseRepo = "ckb",

    [switch]$StopBothNetworks
)

$ErrorActionPreference = "Stop"

# Leave empty to automatically pick the latest release:
#   - nervosnetwork/ckb         -> latest stable release (excludes drafts, prereleases, and -rc tags)
#   - nervosnetwork/ckb-private -> latest published release (includes stable and -rc, sorted by semver)
# Set a series ("v0.211"), exact tag ("v0.211.0-rc4"), or trailing wildcard ("v0.211.0-rc*") only for a temporary pin.
$CkbReleasePattern = ""
$MainnetAssumeValidTarget = ""
$TestnetAssumeValidTarget = ""

function Get-NowText {
    return (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
}

function Resolve-MetricsHost {
    param([string]$Value)

    if (-not [string]::IsNullOrWhiteSpace($Value)) {
        return $Value
    }

    try {
        $detected = (Invoke-WebRequest -Uri "https://ifconfig.me/ip" -UseBasicParsing -TimeoutSec 10).Content.Trim()
        if ($detected -match '^\d{1,3}(\.\d{1,3}){3}$') {
            return $detected
        }
    }
    catch {
        Write-Warning "Cannot detect public IP from ifconfig.me/ip, fallback to 127.0.0.1"
    }

    return "127.0.0.1"
}

function Stop-CkbByPort {
    param(
        [int]$Port,
        [string]$Label
    )

    try {
        $pids = Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique
    }
    catch {
        Write-Warning "$Label`: cannot query port $Port, skip stop"
        return
    }

    foreach ($pidValue in $pids) {
        if ($pidValue -and $pidValue -gt 0) {
            Write-Host "$(Get-NowText) killed the $Label ckb $pidValue"
            Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue
        }
    }
}

function Clear-MetricsPort {
    param([int]$Port)

    try {
        netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$Port | Out-Null
    }
    catch {
        # It is fine when no old portproxy entry exists.
    }

    try {
        $oldPids = Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique
        foreach ($oldPid in $oldPids) {
            if ($oldPid -and $oldPid -gt 0 -and $oldPid -ne 4) {
                Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch {
        Write-Warning "Cannot clear metrics port $Port. It may already be free."
    }
}

function Ensure-MetricsFirewallRule {
    param([int]$Port)

    try {
        $ruleName = "CKB Prometheus Metrics $Port"
        if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule `
                -DisplayName $ruleName `
                -Direction Inbound `
                -Action Allow `
                -Protocol TCP `
                -LocalPort $Port | Out-Null
        }
    }
    catch {
        Write-Warning "Cannot ensure firewall rule for metrics port $Port. Run PowerShell as Administrator or configure it manually."
    }
}

function ConvertTo-CkbReleaseVersionKey {
    param(
        [string]$TagName,
        [bool]$AllowPrerelease
    )

    if ([string]::IsNullOrWhiteSpace($TagName)) {
        return $null
    }

    if (-not ($TagName -match '^v(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)(?:-(?<pre>.+))?$')) {
        return $null
    }

    $major = [long]$Matches['major']
    $minor = [long]$Matches['minor']
    $patch = [long]$Matches['patch']
    $pre = $Matches['pre']

    if ([string]::IsNullOrEmpty($pre)) {
        return [pscustomobject]@{
            Major    = $major
            Minor    = $minor
            Patch    = $patch
            IsStable = 1
            PreKind  = 3
            PreLabel = ""
            PreNum   = [long]0
        }
    }

    if (-not $AllowPrerelease) {
        return $null
    }

    if ($pre -match '^(?<label>[A-Za-z]+)(?<num>\d+)$') {
        $label = $Matches['label'].ToLowerInvariant()
        $preKind = if ($label -eq 'rc') { 2 } else { 1 }
        return [pscustomobject]@{
            Major    = $major
            Minor    = $minor
            Patch    = $patch
            IsStable = 0
            PreKind  = $preKind
            PreLabel = $label
            PreNum   = [long]$Matches['num']
        }
    }

    return [pscustomobject]@{
        Major    = $major
        Minor    = $minor
        Patch    = $patch
        IsStable = 0
        PreKind  = 0
        PreLabel = $pre
        PreNum   = [long]0
    }
}

function Test-CkbReleasePatternMatch {
    param(
        [string]$TagName,
        [string]$Pattern
    )

    if ([string]::IsNullOrWhiteSpace($Pattern)) {
        return $true
    }
    if ([string]::IsNullOrEmpty($TagName)) {
        return $false
    }
    if ($Pattern.EndsWith("*")) {
        $prefix = $Pattern.TrimEnd("*")
        return $TagName.StartsWith($prefix, [System.StringComparison]::Ordinal)
    }
    return ($TagName -ceq $Pattern) -or $TagName.StartsWith("$Pattern.", [System.StringComparison]::Ordinal)
}

function Get-LatestCkbRelease {
    if ($ReleaseRepo -eq "ckb-private") {
        $json = Invoke-CkbGh -Arguments @("api", "--hostname", "github.com", "repos/nervosnetwork/ckb-private/releases?per_page=100")
        $releases = $json | ConvertFrom-Json
    }
    else {
        $releases = Invoke-RestMethod `
            -Uri "https://api.github.com/repos/nervosnetwork/ckb/releases?per_page=100" `
            -Headers @{ "User-Agent" = "ckb-sync-windows" }
    }

    $allowPrerelease = ($ReleaseRepo -eq "ckb-private") -or (-not [string]::IsNullOrWhiteSpace($CkbReleasePattern) -and $CkbReleasePattern.Contains("-"))

    $candidates = foreach ($item in @($releases)) {
        if (-not $item -or $item.draft -or [string]::IsNullOrWhiteSpace([string]$item.published_at)) {
            continue
        }
        if (-not (Test-CkbReleasePatternMatch -TagName ([string]$item.tag_name) -Pattern $CkbReleasePattern)) {
            continue
        }
        if (-not $allowPrerelease -and $item.prerelease) {
            continue
        }
        $ver = ConvertTo-CkbReleaseVersionKey -TagName ([string]$item.tag_name) -AllowPrerelease $allowPrerelease
        if (-not $ver) {
            continue
        }
        [pscustomobject]@{
            Release     = $item
            Major       = $ver.Major
            Minor       = $ver.Minor
            Patch       = $ver.Patch
            IsStable    = $ver.IsStable
            PreKind     = $ver.PreKind
            PreLabel    = $ver.PreLabel
            PreNum      = $ver.PreNum
            PublishedAt = [datetime]$item.published_at
            TagName     = [string]$item.tag_name
        }
    }

    $selected = @($candidates) |
        Sort-Object Major, Minor, Patch, IsStable, PreKind, PreLabel, PreNum, PublishedAt, TagName |
        Select-Object -Last 1

    if (-not $selected) {
        if (-not [string]::IsNullOrWhiteSpace($CkbReleasePattern)) {
            throw "Cannot find CKB release matching $CkbReleasePattern in nervosnetwork/$ReleaseRepo"
        }
        throw "Cannot find CKB release in nervosnetwork/$ReleaseRepo"
    }

    return $selected.Release
}

function Resolve-ReleaseRepo {
    param([string]$Value = "ckb")

    if ($Value -notin @("ckb", "ckb-private")) {
        throw "ReleaseRepo must be ckb or ckb-private"
    }
    return $Value
}

function Invoke-CkbGh {
    param([string[]]$Arguments)

    $gh = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $gh) {
        throw "Private releases require GitHub CLI (gh). Install it and run gh auth login with access to nervosnetwork/ckb-private."
    }

    # Windows PowerShell represents native stderr as error records. Let gh
    # finish and check its exit code instead of treating progress as a failure.
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $output = @(& $gh.Source @Arguments)
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($code -ne 0) {
        throw "GitHub CLI failed (exit=$code). Check gh auth status and access to nervosnetwork/ckb-private."
    }
    return ($output -join [Environment]::NewLine)
}

function Save-CkbReleaseAsset {
    param([object]$Release, [object]$Asset, [string]$OutFile)

    if ($ReleaseRepo -eq "ckb") {
        Save-RemoteFileWithRetry -Uri $Asset.browser_download_url -OutFile $OutFile
        return
    }

    $downloadDir = Join-Path (Split-Path -Parent $OutFile) ("download-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $downloadDir -ErrorAction Stop | Out-Null
    try {
        Invoke-CkbGh -Arguments @(
            "release", "download", $Release.tag_name,
            "--repo", "github.com/nervosnetwork/ckb-private",
            "--pattern", $Asset.name, "--dir", $downloadDir
        ) | Out-Null
        $downloaded = Join-Path $downloadDir $Asset.name
        if (-not (Test-Path -LiteralPath $downloaded) -or (Get-Item -LiteralPath $downloaded).Length -eq 0) {
            throw "GitHub CLI did not download $($Asset.name)"
        }
        Move-Item -LiteralPath $downloaded -Destination $OutFile -Force
    }
    finally {
        Remove-Item -LiteralPath $downloadDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-CkbReleaseArchive {
    param([string]$Path, [string]$ExpectedDirectory)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $foundBinary = $false
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if ($name.StartsWith('/') -or $name -match '^[a-zA-Z]:' -or ($name -split '/') -contains '..') {
                throw "Unsafe archive entry: $name"
            }
            if ($name -eq "$ExpectedDirectory/ckb.exe" -and $entry.Length -gt 0) { $foundBinary = $true }
            if ($entry.Length -gt 0) {
                $stream = $entry.Open()
                try { $stream.CopyTo([IO.Stream]::Null) } finally { $stream.Dispose() }
            }
        }
        if (-not $foundBinary) { throw "Archive does not contain $ExpectedDirectory/ckb.exe" }
    }
    finally {
        $archive.Dispose()
    }
}

function Save-RemoteFileWithRetry {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri,

        [Parameter(Mandatory = $true)]
        [string]$OutFile,

        [int]$Attempts = 5,
        [int]$DelaySeconds = 20
    )

    $tmpFile = "$OutFile.download"
    Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue

    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            Write-Host "Downloading $OutFile (attempt $i/$Attempts)"
            Invoke-WebRequest `
                -Uri $Uri `
                -OutFile $tmpFile `
                -UseBasicParsing `
                -TimeoutSec 300 `
                -Headers @{ "User-Agent" = "ckb-sync-windows" }

            if ((Test-Path -LiteralPath $tmpFile) -and ((Get-Item -LiteralPath $tmpFile).Length -gt 0)) {
                Move-Item -LiteralPath $tmpFile -Destination $OutFile -Force
                return
            }

            throw "downloaded file is empty"
        }
        catch {
            Write-Warning "Invoke-WebRequest failed: $($_.Exception.Message)"
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }

        $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
        if ($curl) {
            try {
                Write-Host "Retrying with curl.exe (attempt $i/$Attempts)"
                & $curl.Source -L --fail --connect-timeout 30 --retry 3 --retry-delay 5 -o $tmpFile $Uri
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmpFile) -and ((Get-Item -LiteralPath $tmpFile).Length -gt 0)) {
                    Move-Item -LiteralPath $tmpFile -Destination $OutFile -Force
                    return
                }
            }
            catch {
                Write-Warning "curl.exe failed: $($_.Exception.Message)"
            }
            finally {
                Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
            }
        }

        if ($i -lt $Attempts) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    throw "Cannot download $OutFile from $Uri after $Attempts attempts"
}

function Add-IndexerModule {
    param([string]$Content)

    return [regex]::Replace($Content, '(?m)^modules\s*=\s*\[(.*?)\]', {
        param($match)

        $items = $match.Groups[1].Value
        if ($items -match '"Indexer"') {
            return $match.Value
        }

        if ([string]::IsNullOrWhiteSpace($items)) {
            return 'modules = ["Indexer"]'
        }

        return "modules = [$items, `"Indexer`"]"
    })
}

function Update-CkbToml {
    param(
        [string]$Path,
        [int]$RpcPort,
        [int]$MetricsPort,
        [bool]$IsTestnet
    )

    $content = Get-Content -LiteralPath $Path -Raw
    $content = $content -replace '(?m)^listen_address\s*=.*$', "listen_address = `"0.0.0.0:$RpcPort`""

    if ($IsTestnet) {
        $content = $content -replace '(?m)^(listen_addresses\s*=.*)8115(.*)$', '${1}8125${2}'
    }

    $content = Add-IndexerModule -Content $content

    $extraConfig = @"

[metrics.exporter.prometheus]
target = { type = "prometheus", listen_address = "0.0.0.0:$MetricsPort" }

# Experimental: Monitor memory changes.
[memory_tracker]
# Seconds between checking the process, 0 is disable, default is 0.
interval = 5
"@

    $metricsTarget = "target = { type = `"prometheus`", listen_address = `"0.0.0.0:$MetricsPort`" }"
    if ($content -match '(?m)^\s*\[metrics\.exporter\.prometheus\]') {
        $content = [regex]::Replace(
            $content,
            '(?m)^\s*target\s*=\s*\{\s*type\s*=\s*"prometheus"\s*,\s*listen_address\s*=\s*"[^"]+"\s*\}\s*$',
            $metricsTarget
        )
    }
    else {
        $content = $content.TrimEnd() + "`r`n" + $extraConfig + "`r`n"
    }

    Set-Content -LiteralPath $Path -Value $content -Encoding UTF8
}

function Write-MachineInfo {
    param([string]$ResultLog)

    try {
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        $os = Get-CimInstance Win32_OperatingSystem
        $computer = Get-CimInstance Win32_ComputerSystem
        $cores = ($cpu.NumberOfLogicalProcessors)
        $memoryGb = [math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
        Add-Content -LiteralPath $ResultLog -Value "machine: ${cores}C${memoryGb}G    $($os.Caption)    $($cpu.Name)"
    }
    catch {
        Add-Content -LiteralPath $ResultLog -Value "machine_info: unavailable"
    }
}

if ($Net -eq "main") {
    $Label = "mainnet"
    $RpcPort = 8114
    $MetricsPort = 8100
    $AssumeValidTarget = $MainnetAssumeValidTarget
}
else {
    $Label = "testnet"
    $RpcPort = 8124
    $MetricsPort = 8100
    $AssumeValidTarget = $TestnetAssumeValidTarget
}

$ReleaseRepo = Resolve-ReleaseRepo -Value $ReleaseRepo
$release = Get-LatestCkbRelease
$ckbVersion = $release.tag_name
Write-Host "Release repository: nervosnetwork/$ReleaseRepo"
Write-Host "Latest CKB version: $ckbVersion"

$assetName = "ckb_${ckbVersion}_x86_64-pc-windows-msvc.zip"
$asset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
if (-not $asset) {
    throw "Cannot find Windows asset: $assetName"
}

$cacheDir = Join-Path (Get-Location).Path ".release-cache/$ReleaseRepo"
New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
$assetPath = Join-Path $cacheDir $assetName
if (-not (Test-Path -LiteralPath $assetPath)) {
    Save-CkbReleaseAsset -Release $release -Asset $asset -OutFile $assetPath
}
else {
    Write-Host "Using cached asset: $assetPath"
}

$extractDir = [IO.Path]::GetFileNameWithoutExtension($assetName)
Test-CkbReleaseArchive -Path $assetPath -ExpectedDirectory $extractDir
$MetricsHost = Resolve-MetricsHost -Value $MetricsHost

# Prepare the selected package before interrupting either existing network.
if ($StopBothNetworks) {
    Stop-CkbByPort -Port 8114 -Label "mainnet"
    Stop-CkbByPort -Port 8124 -Label "testnet"
}
else {
    Stop-CkbByPort -Port $RpcPort -Label $Label
}
Clear-MetricsPort -Port $MetricsPort
Start-Sleep -Seconds 2

$targetPrefix = if ($Net -eq "main") { "mainnet" } else { "testnet" }
Get-ChildItem -Directory -Filter "${targetPrefix}_ckb_*_x86_64-pc-windows-msvc" |
    Remove-Item -Recurse -Force

if (Test-Path -LiteralPath $extractDir) {
    Remove-Item -LiteralPath $extractDir -Recurse -Force
}

Expand-Archive -LiteralPath $assetPath -DestinationPath . -Force

$targetDir = "${targetPrefix}_ckb_${ckbVersion}_x86_64-pc-windows-msvc"
Move-Item -LiteralPath $extractDir -Destination $targetDir -Force

$startDay = (Get-Date).ToString("yyyy-MM-dd")
if ($RestartFlag -eq "0") {
    $resultLog = "without_restart_result_${startDay}.log"
    $otherLog = "result_${startDay}.log"
}
else {
    $resultLog = "result_${startDay}.log"
    $otherLog = "without_restart_result_${startDay}.log"
}

foreach ($log in @($resultLog, $otherLog)) {
    if (Test-Path -LiteralPath $log) {
        Remove-Item -LiteralPath $log -Force
        Write-Host "$log removed"
    }
}

$ckbExe = Join-Path $targetDir "ckb.exe"
& $ckbExe --version | Set-Content -LiteralPath $resultLog -Encoding UTF8
Add-Content -LiteralPath $resultLog -Value "platform: Windows (PowerShell)"
Add-Content -LiteralPath $resultLog -Value "network: $Label"
Add-Content -LiteralPath $resultLog -Value "release_repo: nervosnetwork/$ReleaseRepo"
Add-Content -LiteralPath $resultLog -Value "metrics_target: ${MetricsHost}:$MetricsPort"

Push-Location $targetDir
try {
    $chain = if ($Net -eq "main") { "mainnet" } else { "testnet" }
    & ".\ckb.exe" init --chain $chain --force

    $tomlPath = Join-Path (Get-Location) "ckb.toml"
    $specLine = Select-String -LiteralPath $tomlPath -Pattern 'spec =' | Select-Object -First 1
    if ($specLine) {
        Write-Host $specLine.Line
        $specName = (($specLine.Line -split '/')[1] -split '\.')[0]
        Add-Content -LiteralPath (Join-Path (Split-Path (Get-Location) -Parent) $resultLog) -Value $specName
    }

    Update-CkbToml -Path $tomlPath -RpcPort $RpcPort -MetricsPort $MetricsPort -IsTestnet:($Net -eq "test")
}
finally {
    Pop-Location
}

Ensure-MetricsFirewallRule -Port $MetricsPort

Add-Content -LiteralPath $resultLog -Value "rich-indexer type: Not Enabled"

Write-Host "$(Get-NowText) start $Label ckb node"
Push-Location $targetDir
try {
    $arguments = @("run")
    if (-not [string]::IsNullOrWhiteSpace($AssumeValidTarget)) {
        $arguments += @("--assume-valid-target", $AssumeValidTarget)
        Add-Content -LiteralPath (Join-Path (Split-Path (Get-Location) -Parent) $resultLog) -Value "$Label assume-valid-target: $AssumeValidTarget"
    }
    else {
        Add-Content -LiteralPath (Join-Path (Split-Path (Get-Location) -Parent) $resultLog) -Value "$Label assume-valid-target: default"
    }

    Start-Process -FilePath ".\ckb.exe" -ArgumentList $arguments -WorkingDirectory (Get-Location) -WindowStyle Hidden
}
finally {
    Pop-Location
}

Write-MachineInfo -ResultLog $resultLog
Add-Content -LiteralPath $resultLog -Value "sync_start: $(Get-NowText)"
