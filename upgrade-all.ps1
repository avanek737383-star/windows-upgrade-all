<#
.SYNOPSIS
  Windows Upgrade All v1.2.2 - the Windows counterpart of Mac Upgrade All.
  One command that updates everything it can find, and honestly lists
  what it cannot force.

.DESCRIPTION
  Every run re-scans the machine, so installing/uninstalling software
  just rolls with it - nothing is hardcoded:
    1. Inventory scan (registry uninstall entries, diffed vs last run:
       new installs and uninstalls are named)
    2. winget upgrade --all --include-unknown (pins respected unless
       -IncludePinned; pinned packages are listed, never hidden)
    3. WSL: wsl --update, then package upgrades inside every distro
       (apt/dnf/pacman/apk auto-detected, run as root so no sudo
       password prompt; docker-desktop distros skipped). Homebrew
       inside a distro is auto-detected too (PATH, the standard
       /home/linuxbrew/.linuxbrew prefix, or ~/.linuxbrew) and run
       as the distro's default user - brew refuses to run as root -
       with brew update + brew upgrade + brew cleanup. If brew is
       not installed in a distro, that is reported, not hidden.
    4. Extra managers, only if actually installed: Chocolatey, Scoop,
       npm global, uv tools, .NET global tools, cargo (cargo-update).
       pip outdated packages are reported, only pip itself is upgraded
       (bulk-upgrading a Python env can break things that depend on it).
    5. Windows Update: pending updates are always listed; installing
       them needs -WindowsUpdate or answering yes at the prompt.
       -Yes alone never installs Windows updates and never reboots.

  A failing step never aborts the rest. Per-step [ OK ]/[FAIL]/[SKIP]
  progress, a summary table, and a transcript log under
  %LOCALAPPDATA%\windows-upgrade-all\logs\.

  Note on running over SSH (e.g. from the Mac "Windows Updater.command"):
  installers that demand an interactive UAC prompt can fail in an SSH
  session. Those show up as a winget [FAIL] with the exit code - rerun
  from the desktop for those, everything else still updated.

  Since v1.2.1 the Mac launcher does not run this script over SSH
  directly: run-detached.ps1 supervises it as a WMI-owned detached
  process with an ack/status/output-log per run, and the Mac streams
  the log by offset with soft-retry reconnects. That way winget
  upgrading Tailscale (tailscaled restarts, SSH dies) no longer kills
  the run mid-list, as it did Dec 18, 2026 after 1 of 12 upgrades.

.PARAMETER Check
  Report only. Nothing is upgraded. (Inventory + log files still save,
  and WSL distros are briefly started to count pending packages, then
  stopped again if they were stopped before.)
.PARAMETER Yes
  No prompts. Windows Update install is skipped unless -WindowsUpdate.
.PARAMETER WindowsUpdate
  Also download and install pending Windows updates (may need a reboot
  afterwards - reported, never forced).
.PARAMETER IncludePinned
  Include winget-pinned packages in the upgrade.
.PARAMETER NoWinget
  Skip the winget step.
.PARAMETER NoWsl
  Skip the WSL step.
.PARAMETER NoExtras
  Skip Chocolatey/Scoop/npm/uv/.NET/cargo/pip detection.
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Yes,
    [switch]$WindowsUpdate,
    [switch]$IncludePinned,
    [switch]$NoWinget,
    [switch]$NoWsl,
    [switch]$NoExtras,
    [switch]$WuWorker,
    [switch]$Help
)

$Version = '1.2.2'
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$env:WSL_UTF8 = '1'

if ($Help) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}


