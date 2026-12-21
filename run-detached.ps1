<#
.SYNOPSIS
  Detached supervisor for Windows Upgrade All - the soft-retry layer.

.DESCRIPTION
  Why this exists (Dec 18, 2026): the Mac launcher ran upgrade-all.ps1
  directly over SSH. winget upgraded Tailscale first, tailscaled
  restarted, the SSH session the updater was running over died with
  it, and the other 11 upgrades never ran. The Mac terminal sat on a
  dead half-open connection showing a spinner.

  Andrew's fix: detach + ack + soft retry. The run itself lives on
  FREEHPGAMER, owned by WMI (Win32_Process.Create), so no SSH session
  teardown - Tailscale restart included - can kill it. This script is
  the Windows half:

    -Mode Launch -RunId <id> [updater switches]
        Idempotent start. If a run with this RunId is already running
        or done, just ACK it (a lost launch-ack can be retried safely
        without starting a second run). If that run crashed without a
        done-ack, archive its log and relaunch it (the Mac caps how
        many times it asks). If a *different* run is active, ACK that
        one instead of starting a competing run. Otherwise spawn the
        worker detached via WMI and wait for its ack file before
        replying, so the Mac knows the run really started.

    -Mode Worker -RunId <id> [updater switches]
        The detached process. Runs upgrade-all.ps1 with output
        redirected to the run's output.log, heartbeat-updates
        status.json every few seconds, and writes done.json with the
        exit code when finished. -Yes is forced (a detached process
        has nobody to answer Read-Host); Windows Update install still
        needs -WindowsUpdate, which the Mac launcher asks about
        before launching.

    -Mode Poll -RunId <id> -Offset <bytes>
        Prints one header line, then the raw output.log bytes after
        Offset:
          @@ACK state=running|done|crashed|missing offset=<new> exit=<code|->
        The Mac streams by offset, so a dropped connection resumes
        exactly where it left off - no lost or duplicated output.

  Run state lives in %LOCALAPPDATA%\windows-upgrade-all\runs\<RunId>\.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Launch', 'Worker', 'Poll', 'Recover')]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]{2,63}$')]
    [string]$RunId,

    [long]$Offset = 0,

    # Updater switches, mirrored from upgrade-all.ps1.
    [switch]$Check,
    [switch]$Yes,
    [switch]$WindowsUpdate,
    [switch]$IncludePinned,
    [switch]$NoWinget,
    [switch]$NoWsl,
    [switch]$NoExtras
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$scriptDir = Split-Path -Parent $PSCommandPath
$stateRoot = Join-Path $env:LOCALAPPDATA 'windows-upgrade-all\runs'
$runDir = Join-Path $stateRoot $RunId
$statusFile = Join-Path $runDir 'status.json'
$doneFile = Join-Path $runDir 'done.json'
$outputFile = Join-Path $runDir 'output.log'

