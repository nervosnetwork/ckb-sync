# Windows deployment notes

This is the stable Windows setup used for the CKB sync test host.

## One-time setup

Install Python and dependencies:

```powershell
py -3 -m pip install discord.py python-dotenv
```

Create Discord env files in the repo root:

```powershell
cd C:\project\ckb-sync

$token = "NEW_DISCORD_TOKEN_HERE"

"DISCORD_CHANNEL_ID=1220284512685260880`nDISCORD_TOKEN=$token" | Set-Content -Encoding ASCII .env
"DISCORD_CHANNEL_ID=1220284446096490506`nDISCORD_TOKEN=$token" | Set-Content -Encoding ASCII .without_restart_env
```

Do not paste real Discord tokens into chat or commits. If a token was pasted anywhere, reset it in Discord Developer Portal.

## Start a without-restart mainnet round

Run this once to initialize and start CKB:

```powershell
cd C:\project\ckb-sync
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0
```

After CKB is already running, set `env.txt` to mark the current round as already started:

```powershell
"1`n0" | Set-Content -Encoding ASCII .\env.txt
```

This means:

```text
mode=1    mainnet without-restart
is_exec=0 do not start/reinitialize again in this round
```

## Public and private releases

Scheduled `run.ps1` always starts new rounds from the public
`nervosnetwork/ckb` repository, automatically selecting the latest stable semver
release (`vX.Y.Z`, excluding drafts, prereleases, and `-rc` tags). Manual `sync.ps1`
defaults to the same latest public release. Select private releases explicitly for
one manual invocation:

```powershell
# Default or explicit latest public stable, mainnet.
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0 -ReleaseRepo ckb

# Latest private release (including -rc), mainnet or testnet.
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0 -ReleaseRepo ckb-private
powershell -ExecutionPolicy Bypass -File .\sync.ps1 test 0 -ReleaseRepo ckb-private

# The existing third positional argument remains the metrics host.
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0 47.131.93.120 -ReleaseRepo ckb-private
```

Private sync selects the highest published semver release (including `-rc` tags)
from `nervosnetwork/ckb-private`. The source choice applies only to that invocation;
later scheduled new rounds return to the latest public stable release. On Linux, the corresponding manual
commands are `sudo bash sync.sh main 0 ckb-private` and
`sudo bash sync.sh test 0 ckb-private`.

Public downloads do not require GitHub CLI. Private downloads require `gh` to be
installed and authenticated with access to `nervosnetwork/ckb-private`:

```powershell
gh auth login
gh release list --repo nervosnetwork/ckb-private --limit 5
```

Authenticate as the same Windows account that runs the manual sync command.
Alternatively, configure the GitHub CLI-supported `GH_TOKEN` environment variable
for that account. The supplied Linux cron runs as root, so Linux manual sync
also uses `sudo`; authenticate private access once with `sudo gh auth login`
and check it with `sudo gh release list --repo nervosnetwork/ckb-private --limit 5`.
GitHub CLI release access is separate from the Git/SSH access used by `git pull`.
Both sources provide prebuilt release packages, so compilation is not required.

The source choice limits both release lookup and download; failures do not cause
a fallback to the other repository. Downloads are cached separately in
`.release-cache/ckb` and `.release-cache/ckb-private`. The scripts finish release
lookup, download, and archive validation before stopping an existing node or
clearing its network directory. A successful new round then clears that network's
data directory and starts syncing from scratch.

Pause the scheduled runner and collector while switching rounds, and wait for
active invocations to finish. Only after a successful start, mark that round as
already running before restoring collection and the timer. For private mainnet:

```powershell
powershell -ExecutionPolicy Bypass -File .\sync.ps1 main 0 -ReleaseRepo ckb-private
if ($LASTEXITCODE -eq 0) { "1`n0" | Set-Content -Encoding ASCII .\env.txt }
```

For testnet, use `test` and set the first line of `env.txt` to `2`. The timer leaves
a running mode `1`/`2` round in place. Once collection completes that round and advances
`env.txt`, the next scheduled new round uses the latest public stable release again. Ensure the chosen
mode is enabled in `mode_sequence.txt`.

Offline release-source regression checks:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\windows-release-sources.Tests.ps1
```