# ------------------------------------------------- Windows Update worker
# SSH sessions land in session 0, where the Windows Update COM API
# refuses Search() with Access Denied (0x80070005) even for admins
# (seen live Dec 19, 2026). The fix: a scheduled task registered
# Interactive/Highest for this user runs this same script with
# -WuWorker inside the logged-on console session, where Search()
# works (probe verified Dec 19, 2026: session 2 found the pending
# Defender update SSH could not). Request/result/log are files in
# %LOCALAPPDATA%\windows-upgrade-all\ so the SSH-side run can stream
# progress and report the real result. Never reboots.
if ($WuWorker) {
    $wuState = Join-Path $env:LOCALAPPDATA 'windows-upgrade-all'
    New-Item -ItemType Directory -Force -Path $wuState | Out-Null
    $req = Get-Content (Join-Path $wuState 'wu-request.json') -Raw | ConvertFrom-Json
    $wuLog = Join-Path $wuState ("wu-worker-{0}.log" -f $req.id)
    $wuResultFile = Join-Path $wuState ("wu-result-{0}.json" -f $req.id)
    function Write-WuLog { param([string]$Text)
        ("{0} {1}" -f (Get-Date -Format 'HH:mm:ss'), $Text) | Add-Content -Path $wuLog -Encoding UTF8 }
    $result = [ordered]@{ ok=$false; count=0; titles=@(); installed=$false
        resultCode=$null; rebootRequired=$false; error=$null
        session=(Get-Process -Id $PID).SessionId }
    try {
        Write-WuLog "worker start (session $($result.session), install=$($req.install))"
        $session = New-Object -ComObject Microsoft.Update.Session
        $search = $session.CreateUpdateSearcher().Search('IsInstalled=0 and IsHidden=0')
        $pending = $search.Updates
        $result.count = $pending.Count
        for ($i = 0; $i -lt $pending.Count; $i++) {
            $result.titles += $pending.Item($i).Title
            Write-WuLog ("pending: {0}" -f $pending.Item($i).Title)
        }
        if ($req.install -and $pending.Count -gt 0) {
            $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
            for ($i = 0; $i -lt $pending.Count; $i++) {
                $u = $pending.Item($i)
                if (-not $u.EulaAccepted) { $u.AcceptEula() }
                $toInstall.Add($u) | Out-Null
            }
            Write-WuLog 'Downloading...'
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $toInstall
            $downloader.Download() | Out-Null
            Write-WuLog 'Installing...'
            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $toInstall
            $installResult = $installer.Install()
            $result.installed = $true
            $result.resultCode = $installResult.ResultCode
            $result.rebootRequired = [bool]$installResult.RebootRequired
            Write-WuLog ("install result code {0}, rebootRequired={1}" -f $result.resultCode, $result.rebootRequired)
        }
        $result.ok = $true
    } catch {
        $result.error = $_.Exception.Message
        Write-WuLog ("ERROR: {0}" -f $result.error)
    }
    $result | ConvertTo-Json -Depth 4 | Set-Content -Path $wuResultFile -Encoding UTF8
    Write-WuLog 'worker done'
    if ($result.ok) { exit 0 } else { exit 1 }
}

