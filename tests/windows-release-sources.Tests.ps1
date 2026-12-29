param()

$ErrorActionPreference = "Stop"
$repoDir = Split-Path -Parent $PSScriptRoot
$sourcePath = Join-Path $repoDir "sync.ps1"
$fixtureDir = Join-Path ([IO.Path]::GetTempPath()) ("ckb release source tests " + [guid]::NewGuid().ToString("N"))

# Load functions only: tests never run the real sync body, contact GitHub, or
# stop a node. All test assets and local settings live in a temporary directory.
$tokens = $null
$parseErrors = $null
$syncAst = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }
foreach ($statement in $syncAst.EndBlock.Statements) {
    if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $failed = $false
    try { & $Action | Out-Null } catch { $failed = $true }
    Assert-True $failed $Message
}

function New-FixtureZip {
    param([string]$Path, [string[]]$Entries, [string]$Text = "fixture executable")
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Create)
    $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $Entries) {
            $entry = $zip.CreateEntry($name)
            $writer = New-Object IO.StreamWriter($entry.Open())
            try { $writer.Write($Text) } finally { $writer.Dispose() }
        }
    }
    finally { $zip.Dispose(); $stream.Dispose() }
}

function New-FixtureRelease {
    param([string]$Tag, [string]$Published)
    $name = "ckb_${Tag}_x86_64-pc-windows-msvc.zip"
    return [pscustomobject]@{
        tag_name = $Tag
        published_at = $Published
        draft = $false
        prerelease = ($Tag -match '-rc')
        assets = @([pscustomobject]@{ name = $name; browser_download_url = "https://fixtures.invalid/$name" })
    }
}

$script:publicCalls = 0
$script:ghCalls = New-Object System.Collections.Generic.List[object]
$script:stopCalls = 0
$script:failure = ""
function Invoke-RestMethod {
    param([string]$Uri, $Headers, [int]$TimeoutSec)
    $script:publicCalls++
    Assert-True ($Uri -match '/repos/nervosnetwork/ckb/releases\?per_page=100$') "Public source requested the wrong repository or page size."
    if ($script:failure -eq "api") { throw "fixture API failure" }
    return $script:releases
}

function Invoke-WebRequest {
    param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec, $Headers)
    if ($script:failure -eq "download") { throw "fixture download failure" }
    Copy-Item -LiteralPath $script:publicZip -Destination $OutFile
}

function Invoke-CkbGh {
    param([string[]]$Arguments)
    $script:ghCalls.Add(@($Arguments))
    if ($script:failure -eq "auth") { throw "fixture gh authentication failure" }
    if ($Arguments[0] -eq "api") {
        Assert-True (($Arguments -join ' ') -match 'nervosnetwork/ckb-private/releases\?per_page=100') "Private API requested the wrong repository or page size."
        Assert-True (($Arguments -join ' ') -match '--hostname github\.com') "Private API did not explicitly select github.com."
        return (ConvertTo-Json -InputObject @($script:releases) -Depth 8 -Compress)
    }
    Assert-True ($Arguments[0] -eq "release" -and $Arguments[1] -eq "download") "Unexpected gh operation."
    Assert-True (($Arguments -join ' ') -match 'nervosnetwork/ckb-private') "Private asset download requested the wrong repository."
    if ($script:failure -eq "download") { throw "fixture gh download failure" }
    $directoryIndex = [array]::IndexOf($Arguments, "--dir")
    $patternIndex = [array]::IndexOf($Arguments, "--pattern")
    Assert-True ($directoryIndex -ge 0 -and $patternIndex -ge 0) "Private download must request an exact asset and temporary output directory."
    Copy-Item -LiteralPath $script:privateZip -Destination (Join-Path $Arguments[$directoryIndex + 1] $Arguments[$patternIndex + 1])
    return ""
}

# Disable retry delays and curl fallback, even if curl.exe exists on Windows.
function Start-Sleep { param([int]$Seconds, [int]$Milliseconds) }
function Get-Command {
    param([string]$Name, $CommandType, $ErrorAction)
    if ($Name -eq "curl.exe") { return $null }
    return Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
}
function Stop-CkbByPort { param([int]$Port, [string]$Label); $script:stopCalls++ }
function Clear-MetricsPort { param([int]$Port); $script:stopCalls++ }