## Mode sequence

Windows keeps the same four mode IDs as Ubuntu, but the active cycle is configured in `mode_sequence.txt`:

```text
1 = mainnet flag 0 round (without_restart_result, no periodic restart)
2 = testnet flag 0 round (without_restart_result, no periodic restart)
3 = mainnet flag 1 round (result, periodic restart while is_exec=0)
4 = testnet flag 1 round (result, periodic restart while is_exec=0)
```

The current default is `1,2`, which runs:

```text
mode 1 mainnet sync -> report -> mode 2 testnet sync -> report -> repeat
```

To restore the four-mode cycle later, set `mode_sequence.txt` to:

```text
1,2,3,4
```

If `env.txt` contains a mode that is not enabled by `mode_sequence.txt`, `run.ps1` resets it to the first enabled mode with `is_exec=1`.

Do not put `sync.ps1` in a timer. `sync.ps1` kills the existing CKB process, deletes the network directory, initializes a fresh directory, and starts syncing from scratch.

## Automatic script updates

`run.ps1` and `get_diff_task.ps1` call `update_scripts.ps1` before their existing
work. The helper runs `git pull --ff-only --no-rebase` against the current
branch's configured upstream. Both entry points share a last-success timestamp
and lock under `.git`: after a successful check, the next check runs on the first
scheduled invocation at least six hours later. No extra scheduled task is needed.

Git must be installed and the Windows account running the existing tasks must
already have noninteractive access to the upstream repository. Use that same
account to deploy and check the helper, once these changes are on the upstream
branch:

```powershell
cd C:\project\ckb-sync
git pull --ff-only
powershell -NoProfile -ExecutionPolicy Bypass -File .\update_scripts.ps1 -Force
Get-Content .\update_scripts.log -Tail 20
```

Look for `update_done before=<commit> after=<commit>`. Equal commits mean the
checkout was already current. A failed pull logs `update_failed`, keeps the
existing task running, and retries at its next invocation. Git commands time out
after 60 seconds. The helper never resets, cleans, or stashes local files; if a
local edit conflicts with an upstream change, resolve it manually before updates
can resume. `env.txt`, credentials, and node data are preserved.

Updating scripts does not restart or upgrade a running CKB process. The existing
round finishes normally; the next scheduled new round uses the latest public stable
release. Private releases require a manual `-ReleaseRepo ckb-private`
invocation. Each collector invocation loads `get_diff.ps1` from disk after the
check. Changes to an entry point itself take effect on its next invocation;
changes to the long-running `get_diff_loop.ps1` require restarting that loop.

## Optional run scheduler

Use `run.ps1` only as the Linux `run.sh` equivalent. In mode `1` or `2` with `is_exec=0`, it exits without restarting.

Manual sanity check:

```powershell
powershell -ExecutionPolicy Bypass -File .\run.ps1
Get-Content C:\project\ckb-sync\ckb-sync-run.log -Tail 20
```

Expected output for the current mainnet without-restart round:

```text
No restart for ckb in this test round
```

In mode `1`/`2` with `is_exec=0`, `run.ps1` normally exits without touching CKB. If the expected RPC port is not listening, it starts the existing CKB directory without reinitializing and records `recover_start`, `recover_done`, or `recover_failed` in `ckb-sync-run.log`.

## Diff collection

The reliable setup is a hidden PowerShell loop. It runs `get_diff_task.ps1 -Net auto` every 20 minutes and adds a timeout for each collection run. In `auto` mode, diff collection follows `env.txt` and `mode_sequence.txt`: modes `1`/`3` collect mainnet and modes `2`/`4` collect testnet.

Disable the old Task Scheduler diff task if it exists:

```powershell
Stop-ScheduledTask -TaskName "ckb-sync-get-diff" -ErrorAction SilentlyContinue
Disable-ScheduledTask -TaskName "ckb-sync-get-diff" -ErrorAction SilentlyContinue
```