function Invoke-WindowsUpdateViaTask {
    # Delegate search/install to the Interactive scheduled-task worker
    # (see -WuWorker above). Streams worker log lines as they appear,
    # heartbeats while waiting, and times out loudly instead of hanging.
    param([bool]$Install)
    $taskName = 'WindowsUpgradeAll-WindowsUpdate'
    $wuState = Join-Path $env:LOCALAPPDATA 'windows-upgrade-all'
    New-Item -ItemType Directory -Force -Path $wuState | Out-Null
    $id = Get-Date -Format 'yyyyMMdd-HHmmss'
    $resultFile = Join-Path $wuState ("wu-result-{0}.json" -f $id)
    $workerLog = Join-Path $wuState ("wu-worker-{0}.log" -f $id)
    @{ id = $id; install = $Install } | ConvertTo-Json |
        Set-Content -Path (Join-Path $wuState 'wu-request.json') -Encoding UTF8
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
        '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -WuWorker' -f $PSCommandPath)
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal `
        -Settings $settings -Force | Out-Null
    Write-Host "  SSH session 0 cannot use the Windows Update API - delegating to scheduled task '$taskName' in your logged-on session..."
    Start-ScheduledTask -TaskName $taskName
    $deadline = (Get-Date).AddMinutes(45)
    $shown = 0; $lastBeat = Get-Date; $started = Get-Date
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $workerLog) {
            $lines = @(Get-Content $workerLog -ErrorAction SilentlyContinue)
            while ($shown -lt $lines.Count) { Write-Host "  [wu] $($lines[$shown])"; $shown++ }
        }
        if (Test-Path $resultFile) {
            Start-Sleep -Milliseconds 500
            return (Get-Content $resultFile -Raw | ConvertFrom-Json)
        }
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task -and $task.State -eq 'Ready' -and ((Get-Date) - $started).TotalSeconds -gt 20) {
            throw "scheduled task '$taskName' finished without a result file (is $env:USERNAME logged on at the console?)"
        }
        if (((Get-Date) - $lastBeat).TotalSeconds -ge 30) {
            Write-Host '  ... Windows Update worker still running (search/download can take minutes)'
            $lastBeat = Get-Date
        }
        Start-Sleep -Seconds 2
    }
    throw "Windows Update worker timed out after 45 minutes (task '$taskName' may still be running; log: $workerLog)"
}

$script:Results = @()
function Add-Result {
    param([string]$Name, [string]$Status, [string]$Detail)
    $script:Results += [pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail }
    Write-Host ("[{0}] {1} - {2}" -f $Status.PadLeft(4), $Name, $Detail)
}
function Write-Step {
    param([string]$Text)
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}
function Test-Cmd {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}
function Resolve-JunctionPath {
    # Rewrite any junction components in a path to their real targets.
    # Needed for uv: its managed-Python "minor version" directory is a
    # junction (cpython-3.11-... -> cpython-3.11.15-...), and Windows
    # refuses to traverse a junction created at a lower integrity level
    # from an elevated process ("untrusted mount point", os error 448).
    # OpenSSH sessions for an admin account run elevated, so a uv tool
    # whose pyvenv.cfg home points through that junction looks like its
    # environment vanished ("environment not found") even though every
    # file is present. Pointing home at the real directory fixes it
    # for both elevated and normal sessions.
    param([string]$Path)
    $parts = $Path -split '\\'
    $current = $parts[0]
    foreach ($part in ($parts | Select-Object -Skip 1)) {
        if (-not $part) { continue }
        $candidate = "$current\$part"
        $item = Get-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType -eq 'Junction' -and $item.Target) {
            $current = [string]($item.Target | Select-Object -First 1)
        } else {
            $current = $candidate
        }
    }
    return $current
}
function Repair-UvToolHomes {
    # Scan every uv tool environment; if its pyvenv.cfg home python is
    # unreachable but the junction-resolved home works, rewrite home to
    # the resolved path (real runs only - check mode just reports).
    # Returns @{ Repaired = @(); Repairable = @(); Broken = @() }.
    param([switch]$ReportOnly)
    $result = @{ Repaired = @(); Repairable = @(); Broken = @() }
    $toolsDir = (& uv tool dir 2>$null | Select-Object -First 1)
    if (-not $toolsDir -or -not (Test-Path -LiteralPath $toolsDir)) { return $result }
    foreach ($tool in (Get-ChildItem -LiteralPath $toolsDir -Directory -ErrorAction SilentlyContinue)) {
        $cfg = Join-Path $tool.FullName 'pyvenv.cfg'
        if (-not (Test-Path -LiteralPath $cfg)) { continue }
        $lines = Get-Content -LiteralPath $cfg
        $homeLine = $lines | Where-Object { $_ -match '^\s*home\s*=' } | Select-Object -First 1
        if (-not $homeLine) { continue }
        $homePath = ($homeLine -split '=', 2)[1].Trim()
        if (Test-Path -LiteralPath (Join-Path $homePath 'python.exe')) { continue }
        $resolved = Resolve-JunctionPath $homePath
        if ($resolved -ne $homePath -and (Test-Path -LiteralPath (Join-Path $resolved 'python.exe'))) {
            if ($ReportOnly) {
                $result.Repairable += $tool.Name
                Write-Host "  uv tool '$($tool.Name)': environment home points through a junction this session cannot traverse; a real run will repoint it to $resolved"
            } else {
                Copy-Item -LiteralPath $cfg "$cfg.bak-junction-home" -Force -ErrorAction SilentlyContinue
                $lines = $lines | ForEach-Object {
                    if ($_ -match '^\s*home\s*=') { "home = $resolved" } else { $_ }
                }
                Set-Content -LiteralPath $cfg -Value $lines -Encoding ascii
                $result.Repaired += $tool.Name
                Write-Host "  uv tool '$($tool.Name)': repointed environment home from junction $homePath to $resolved (backup: pyvenv.cfg.bak-junction-home)"
            }
        } else {
            $result.Broken += $tool.Name
            Write-Host "  uv tool '$($tool.Name)': environment home $homePath has no reachable python.exe and no junction target fixes it"
        }
    }
    return $result
}

$stateDir = Join-Path $env:LOCALAPPDATA 'windows-upgrade-all'
$logDir = Join-Path $stateDir 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ("upgrade-all-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
try { Start-Transcript -Path $logFile | Out-Null } catch { }

$mode = if ($Check) { 'CHECK (report only, nothing will be upgraded)' } else { 'UPGRADE' }
Write-Host "Windows Upgrade All v$Version - $mode - $env:COMPUTERNAME - $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
Write-Host "Log: $logFile"

try {

# ---------------------------------------------------------------- inventory
Write-Step 'Inventory scan (dynamic - rolls with installs/uninstalls)'
$uninstallPaths = @(
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$apps = @()
foreach ($p in $uninstallPaths) {
    $apps += Get-ItemProperty $p -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName } |
        ForEach-Object { "{0}`t{1}" -f $_.DisplayName.Trim(), $_.DisplayVersion }
}
$apps = $apps | Sort-Object -Unique
$inventoryFile = Join-Path $stateDir 'inventory.tsv'
$previous = @()
if (Test-Path $inventoryFile) { $previous = Get-Content $inventoryFile }
if ($previous.Count -gt 0) {
    $prevNames = $previous | ForEach-Object { ($_ -split "`t")[0] }
    $currNames = $apps | ForEach-Object { ($_ -split "`t")[0] }
    $newApps = $currNames | Where-Object { $prevNames -notcontains $_ }
    $goneApps = $prevNames | Where-Object { $currNames -notcontains $_ }
    foreach ($n in ($newApps | Select-Object -First 20)) { Write-Host "  [NEW] $n" }
    foreach ($n in ($goneApps | Select-Object -First 20)) { Write-Host "  [GONE] $n" }
    if (-not $newApps -and -not $goneApps) { Write-Host '  No installs/uninstalls since last run.' }
    Add-Result 'Inventory' 'OK' ("{0} installed programs scanned, {1} new, {2} gone since last run" -f $apps.Count, @($newApps).Count, @($goneApps).Count)
} else {
    Add-Result 'Inventory' 'OK' ("{0} installed programs scanned, baseline saved" -f $apps.Count)
}
$apps | Set-Content -Path $inventoryFile -Encoding UTF8