# Execute the actual production preflight statements, stopping before any node
# directories can be removed. Process-stop functions above are harmless spies.
$preflightStatements = New-Object System.Collections.Generic.List[string]
foreach ($statement in $syncAst.EndBlock.Statements) {
    if ($statement.Extent.Text -match '^\$targetPrefix\s*=') { break }
    if ($statement -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
        $preflightStatements.Add($statement.Extent.Text)
    }
}
$preflight = [scriptblock]::Create($preflightStatements -join [Environment]::NewLine)
function Invoke-FixturePreflight {
    param([string]$SelectedRepo = "ckb")
    $Net = "main"
    $RestartFlag = "0"
    $MetricsHost = "127.0.0.1"
    $ReleaseRepo = $SelectedRepo
    $StopBothNetworks = $false
    & $preflight
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

New-Item -ItemType Directory -Path $fixtureDir | Out-Null
Push-Location -LiteralPath $fixtureDir
try {
    Set-Content -LiteralPath "release_repo.txt" -Value "ckb-private" -Encoding ASCII
    Assert-True ((Resolve-ReleaseRepo) -eq "ckb") "A stale local source setting changed the public default."
    Assert-True ((Resolve-ReleaseRepo -Value "ckb") -eq "ckb") "Explicit public source was not accepted."
    Assert-True ((Resolve-ReleaseRepo -Value "ckb-private") -eq "ckb-private") "Explicit private source was not accepted."
    Assert-Throws { Resolve-ReleaseRepo -Value "wrong-repository" } "Unknown release repositories must fail."
    Write-Host "PASS: public remains the default; private requires an explicit argument, independent of local settings."

    $backportRelease = New-FixtureRelease "v0.211.1" "2026-12-29T00:00:00Z"
    $publicRelease = New-FixtureRelease "v0.212.0" "2026-12-28T00:00:00Z"
    $publicRcRelease = New-FixtureRelease "v0.213.0-rc1" "2026-12-30T00:00:00Z"
    $unflaggedPublicRc = New-FixtureRelease "v0.213.0-rc2" "2026-12-30T01:00:00Z"
    $unflaggedPublicRc.prerelease = $false
    $nonSemverRelease = New-FixtureRelease "nightly-20261231" "2026-12-31T00:00:00Z"
    $nonSemverRelease.prerelease = $false
    $privateOldStable = New-FixtureRelease "v0.211.0" "2026-12-20T00:00:00Z"
    $privateRc2 = New-FixtureRelease "v0.212.0-rc2" "2026-12-21T00:00:00Z"
    $privateRc9 = New-FixtureRelease "v0.212.0-rc9" "2026-12-22T00:00:00Z"
    $privateRelease = New-FixtureRelease "v0.212.0-rc10" "2026-12-23T00:00:00Z"
    $privateRelease.prerelease = $false
    $draftRelease = New-FixtureRelease "v0.999.0" "2026-12-31T12:00:00Z"
    $draftRelease.draft = $true
    $draftRelease.published_at = $null
    $script:releases = @($draftRelease, $nonSemverRelease, $publicRcRelease, $unflaggedPublicRc, $backportRelease, $publicRelease)
    $ReleaseRepo = "ckb"
    $CkbReleasePattern = ""
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.212.0") "Public selection must pick the highest stable semver and ignore prereleases and older-series backports."
    Assert-True ($script:ghCalls.Count -eq 0) "Public release discovery unexpectedly required gh."
    $beforePublicCalls = $script:publicCalls
    $script:releases = @($draftRelease, $privateOldStable, $privateRc2, $privateRc9, $privateRelease)
    $ReleaseRepo = "ckb-private"
    $CkbReleasePattern = ""
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.212.0-rc10") "Private selection must use numeric RC semver order (rc10 > rc9 > rc2)."
    Assert-True ($script:publicCalls -eq $beforePublicCalls) "Private discovery fell back to the public API."
    $privateGa = New-FixtureRelease "v0.212.0" "2026-12-22T00:00:00Z"
    $script:releases = @($privateRelease, $privateGa)
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.212.0") "Private selection must rank stable GA above RC of the same major.minor.patch."
    $script:failure = "auth"
    Assert-Throws { Get-LatestCkbRelease } "Private authentication failure must fail instead of falling back."
    Assert-True ($script:publicCalls -eq $beforePublicCalls) "Authentication failure contacted the public API."
    $script:failure = ""
    $script:releases = @($draftRelease)
    Assert-Throws { Get-LatestCkbRelease } "A missing published private release must fail."

    # Temporary pin parity checks: series boundary, exact tag vs prefix collision, and wildcard RC pin.
    $seriesCollisionRelease = New-FixtureRelease "v0.2110.0" "2026-12-31T00:00:00Z"
    $script:releases = @($backportRelease, $publicRelease, $seriesCollisionRelease)
    $ReleaseRepo = "ckb"
    $CkbReleasePattern = "v0.211"
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.211.1") "Series pin v0.211 must match v0.211.* without matching v0.2110.0."

    $privateRc4 = New-FixtureRelease "v0.212.0-rc4" "2026-12-21T00:00:00Z"
    $privateRc4.prerelease = $false
    $privateRc40 = New-FixtureRelease "v0.212.0-rc40" "2026-12-24T00:00:00Z"
    $privateRc40.prerelease = $false
    $script:releases = @($privateRc4, $privateRc40)
    $ReleaseRepo = "ckb-private"
    $CkbReleasePattern = "v0.212.0-rc4"
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.212.0-rc4") "Exact pin v0.212.0-rc4 must not match v0.212.0-rc40."

    $script:releases = @($publicRelease, $publicRcRelease, $unflaggedPublicRc)
    $ReleaseRepo = "ckb"
    $CkbReleasePattern = "v0.213.0-rc*"
    $release = Get-LatestCkbRelease
    Assert-True ($release.tag_name -eq "v0.213.0-rc2") "Wildcard RC pin v0.213.0-rc* on public ckb must allow matching RCs."
    $CkbReleasePattern = ""

    Write-Host "PASS: public stable-only, private semver, and manual pin discovery remain consistent and never fall back after private errors."

    $script:publicZip = Join-Path $fixtureDir "public fixture.zip"
    $script:privateZip = Join-Path $fixtureDir "private fixture.zip"
    $publicDirectory = "ckb_v0.212.0_x86_64-pc-windows-msvc"
    $privateDirectory = "ckb_v0.212.0-rc10_x86_64-pc-windows-msvc"
    New-FixtureZip $script:publicZip @("$publicDirectory/ckb.exe") "public fixture"
    New-FixtureZip $script:privateZip @("$privateDirectory/ckb.exe") "private fixture"
    Test-CkbReleaseArchive -Path $script:publicZip -ExpectedDirectory $publicDirectory
    $invalidZip = Join-Path $fixtureDir "invalid fixture.zip"
    Set-Content -LiteralPath $invalidZip -Value "not a zip file" -Encoding ASCII
    Assert-Throws { Test-CkbReleaseArchive -Path $invalidZip -ExpectedDirectory $publicDirectory } "Corrupt archives must fail validation."
    New-FixtureZip $invalidZip @("$publicDirectory/README.txt")
    Assert-Throws { Test-CkbReleaseArchive -Path $invalidZip -ExpectedDirectory $publicDirectory } "An archive without ckb.exe must fail validation."
    New-FixtureZip $invalidZip @("$publicDirectory/ckb.exe", "../outside.txt")
    Assert-Throws { Test-CkbReleaseArchive -Path $invalidZip -ExpectedDirectory $publicDirectory } "Archive traversal paths must fail validation."
    New-FixtureZip $invalidZip @("$publicDirectory/ckb.exe", "/outside.txt")
    Assert-Throws { Test-CkbReleaseArchive -Path $invalidZip -ExpectedDirectory $publicDirectory } "Rooted archive paths must fail validation."
    Write-Host "PASS: archive validation rejects corruption, missing binaries, traversal, and rooted paths."

    $ReleaseRepo = "ckb"
    $publicOut = Join-Path $fixtureDir "downloaded public.zip"
    $beforeGhCalls = $script:ghCalls.Count
    Save-CkbReleaseAsset -Release $publicRelease -Asset $publicRelease.assets[0] -OutFile $publicOut
    Assert-True ((Get-FileHash $publicOut).Hash -eq (Get-FileHash $script:publicZip).Hash) "Public asset download returned the wrong file."
    Assert-True ($script:ghCalls.Count -eq $beforeGhCalls) "Public asset download unexpectedly required gh."
    $ReleaseRepo = "ckb-private"
    $privateOut = Join-Path $fixtureDir "downloaded private.zip"
    Save-CkbReleaseAsset -Release $privateRelease -Asset $privateRelease.assets[0] -OutFile $privateOut
    Assert-True ((Get-FileHash $privateOut).Hash -eq (Get-FileHash $script:privateZip).Hash) "Private asset download returned the wrong file."
    $script:failure = "download"
    Assert-Throws { Save-CkbReleaseAsset -Release $privateRelease -Asset $privateRelease.assets[0] -OutFile (Join-Path $fixtureDir "failed download.zip") } "Private asset download failure must be propagated."
    $script:failure = ""
    Write-Host "PASS: public assets download without gh; private assets use the authenticated gh path and propagate download errors."

    $script:releases = @($publicRelease, $backportRelease, $publicRcRelease)
    Invoke-FixturePreflight "ckb"
    Assert-True (Test-Path -LiteralPath (Join-Path $fixtureDir ".release-cache/ckb/$($publicRelease.assets[0].name)")) "Public cache is not separated by repository."
    Assert-True ($script:stopCalls -gt 0) "Valid public preflight never reached the intended process-stop boundary."
    $script:stopCalls = 0
    $script:releases = @($privateOldStable, $privateRelease)
    Invoke-FixturePreflight "ckb-private"
    Assert-True (Test-Path -LiteralPath (Join-Path $fixtureDir ".release-cache/ckb-private/$($privateRelease.assets[0].name)")) "Private cache is not separated by repository."
    Assert-True ($script:stopCalls -gt 0) "Valid private preflight never reached the intended process-stop boundary."

    foreach ($failureCase in @("auth", "no-release", "no-asset", "download", "corrupt")) {
        Remove-Item -LiteralPath (Join-Path $fixtureDir ".release-cache") -Recurse -Force -ErrorAction SilentlyContinue
        $script:stopCalls = 0
        $script:failure = ""
        $script:releases = @($privateRelease)
        $script:privateZip = Join-Path $fixtureDir "private fixture.zip"
        switch ($failureCase) {
            "auth" { $script:failure = "auth" }
            "no-release" { $script:releases = @($draftRelease) }
            "no-asset" {
                $withoutAsset = New-FixtureRelease "v0.212.0-rc10" "2026-12-23T00:00:00Z"
                $withoutAsset.prerelease = $false
                $withoutAsset.assets = @()
                $script:releases = @($withoutAsset)
            }
            "download" { $script:failure = "download" }
            "corrupt" {
                $script:privateZip = Join-Path $fixtureDir "corrupt private.zip"
                Set-Content -LiteralPath $script:privateZip -Value "corrupt" -Encoding ASCII
            }
        }
        Assert-Throws { Invoke-FixturePreflight "ckb-private" } "Preflight failure '$failureCase' did not stop the sync invocation."
        Assert-True ($script:stopCalls -eq 0) "Preflight failure '$failureCase' stopped an existing node."
    }
    Write-Host "PASS: actual sync preflight separates caches and rejects auth, release, asset, download, and archive failures before stopping any node."

    $runTokens = $null
    $runErrors = $null
    $runAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repoDir "run.ps1"), [ref]$runTokens, [ref]$runErrors)
    Assert-True ($runErrors.Count -eq 0) "run.ps1 no longer parses."
    $syncCalls = @($runAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.Extent.Text -match '^&\s+\.\\sync\.ps1\s' }, $true))
    Assert-True ($syncCalls.Count -eq 4) "Expected the original four run.ps1 new-round sync calls."
    foreach ($call in $syncCalls) {
        Assert-True ($call.Extent.Text -match '-ReleaseRepo\s+ckb(?:\s|$)') "A scheduled new round is not explicitly pinned to public ckb."
        Assert-True ($call.Extent.Text -match '-StopBothNetworks') "Scheduled new round lost its original stop-both behavior."
    }
    $topStops = @($runAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.PipelineAst] -and $_.Extent.Text -match '^Stop-CkbByPort\s' })
    Assert-True ($topStops.Count -eq 0) "run.ps1 still kills nodes before sync.ps1 can validate release access."
    Write-Host "PASS: scheduled rounds explicitly use public releases and preserve stop-both behavior after preflight."
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $fixtureDir -Recurse -Force -ErrorAction SilentlyContinue
}