function Write-JsonAtomic {
    param([string]$Path, [hashtable]$Data)
    $tmp = "$Path.tmp-$PID"
    ($Data | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Test-PidAlive {
    param($ProcessId)
    if (-not $ProcessId) { return $false }
    return [bool](Get-Process -Id ([int]$ProcessId) -ErrorAction SilentlyContinue)
}

function Get-RunState {
    # running | done | crashed | missing, for a run directory.
    param([string]$Dir)
    $done = Read-JsonFile (Join-Path $Dir 'done.json')
    if ($done) { return @{ State = 'done'; Exit = $done.exitCode } }
    $status = Read-JsonFile (Join-Path $Dir 'status.json')
    if (-not $status) { return @{ State = 'missing'; Exit = $null } }
    $heartbeatAge = [int]((Get-Date) - [datetime]$status.heartbeat).TotalSeconds
    if ((Test-PidAlive $status.pid) -or $heartbeatAge -lt 30) {
        # Stale = worker alive (heartbeat fresh) but output.log silent
        # 15+ min: a hung installer (Voicemod, Dec 18-19 2026) held
        # the run hostage ~22h and every launch adopted it forever.
        $out = Join-Path $Dir 'output.log'
        $outAge = 999999
        if (Test-Path -LiteralPath $out) { $outAge = [int]((Get-Date) - (Get-Item -LiteralPath $out).LastWriteTime).TotalSeconds }
        if ($outAge -gt 900) { return @{ State = 'stale'; Exit = $null; Pid = $status.pid; HeartbeatAge = $heartbeatAge; OutputAge = $outAge } }
        return @{ State = 'running'; Exit = $null; Pid = $status.pid; HeartbeatAge = $heartbeatAge; OutputAge = $outAge }
    }
    return @{ State = 'crashed'; Exit = $null; Pid = $status.pid; HeartbeatAge = $heartbeatAge }
}

function Get-UpdaterSwitchArgs {
    $args = @()
    if ($Check) { $args += '-Check' }
    # Detached = nobody to answer prompts. -Yes never installs Windows
    # updates by itself; that still needs -WindowsUpdate (asked on the
    # Mac before launch).
    $args += '-Yes'
    if ($WindowsUpdate) { $args += '-WindowsUpdate' }
    if ($IncludePinned) { $args += '-IncludePinned' }
    if ($NoWinget) { $args += '-NoWinget' }
    if ($NoWsl) { $args += '-NoWsl' }
    if ($NoExtras) { $args += '-NoExtras' }
    return $args
}

if ($Mode -eq 'Recover') {
    # Kill the worker process tree (hung installer included), mark the
    # run done/recovered so no future launch adopts it again.
    $status = Read-JsonFile $statusFile
    if ($status -and $status.pid) {
        & taskkill.exe /PID ([int]$status.pid) /T /F 2>$null | Out-Null
    }
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    Write-JsonAtomic $doneFile @{ runId = $RunId; exitCode = 124; recovered = $true; finished = (Get-Date).ToString('o') }
    Write-Output "@@ACK state=recovered runId=$RunId"
    exit 0
}

if ($Mode -eq 'Poll') {
    $info = Get-RunState $runDir
    $length = 0
    if (Test-Path -LiteralPath $outputFile) {
        $length = (Get-Item -LiteralPath $outputFile).Length
    }
    if ($Offset -gt $length) { $Offset = $length }
    $exitText = if ($null -ne $info.Exit) { [string]$info.Exit } else { '-' }
    $header = "@@ACK state=$($info.State) offset=$length exit=$exitText`n"
    $stdout = [Console]::OpenStandardOutput()
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stdout.Write($headerBytes, 0, $headerBytes.Length)
    if ($length -gt $Offset) {
        $fs = [System.IO.File]::Open($outputFile, 'Open', 'Read', 'ReadWrite')
        try {
            $fs.Seek($Offset, 'Begin') | Out-Null
            $buffer = New-Object byte[] 65536
            while (($read = $fs.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $stdout.Write($buffer, 0, $read)
            }
        } finally { $fs.Dispose() }
    }
    $stdout.Flush()
    exit 0
}

if ($Mode -eq 'Worker') {
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    $started = Get-Date
    Write-JsonAtomic $statusFile @{
        runId = $RunId; pid = $PID; state = 'running'
        started = $started.ToString('o'); heartbeat = $started.ToString('o')
    }
    $updater = Join-Path $scriptDir 'upgrade-all.ps1'
    $switchArgs = (Get-UpdaterSwitchArgs) -join ' '
    # cmd wrapper merges stderr into the same log and preserves the
    # exit code; Start-Process alone cannot redirect both streams to
    # one file.
    $cmdLine = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" {1} > "{2}" 2>&1' -f $updater, $switchArgs, $outputFile
    $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', $cmdLine) `
        -WorkingDirectory $scriptDir -WindowStyle Hidden -PassThru
    while (-not $proc.HasExited) {
        if ($proc.WaitForExit(5000)) { break }
        Write-JsonAtomic $statusFile @{
            runId = $RunId; pid = $PID; state = 'running'
            started = $started.ToString('o'); heartbeat = (Get-Date).ToString('o')
        }
    }
    $exitCode = $proc.ExitCode
    Write-JsonAtomic $doneFile @{
        runId = $RunId; exitCode = $exitCode
        started = $started.ToString('o'); finished = (Get-Date).ToString('o')
    }
    Write-JsonAtomic $statusFile @{
        runId = $RunId; pid = $PID; state = 'done'; exitCode = $exitCode
        started = $started.ToString('o'); heartbeat = (Get-Date).ToString('o')
    }
    exit $exitCode
}

# ---------------------------------------------------------------- Launch
New-Item -ItemType Directory -Force -Path $stateRoot | Out-Null

$existing = Get-RunState $runDir
if ($existing.State -eq 'stale') {
    Write-Output "@@ACK state=stale runId=$RunId outputAge=$($existing.OutputAge)"
    exit 0
}
if ($existing.State -eq 'running' -or $existing.State -eq 'done') {
    # Idempotent retry: the launch already happened, its ack just got
    # lost (or the Mac is reattaching). Never start a second copy.
    Write-Output "@@ACK state=$($existing.State) runId=$RunId existing=1"
    exit 0
}
if ($existing.State -eq 'crashed') {
    # Soft retry of a run that died without a done-ack: keep its log
    # for forensics, then fall through and relaunch under the same id.
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    if (Test-Path -LiteralPath $outputFile) {
        Move-Item -LiteralPath $outputFile -Destination (Join-Path $runDir "output.crashed-$stamp.log") -Force
    }
    Remove-Item -LiteralPath $statusFile -Force -ErrorAction SilentlyContinue
}

# A different run already active? ACK that one; two updaters at once
# would fight over winget/WSL.
foreach ($dir in (Get-ChildItem -LiteralPath $stateRoot -Directory -ErrorAction SilentlyContinue)) {
    if ($dir.Name -eq $RunId) { continue }
    $other = Get-RunState $dir.FullName
    if ($other.State -eq 'running') {
        Write-Output "@@ACK state=running runId=$($dir.Name) existing=1"
        exit 0
    }
    if ($other.State -eq 'stale') {
        Write-Output "@@ACK state=stale runId=$($dir.Name) outputAge=$($other.OutputAge)"
        exit 0
    }
}

New-Item -ItemType Directory -Force -Path $runDir | Out-Null
$switchArgs = (Get-UpdaterSwitchArgs) -join ' '
$workerCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Worker -RunId {1} {2}' -f `
    (Join-Path $scriptDir 'run-detached.ps1'), $RunId, $switchArgs
# WMI owns the new process, so it survives this SSH session ending -
# Start-Process from SSH dies with the session (seen live Dec 4/18).
$result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $workerCmd
    CurrentDirectory = $scriptDir
}
if ($result.ReturnValue -ne 0) {
    Write-Output "@@ACK state=launch-failed runId=$RunId wmi=$($result.ReturnValue)"
    exit 1
}

# Wait for the worker's own ack before replying: "started" must mean
# the worker is actually up, not just that WMI accepted the request.
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $info = Get-RunState $runDir
    if ($info.State -eq 'running' -or $info.State -eq 'done') {
        Write-Output "@@ACK state=$($info.State) runId=$RunId pid=$($result.ProcessId)"
        exit 0
    }
    Start-Sleep -Milliseconds 500
}
Write-Output "@@ACK state=launch-timeout runId=$RunId pid=$($result.ProcessId)"
exit 1