$managers = @()
foreach ($c in 'winget','wsl','choco','scoop','npm','uv','dotnet','cargo','pip') {
    if (Test-Cmd $c) { $managers += $c }
}
Write-Host "  Managers detected: $($managers -join ', ')"

# ------------------------------------------------------------------- winget
if ($NoWinget) {
    Add-Result 'winget' 'SKIP' '-NoWinget'
} elseif (-not (Test-Cmd 'winget')) {
    Add-Result 'winget' 'SKIP' 'winget not installed'
} else {
    Write-Step 'winget (upgrade --all --include-unknown)'
    if (-not $Check) {
        # No --accept-source-agreements here: winget source update
        # rejects it (that flag belongs to upgrade/install). Seen
        # live Dec 15, 2026 on winget 1.30.320.
        & winget source update
    }
    $upgradeList = & winget upgrade --include-unknown --accept-source-agreements
    $upgradeList | ForEach-Object { Write-Host $_ }
    $pending = @($upgradeList | Where-Object { $_ -match '\s(winget|msstore)\s*$' }).Count
    $pinList = & winget pin list
    $pins = @($pinList | Where-Object { $_ -match '\s(winget|msstore)\s+(Pinning|Blocking|Gating)\s*$' })
    if ($pins.Count -gt 0) {
        Write-Host "  Pinned packages (respected unless -IncludePinned):"
        $pinList | ForEach-Object { Write-Host "  $_" }
    }
    if ($Check) {
        Add-Result 'winget' 'OK' "$pending upgrade(s) available, $($pins.Count) pinned"
    } elseif ($pending -eq 0 -and -not $IncludePinned) {
        Add-Result 'winget' 'OK' 'everything already up to date'
    } else {
        $wingetArgs = @('upgrade','--all','--include-unknown',
            '--accept-package-agreements','--accept-source-agreements',
            '--silent','--disable-interactivity')
        if ($IncludePinned) { $wingetArgs += '--include-pinned' }
        & winget @wingetArgs
        if ($LASTEXITCODE -eq 0) {
            Add-Result 'winget' 'OK' "$pending package(s) upgraded"
        } else {
            Add-Result 'winget' 'FAIL' ("winget exited {0} - some packages may still have upgraded; admin/UAC installers can fail over SSH, rerun from the desktop for those" -f $LASTEXITCODE)
        }
    }
}