Stop old diff collection processes before starting a new loop:

```powershell
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -like "*get_diff_loop.ps1*" -or $_.CommandLine -like "*get_diff_task*" -or $_.CommandLine -like "*get_diff.ps1*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
```

Start the hidden loop:

```powershell
Start-Process powershell.exe `
  -ArgumentList "-NoLogo -NoProfile -ExecutionPolicy Bypass -File C:\project\ckb-sync\get_diff_loop.ps1 -Net auto" `
  -WindowStyle Hidden
```

Check that the loop is running:

```powershell
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -like "*get_diff_loop.ps1*" } |
  Select-Object ProcessId,CommandLine
```

Check collection logs:

```powershell
Get-Content C:\project\ckb-sync\get_diff_loop.log -Tail 20
Get-Content C:\project\ckb-sync\get_diff_task.log -Tail 20
Get-Content C:\project\ckb-sync\diff_$(Get-Date -Format yyyy-MM-dd).log -Tail 10
```

Healthy log lines look like:

```text
loop start net=main interval=1200 timeout=180
run start
run done exit=0
sleep 1195
```

## Stop diff collection

```powershell
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -like "*get_diff_loop.ps1*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
```

## Repeated completion reports

If identical reports arrive about every 20 minutes, check the matching result log
and `get_diff_task.log`. After a successful send, the result log must contain a
line such as `mainnet report_sent: 2026-09-13 09:20:58`. This marker is appended
after sending, so its absence from the Discord message itself is normal.

