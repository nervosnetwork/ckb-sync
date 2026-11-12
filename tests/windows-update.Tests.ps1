param()

$ErrorActionPreference = "Stop"
$repoDir = Split-Path -Parent $PSScriptRoot
$updateSource = Join-Path $repoDir "update_scripts.ps1"
$fixtureDir = Join-Path ([IO.Path]::GetTempPath()) ("ckb script update tests " + [guid]::NewGuid().ToString("N"))
$remoteDir = Join-Path $fixtureDir "remote.git"
$seedDir = Join-Path $fixtureDir "seed repository"
$hostDir = Join-Path $fixtureDir "Windows host repository"

# Only local, temporary repositories are used. No RPC, GitHub, Discord, or CKB
# process is invoked, and the real checkout is never pulled or reset.
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-FixtureGit {
    param([string]$Directory, [string[]]$Arguments)

    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = @(& git -C $Directory @Arguments 2>&1)
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($code -ne 0) {
        throw "Fixture git $($Arguments -join ' ') failed: $($output -join [Environment]::NewLine)"
    }
    return ($output -join [Environment]::NewLine)
}

function Get-FixtureHead {
    param([string]$Directory)
    return (Invoke-FixtureGit $Directory @("rev-parse", "HEAD")).Trim()
}

function Publish-Change {
    param([string]$Value)
    Set-Content -LiteralPath (Join-Path $seedDir "payload.txt") -Value $Value -Encoding ASCII
    Invoke-FixtureGit $seedDir @("add", "payload.txt") | Out-Null
    Invoke-FixtureGit $seedDir @("commit", "-m", "fixture remote change $Value") | Out-Null
    Invoke-FixtureGit $seedDir @("push", "origin", "main") | Out-Null
}

function Invoke-FixtureUpdate {
    param([switch]$Force)

    $beforeLocation = (Get-Location).Path
    $global:LASTEXITCODE = 23
    & (Join-Path $hostDir "update_scripts.ps1") -Force:$Force
    Assert-True ($LASTEXITCODE -eq 23) "Updater changed its caller's native exit code."
    Assert-True ((Get-Location).Path -eq $beforeLocation) "Updater changed its caller's working directory."
}

function Expire-UpdateState {
    Set-Content -LiteralPath $statePath -Value ([DateTimeOffset]::UtcNow.AddHours(-7).ToString("o")) -Encoding ASCII
}