# ---------------------------------------------------------------------- WSL
if ($NoWsl) {
    Add-Result 'WSL' 'SKIP' '-NoWsl'
} elseif (-not (Test-Cmd 'wsl')) {
    Add-Result 'WSL' 'SKIP' 'WSL not installed'
} else {
    Write-Step 'WSL (kernel/runtime + packages inside each distro)'
    $distros = @(& wsl --list --quiet | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and $_ -notmatch '^docker-desktop' })
    $verbose = (& wsl --list --verbose) -join "`n"
    if ($distros.Count -eq 0) {
        Add-Result 'WSL' 'SKIP' 'no distros installed'
    } else {
        Write-Host "  Distros: $($distros -join ', ')"
        if ($Check) {
            (& wsl --version | Select-Object -First 1) | ForEach-Object { Write-Host "  $_" }
            foreach ($d in $distros) {
                $wasStopped = $verbose -match ("(?m)^\*?\s*{0}\s+Stopped" -f [regex]::Escape($d))
                $count = & wsl -d $d -u root --exec sh -c 'if command -v apt >/dev/null 2>&1; then apt list --upgradable 2>/dev/null | tail -n +2 | wc -l; else echo n/a; fi'
                Write-Host "  $d : $count package(s) upgradable (per last package-list update inside the distro)"
                # Homebrew inside the distro: detect as the default user
                # (brew refuses root). Standard Linuxbrew prefix + ~/.linuxbrew
                # are checked directly because a non-login sh may not have
                # brew on PATH yet. NOTE: no double quotes in these sh snippets -
                # PowerShell 5.1 mangles embedded quotes in native (wsl.exe) args,
                # and wsl without --exec expands $vars Windows-side before sh sees them.
                $brewCheck = @(& wsl -d $d --exec sh -c 'brew_bin=$(command -v brew 2>/dev/null); [ -x ${brew_bin:-/nonexistent} ] || brew_bin=/home/linuxbrew/.linuxbrew/bin/brew; [ -x $brew_bin ] || brew_bin=$HOME/.linuxbrew/bin/brew; if [ -x $brew_bin ]; then echo found:$brew_bin; $brew_bin outdated 2>/dev/null; else echo not-installed; fi')
                if ($brewCheck.Count -eq 0 -or $brewCheck[0] -eq 'not-installed') {
                    Write-Host "  $d : Homebrew not installed in this distro (nothing to update; install it and future runs pick it up automatically)"
                } else {
                    $brewOutdated = @($brewCheck | Select-Object -Skip 1 | Where-Object { $_ -match '\S' })
                    Write-Host "  $d : Homebrew found ($($brewCheck[0] -replace '^found:','')), $($brewOutdated.Count) formula(e) outdated (per last brew update)"
                    foreach ($line in $brewOutdated) { Write-Host "    $line" }
                }
                if ($wasStopped) { & wsl --terminate $d | Out-Null }
            }
            Add-Result 'WSL' 'OK' ("{0} distro(s) checked: {1}" -f $distros.Count, ($distros -join ', '))
        } else {
            & wsl --update
            $wslUpdateRc = $LASTEXITCODE
            $distroResults = @()
            foreach ($d in $distros) {
                $wasStopped = $verbose -match ("(?m)^\*?\s*{0}\s+Stopped" -f [regex]::Escape($d))
                Write-Host "  --- $d ---"
                $mgr = (& wsl -d $d -u root --exec sh -c 'command -v apt-get || command -v dnf || command -v pacman || command -v apk') |
                    Select-Object -First 1
                $cmd = $null
                if ($mgr -match 'apt-get') {
                    $cmd = 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade && apt-get -y autoremove'
                } elseif ($mgr -match 'dnf') {
                    $cmd = 'dnf -y upgrade'
                } elseif ($mgr -match 'pacman') {
                    $cmd = 'pacman -Syu --noconfirm'
                } elseif ($mgr -match 'apk') {
                    $cmd = 'apk update && apk upgrade'
                }
                if (-not $cmd) {
                    $distroResults += "$d no known package manager"
                } else {
                    & wsl -d $d -u root --exec sh -c $cmd
                    if ($LASTEXITCODE -eq 0) { $distroResults += "$d upgraded" }
                    else { $distroResults += "$d FAILED (exit $LASTEXITCODE)" }
                }
                # Homebrew inside the distro, as the default user (brew
                # refuses root). Detected fresh every run, so installing
                # brew later expands coverage automatically.
                $brewBin = (& wsl -d $d --exec sh -c 'brew_bin=$(command -v brew 2>/dev/null); [ -x ${brew_bin:-/nonexistent} ] || brew_bin=/home/linuxbrew/.linuxbrew/bin/brew; [ -x $brew_bin ] || brew_bin=$HOME/.linuxbrew/bin/brew; [ -x $brew_bin ] && printf %s $brew_bin; true') |
                    Select-Object -First 1
                if (-not $brewBin) {
                    Write-Host "  $d : Homebrew not installed in this distro, skipping brew"
                    $distroResults += "$d brew not installed"
                } else {
                    Write-Host "  $d : Homebrew found at $brewBin - brew update + upgrade + cleanup"
                    & wsl -d $d --exec sh -c 'brew_bin=$(command -v brew 2>/dev/null); [ -x ${brew_bin:-/nonexistent} ] || brew_bin=/home/linuxbrew/.linuxbrew/bin/brew; [ -x $brew_bin ] || brew_bin=$HOME/.linuxbrew/bin/brew; HOMEBREW_NO_ANALYTICS=1 $brew_bin update && HOMEBREW_NO_ANALYTICS=1 $brew_bin upgrade && $brew_bin cleanup'
                    if ($LASTEXITCODE -eq 0) { $distroResults += "$d brew upgraded" }
                    else { $distroResults += "$d brew FAILED (exit $LASTEXITCODE)" }
                }
                if ($wasStopped) { & wsl --terminate $d | Out-Null }
            }
            $failed = $distroResults | Where-Object { $_ -match 'FAILED' }
            if ($wslUpdateRc -ne 0) {
                Add-Result 'WSL' 'FAIL' ("wsl --update exited {0}; distros: {1}" -f $wslUpdateRc, ($distroResults -join '; '))
            } elseif ($failed) {
                Add-Result 'WSL' 'FAIL' ($distroResults -join '; ')
            } else {
                Add-Result 'WSL' 'OK' ("runtime updated; " + ($distroResults -join '; '))
            }
        }
    }
}