Older versions used `Start-Process` with redirected output followed by
`WaitForExit()`. On Windows PowerShell this can leave `ExitCode` empty even when
Python exits successfully ([PowerShell issue #5421](https://github.com/PowerShell/PowerShell/issues/5421)).
The collector then reports `sendMsg.py exited with code `, omits `report_sent`,
and sends the same completed report again on the next collection. An HTTP success
line immediately followed by this empty-exit-code warning confirms this failure.
Older `get_diff_task.ps1` versions only captured error/success streams (`2>&1`),
so the sender's host output and warnings were missing from the task log.
The updated wrapper captures all streams as they arrive, including diagnostics
before an exception, and propagates the collector's exit code. A historical
`done exit=0` alone does not prove that the report was delivered or marked sent.

`get_diff.ps1` now owns the Python process directly to preserve its exit code and
holds an exclusive per-report lock across checking, sending, and writing the
marker. Python output is explicitly UTF-8 so printing the Chinese success log
cannot fail because of an ASCII/legacy output encoding after delivery.
A failed send can still retry; a recorded successful send is skipped.
State-write errors stop finalization instead of silently continuing. Lock files
end in `.report.lock`; the operating system releases the lock when the collector
exits, so the presence of the file alone does not mean a collection is running.

Deploy the updated `get_diff.ps1` and `get_diff_task.ps1` to the server. The hidden loop starts a fresh
collector process each cycle and will load the new script. Reinitializing CKB
with `sync.ps1` is not needed for this fix.

An old report that was delivered but lacks `report_sent` will be retried once by
the updated collector and then marked. To prevent even that retry, stop active
collectors and append a `mainnet report_sent: <yyyy-MM-dd HH:mm:ss>` line (or
`testnet` for a testnet report) to the exact result log whose delivery you have
verified, then restart collection. Do not mark a report whose delivery is unknown.

Offline regression checks use a temporary simulated Python sender and make no
Discord or CKB RPC requests. Run them with Python 3 and PowerShell (including
Windows PowerShell 5.1):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\windows-report.Tests.ps1
# If Python is not on PATH, also pass -PythonExecutable C:\path\to\python.exe
```

## Migrate existing server to native metrics

Use this when an old Windows node was started with the proxy-based metrics setup. It preserves the existing CKB data directory.

```powershell
cd C:\project\ckb-sync
git pull

# Stop helpers that may keep old settings or the old proxy alive.
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -like "*metrics_proxy.py*" -or $_.CommandLine -like "*get_diff_loop.ps1*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# Stop CKB only; this does not delete any chain data.
Stop-Process -Name ckb -Force -ErrorAction SilentlyContinue

# Remove any old Windows portproxy entry for 8100.
netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=8100

# Point the existing mainnet ckb.toml at CKB's native public metrics port.
$ckbDir = Get-ChildItem -Directory -Filter "mainnet_ckb_*_x86_64-pc-windows-msvc" |
  Sort-Object LastWriteTime -Descending |
  Select-Object -First 1

if (-not $ckbDir) {
  throw "Cannot find mainnet CKB directory"
}

$toml = Join-Path $ckbDir.FullName "ckb.toml"
$content = Get-Content -LiteralPath $toml -Raw
$target = 'target = { type = "prometheus", listen_address = "0.0.0.0:8100" }'

if ($content -match '(?m)^\s*\[metrics\.exporter\.prometheus\]') {
  $content = [regex]::Replace(
    $content,
    '(?m)^\s*target\s*=\s*\{\s*type\s*=\s*"prometheus"\s*,\s*listen_address\s*=\s*"[^"]+"\s*\}\s*$',
    $target
  )
}
else {
  $content = $content.TrimEnd() + "`r`n`r`n[metrics.exporter.prometheus]`r`n$target`r`n"
}

Set-Content -LiteralPath $toml -Value $content -Encoding UTF8

# Make sure Windows Firewall allows Prometheus to scrape 8100.
if (-not (Get-NetFirewallRule -DisplayName "CKB Prometheus Metrics 8100" -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName "CKB Prometheus Metrics 8100" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8100
}

# Restart CKB from the existing data directory.
Start-Process -FilePath "$($ckbDir.FullName)\ckb.exe" `
  -ArgumentList "run" `
  -WorkingDirectory $ckbDir.FullName `
  -WindowStyle Hidden

"1`n0" | Set-Content -Encoding ASCII C:\project\ckb-sync\env.txt

# Restart the diff collector.
Start-Process powershell.exe `
  -ArgumentList "-NoLogo -NoProfile -ExecutionPolicy Bypass -File C:\project\ckb-sync\get_diff_loop.ps1 -Net auto" `
  -WorkingDirectory "C:\project\ckb-sync" `
  -WindowStyle Hidden
```

## Metrics checks

CKB exposes Prometheus metrics directly on the public scrape port:

```powershell
curl.exe -i http://127.0.0.1:8100
```

The metrics port should be owned by `ckb.exe`, not a Python proxy:

```powershell
$metricsPid = (Get-NetTCPConnection -LocalPort 8100 -State Listen -ErrorAction SilentlyContinue |
  Select-Object -First 1 -ExpandProperty OwningProcess)
Get-Process -Id $metricsPid
```

From another machine:

```bash
curl -s http://47.131.93.120:8100 | head -30
```

If public access does not work but local access does, check AWS Security Group, subnet NACL, and Windows Firewall for TCP `8100`.

When migrating from an older proxy-based setup, stop the old proxy process:

```powershell
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -like "*metrics_proxy.py*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
```

## Progress checks

```powershell
Get-Content C:\project\ckb-sync\diff_$(Get-Date -Format yyyy-MM-dd).log -Tail 10
```

Example:

```text
height: 11267873 indexer_tip: 10631624 mainnet_height: 19371697 difference: 8740073 height_sync_rate: 58.17% sync_rate: 54.88%
```

## Common pitfalls

- `sync.ps1 main 0` does not mean "do not restart"; it means "write without_restart_result and use .without_restart_env". The script still reinitializes CKB.
- Do not schedule `sync.ps1` every 2 hours for a without-restart round.
- Task Scheduler direct PowerShell actions may get stuck in `0x41301` running state. Prefer the hidden `get_diff_loop.ps1` approach for diff collection.
- Empty `mainnet_height` fields in old logs were caused by remote tip fetch failures. Newer `get_diff.ps1` writes `fetch_failed`.