New-Item -ItemType Directory -Path $fixtureDir | Out-Null
try {
    Invoke-FixtureGit $fixtureDir @("init", "--bare", $remoteDir) | Out-Null
    Invoke-FixtureGit $fixtureDir @("clone", $remoteDir, $seedDir) | Out-Null
    Invoke-FixtureGit $seedDir @("checkout", "-b", "main") | Out-Null
    Invoke-FixtureGit $seedDir @("config", "user.name", "CKB updater regression") | Out-Null
    Invoke-FixtureGit $seedDir @("config", "user.email", "ckb-updater@example.invalid") | Out-Null
    Copy-Item -LiteralPath $updateSource -Destination (Join-Path $seedDir "update_scripts.ps1")
    Set-Content -LiteralPath (Join-Path $seedDir "payload.txt") -Value "initial" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $seedDir "mode_sequence.txt") -Value "1,2" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $seedDir ".gitignore") -Value @("env.txt", ".env", "mainnet_ckb_*/", "*.log") -Encoding ASCII
    Invoke-FixtureGit $seedDir @("add", ".") | Out-Null
    Invoke-FixtureGit $seedDir @("commit", "-m", "initial fixture") | Out-Null
    Invoke-FixtureGit $seedDir @("push", "-u", "origin", "main") | Out-Null
    Invoke-FixtureGit $remoteDir @("symbolic-ref", "HEAD", "refs/heads/main") | Out-Null
    Invoke-FixtureGit $fixtureDir @("clone", $remoteDir, $hostDir) | Out-Null
    Invoke-FixtureGit $hostDir @("config", "user.name", "CKB updater regression") | Out-Null
    Invoke-FixtureGit $hostDir @("config", "user.email", "ckb-updater@example.invalid") | Out-Null

    $statePath = Join-Path $hostDir ".git/ckb-sync-update.last-success"
    $lockPath = Join-Path $hostDir ".git/ckb-sync-update.lock"
    $logPath = Join-Path $hostDir "update_scripts.log"
    $envPath = Join-Path $hostDir "env.txt"
    $secretPath = Join-Path $hostDir ".env"
    $modePath = Join-Path $hostDir "mode_sequence.txt"
    $dataDir = Join-Path $hostDir "mainnet_ckb_fixture"
    New-Item -ItemType Directory -Path $dataDir | Out-Null
    Set-Content -LiteralPath $envPath -Value @("1", "0") -Encoding ASCII
    Set-Content -LiteralPath $secretPath -Value "fixture credentials only" -Encoding ASCII
    Set-Content -LiteralPath $modePath -Value "1,2,3,4" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $dataDir "chain-data") -Value "in-progress chain data" -Encoding ASCII

    Publish-Change "first"
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq (Get-FixtureHead $seedDir)) "First run did not fast-forward to origin."
    Assert-True (Test-Path -LiteralPath $statePath) "Successful update did not record its timestamp."
    Assert-True ((Get-Content -LiteralPath $envPath) -join ',' -eq "1,0") "Updater altered round state."
    Assert-True ((Get-Content -LiteralPath $secretPath -Raw).Trim() -eq "fixture credentials only") "Updater altered local credentials."
    Assert-True ((Get-Content -LiteralPath $modePath -Raw).Trim() -eq "1,2,3,4") "Updater altered a nonconflicting tracked local setting."
    Assert-True ((Get-Content -LiteralPath (Join-Path $dataDir "chain-data") -Raw).Trim() -eq "in-progress chain data") "Updater altered running CKB data."
    Write-Host "PASS: first run fast-forwards and preserves credentials, round state, local modes, and chain data (paths with spaces)."

    $updatedHead = Get-FixtureHead $hostDir
    $successState = Get-Content -LiteralPath $statePath -Raw
    Publish-Change "second"
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq $updatedHead) "A successful update did not throttle the next check for six hours."
    Assert-True ((Get-Content -LiteralPath $statePath -Raw) -eq $successState) "Skipped update changed its success timestamp."
    Expire-UpdateState
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq (Get-FixtureHead $seedDir)) "An update older than six hours was not retried."
    Invoke-FixtureUpdate -Force
    Assert-True ((Get-Content -LiteralPath $logPath -Raw) -match "update_done") "Already-current repository was not treated as a successful update."
    Write-Host "PASS: a shared success timestamp enforces the six-hour interval; expired and forced checks run successfully."

    Publish-Change "locked"
    $updatedHead = Get-FixtureHead $hostDir
    $heldLock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { Invoke-FixtureUpdate -Force } finally { $heldLock.Dispose() }
    Assert-True ((Get-FixtureHead $hostDir) -eq $updatedHead) "Updater ran while another process held the update lock."
    Invoke-FixtureUpdate -Force
    Assert-True ((Get-FixtureHead $hostDir) -eq (Get-FixtureHead $seedDir)) "Updater did not resume after lock release."
    Write-Host "PASS: simultaneous scheduled jobs share an exclusive lock and resume after its release."

    # Even a globally enabled autostash must not hide or overwrite local edits.
    Invoke-FixtureGit $hostDir @("config", "merge.autoStash", "true") | Out-Null
    Invoke-FixtureGit $hostDir @("config", "rebase.autoStash", "true") | Out-Null
    $payloadPath = Join-Path $hostDir "payload.txt"
    Set-Content -LiteralPath $payloadPath -Value "local edits" -Encoding ASCII
    Publish-Change "conflicting remote edits"
    Expire-UpdateState
    $failedState = Get-Content -LiteralPath $statePath -Raw
    $updatedHead = Get-FixtureHead $hostDir
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq $updatedHead) "Conflicting tracked changes should prevent an automatic pull."
    Assert-True ((Get-Content -LiteralPath $payloadPath -Raw).Trim() -eq "local edits") "Updater overwrote conflicting local changes."
    Assert-True ((Get-Content -LiteralPath $statePath -Raw) -eq $failedState) "Failed pull incorrectly advanced the success timestamp."
    Assert-True ([string]::IsNullOrWhiteSpace((Invoke-FixtureGit $hostDir @("stash", "list")))) "Updater created a stash despite autostash being disabled."
    # Discard only fixture edits, then verify failures do not impose a 6h delay.
    Invoke-FixtureGit $hostDir @("checkout", "--", "payload.txt") | Out-Null
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq (Get-FixtureHead $seedDir)) "A failed pull suppressed the next retry."
    Write-Host "PASS: conflicts preserve local edits, disable autostash, and allow a retry without waiting six hours."

    Set-Content -LiteralPath $payloadPath -Value "local commit" -Encoding ASCII
    Invoke-FixtureGit $hostDir @("add", "payload.txt") | Out-Null
    Invoke-FixtureGit $hostDir @("commit", "-m", "fixture local branch divergence") | Out-Null
    Publish-Change "remote divergent commit"
    $localHead = Get-FixtureHead $hostDir
    Invoke-FixtureUpdate -Force
    Assert-True ((Get-FixtureHead $hostDir) -eq $localHead) "Diverged history should not be merged or reset automatically."
    Assert-True ((Get-Content -LiteralPath $payloadPath -Raw).Trim() -eq "local commit") "Updater overwrote a local commit."
    Write-Host "PASS: divergent branches remain unchanged instead of merging or resetting."

    # Resetting this temporary fixture is intentional; production never resets.
    Invoke-FixtureGit $hostDir @("reset", "--hard", "origin/main") | Out-Null
    Invoke-FixtureGit $hostDir @("remote", "set-url", "origin", (Join-Path $fixtureDir "missing remote.git")) | Out-Null
    Expire-UpdateState
    $failedState = Get-Content -LiteralPath $statePath -Raw
    $updatedHead = Get-FixtureHead $hostDir
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq $updatedHead) "Unavailable remote changed the worktree's commit."
    Assert-True ((Get-Content -LiteralPath $statePath -Raw) -eq $failedState) "Remote failure incorrectly advanced the success timestamp."
    Assert-True ((Get-Content -LiteralPath $logPath -Raw) -match "update_failed") "Remote failure was not logged."
    Invoke-FixtureGit $hostDir @("remote", "set-url", "origin", $remoteDir) | Out-Null
    Publish-Change "recovered remote"
    Invoke-FixtureUpdate
    Assert-True ((Get-FixtureHead $hostDir) -eq (Get-FixtureHead $seedDir)) "Remote failure prevented a later successful retry."
    Write-Host "PASS: remote failures preserve state, log diagnostics, and recover on the next scheduled invocation."
}
finally {
    Remove-Item -LiteralPath $fixtureDir -Recurse -Force -ErrorAction SilentlyContinue
}