# ------------------------------------------------------------------- extras
if ($NoExtras) {
    Add-Result 'Extras' 'SKIP' '-NoExtras'
} else {
    Write-Step 'Extra managers (only ones actually installed run)'

    if (Test-Cmd 'choco') {
        if ($Check) { & choco outdated }
        else { & choco upgrade all -y }
        Add-Result 'Chocolatey' $(if ($LASTEXITCODE -eq 0) {'OK'} else {'FAIL'}) "exit $LASTEXITCODE"
    }
    if (Test-Cmd 'scoop') {
        if ($Check) { & scoop status }
        else { & scoop update; & scoop update '*' }
        Add-Result 'Scoop' $(if ($LASTEXITCODE -eq 0) {'OK'} else {'FAIL'}) "exit $LASTEXITCODE"
    }
    if (Test-Cmd 'npm') {
        if ($Check) {
            & npm outdated -g
            Add-Result 'npm global' 'OK' 'outdated list above (empty = current)'
        } else {
            & npm update -g
            Add-Result 'npm global' $(if ($LASTEXITCODE -eq 0) {'OK'} else {'FAIL'}) "exit $LASTEXITCODE"
        }
    }
    if (Test-Cmd 'uv') {
        if ($Check) {
            $uvRepair = Repair-UvToolHomes -ReportOnly
            & uv tool list
            if ($uvRepair.Broken.Count -gt 0) {
                Add-Result 'uv tools' 'FAIL' ("broken environment(s): {0} - reinstall with 'uv tool install <name> --reinstall'" -f ($uvRepair.Broken -join ', '))
            } elseif ($uvRepair.Repairable.Count -gt 0) {
                Add-Result 'uv tools' 'OK' ("installed tools listed above; {0} environment home(s) will be repointed off a junction on a real run: {1}" -f $uvRepair.Repairable.Count, ($uvRepair.Repairable -join ', '))
            } else {
                Add-Result 'uv tools' 'OK' 'installed tools listed above'
            }
        } else {
            $uvRepair = Repair-UvToolHomes
            & uv tool upgrade --all
            $uvRc = $LASTEXITCODE
            if ($uvRc -eq 0 -and $uvRepair.Broken.Count -eq 0) {
                $repairNote = if ($uvRepair.Repaired.Count -gt 0) { "; repointed junction home(s): $($uvRepair.Repaired -join ', ')" } else { '' }
                Add-Result 'uv tools' 'OK' "all tools upgraded$repairNote"
            } elseif ($uvRepair.Broken.Count -gt 0) {
                Add-Result 'uv tools' 'FAIL' ("broken environment(s): {0} - reinstall with 'uv tool install <name> --reinstall' (uv exit {1})" -f ($uvRepair.Broken -join ', '), $uvRc)
            } else {
                Add-Result 'uv tools' 'FAIL' "uv tool upgrade --all exit $uvRc"
            }
        }
    }
    if (Test-Cmd 'dotnet') {
        $sdks = @(& dotnet --list-sdks | Where-Object { $_ -match '\S' })
        if ($sdks.Count -eq 0) {
            Add-Result '.NET tools' 'SKIP' 'dotnet runtime present but no SDK installed'
            $tools = $null
        } else {
        $tools = @(& dotnet tool list --global | Select-Object -Skip 2 |
            ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ })
        if ($tools.Count -eq 0) {
            Add-Result '.NET tools' 'SKIP' 'no global tools installed'
        } elseif ($Check) {
            Add-Result '.NET tools' 'OK' ("{0} global tool(s): {1}" -f $tools.Count, ($tools -join ', '))
        } else {
            $toolFails = 0
            foreach ($t in $tools) {
                & dotnet tool update --global $t
                if ($LASTEXITCODE -ne 0) { $toolFails++ }
            }
            Add-Result '.NET tools' $(if ($toolFails -eq 0) {'OK'} else {'FAIL'}) ("{0} tool(s), {1} failed" -f $tools.Count, $toolFails)
        }
        }
    }
    if (Test-Cmd 'cargo') {
        if (Test-Cmd 'cargo-install-update') {
            if (-not $Check) { & cargo install-update -a }
            Add-Result 'cargo' $(if ($LASTEXITCODE -eq 0) {'OK'} else {'FAIL'}) "exit $LASTEXITCODE"
        } else {
            Add-Result 'cargo' 'SKIP' 'cargo-update not installed (cargo install cargo-update to enable)'
        }
    }
    if (Test-Cmd 'pip') {
        $outdated = @(& pip list --outdated --format=columns | Select-Object -Skip 2 |
            Where-Object { $_ -match '\S' })
        if ($Check) {
            Add-Result 'pip' 'OK' ("{0} outdated package(s) reported only - bulk pip upgrades can break dependent apps, upgrade pip itself on a real run" -f $outdated.Count)
        } else {
            & python -m pip install --upgrade pip
            Add-Result 'pip' $(if ($LASTEXITCODE -eq 0) {'OK'} else {'FAIL'}) ("pip itself upgraded; {0} other outdated package(s) left alone on purpose" -f $outdated.Count)
        }
    }
}

# ------------------------------------------------------------ Windows Update
Write-Step 'Windows Update'
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $search = $searcher.Search('IsInstalled=0 and IsHidden=0')
    $pendingUpdates = $search.Updates
    if ($pendingUpdates.Count -eq 0) {
        Add-Result 'Windows Update' 'OK' 'no pending updates'
    } else {
        for ($i = 0; $i -lt $pendingUpdates.Count; $i++) {
            Write-Host "  - $($pendingUpdates.Item($i).Title)"
        }
        $installWU = $false
        if ($Check) {
            Add-Result 'Windows Update' 'OK' ("{0} pending update(s) listed above (not installed in check mode)" -f $pendingUpdates.Count)
        } elseif ($WindowsUpdate) {
            $installWU = $true
        } elseif (-not $Yes) {
            $answer = Read-Host "Install these $($pendingUpdates.Count) Windows update(s) now? May require a reboot afterwards [y/N]"
            $installWU = ($answer -match '^[yY]')
            if (-not $installWU) {
                Add-Result 'Windows Update' 'SKIP' ("{0} pending, declined at prompt (rerun with -WindowsUpdate to install)" -f $pendingUpdates.Count)
            }
        } else {
            Add-Result 'Windows Update' 'SKIP' ("{0} pending; -Yes alone never installs Windows updates (add -WindowsUpdate)" -f $pendingUpdates.Count)
        }
        if ($installWU) {
            $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
            for ($i = 0; $i -lt $pendingUpdates.Count; $i++) {
                $u = $pendingUpdates.Item($i)
                if (-not $u.EulaAccepted) { $u.AcceptEula() }
                $toInstall.Add($u) | Out-Null
            }
            Write-Host '  Downloading...'
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $toInstall
            $downloader.Download() | Out-Null
            Write-Host '  Installing...'
            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $toInstall
            $installResult = $installer.Install()
            $rebootNote = if ($installResult.RebootRequired) { ' - REBOOT REQUIRED to finish' } else { '' }
            Add-Result 'Windows Update' $(if ($installResult.ResultCode -eq 2) {'OK'} else {'FAIL'}) ("install result code {0}{1}" -f $installResult.ResultCode, $rebootNote)
        }
    }
} catch {
    # Session-0 (SSH) Access Denied is expected - delegate to the
    # Interactive scheduled-task worker instead of failing the step.
    if ($_.Exception.Message -match 'Access is denied|0x80070005') {
        try {
            $installWU = $false
            if ($WindowsUpdate -and -not $Check) { $installWU = $true }
            elseif (-not $Check -and -not $Yes) {
                $answer = Read-Host 'Install pending Windows updates now? May require a reboot afterwards [y/N]'
                $installWU = ($answer -match '^[yY]')
            }
            $wu = Invoke-WindowsUpdateViaTask -Install $installWU
            foreach ($t in @($wu.titles)) { Write-Host "  - $t" }
            if (-not $wu.ok) {
                Add-Result 'Windows Update' 'FAIL' ("worker (session {0}) failed: {1}" -f $wu.session, $wu.error)
            } elseif ($wu.count -eq 0) {
                Add-Result 'Windows Update' 'OK' 'no pending updates (via scheduled-task worker)'
            } elseif ($Check) {
                Add-Result 'Windows Update' 'OK' ("{0} pending update(s) listed above (not installed in check mode; via scheduled-task worker)" -f $wu.count)
            } elseif ($wu.installed) {
                $rebootNote = if ($wu.rebootRequired) { ' - REBOOT REQUIRED to finish' } else { '' }
                Add-Result 'Windows Update' $(if ($wu.resultCode -eq 2) {'OK'} else {'FAIL'}) ("install result code {0}{1} (via scheduled-task worker, session {2})" -f $wu.resultCode, $rebootNote, $wu.session)
            } else {
                Add-Result 'Windows Update' 'SKIP' ("{0} pending, not installed (add -WindowsUpdate to install; via scheduled-task worker)" -f $wu.count)
            }
        } catch {
            Add-Result 'Windows Update' 'FAIL' ("scheduled-task worker failed: {0}" -f $_.Exception.Message)
        }
    } else {
        Add-Result 'Windows Update' 'FAIL' ("update search failed: {0}" -f $_.Exception.Message)
    }
}

# ------------------------------------------------------------------ summary
Write-Step 'Summary'
$script:Results | Format-Table -AutoSize Name, Status, Detail | Out-String | Write-Host

$rebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($rebootPending) {
    Write-Host 'NOTE: Windows says a reboot is pending to finish earlier updates.' -ForegroundColor Yellow
}
$failCount = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
if ($Check) {
    Write-Host 'Check only - nothing was upgraded. Run without -Check to upgrade.'
} elseif ($failCount -eq 0) {
    Write-Host 'All steps finished clean.'
} else {
    Write-Host "$failCount step(s) failed - see [FAIL] lines above and the log: $logFile" -ForegroundColor Yellow
}

} finally {
    try { Stop-Transcript | Out-Null } catch { }
}

if (@($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) { exit 1 }
exit 0

