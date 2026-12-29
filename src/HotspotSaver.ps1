#Requires -Version 5.1
<#
.SYNOPSIS
    Hotspot-saver: block Windows and app updates while you are on a metered hotspot.

.DESCRIPTION
    Commands:
      install      Install the background watcher (needs administrator rights)
      uninstall    Stop and remove the watcher, restore all settings
      status       Show the current Wi-Fi, hotspot match and protection state
      watch        Run the watcher loop in this window (the scheduled task runs this)
      sync         Run one check now (needs administrator rights)
      add <ssid>   Add a hotspot name to config.json
      remove <ssid> Remove a hotspot name from config.json
      list         List the hotspot names in config.json
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'status',

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Arguments
)

$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$repoRoot = Split-Path -Parent $scriptDir
$configPath = Join-Path $repoRoot 'config.json'
$exampleConfigPath = Join-Path $repoRoot 'config.example.json'
$scriptPath = $PSCommandPath

if ($env:HOTSPOT_SAVER_DATA_DIR) {
    $dataDir = $env:HOTSPOT_SAVER_DATA_DIR
} else {
    $dataDir = Join-Path $env:ProgramData 'HotspotSaver'
}
$statePath = Join-Path $dataDir 'state.json'
$logPath = Join-Path $dataDir 'hotspot-saver.log'
$heartbeatPath = Join-Path $dataDir 'heartbeat.txt'
$taskName = 'HotspotSaver'

. (Join-Path $scriptDir 'HotspotSaver.Core.ps1')

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Start-ElevatedSelf {
    param([string]$ElevatedCommand)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $scriptPath, $ElevatedCommand
    $psi.Verb = 'runas'
    $psi.UseShellExecute = $true
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.WaitForExit()
        return $proc.ExitCode
    } catch {
        Write-Host 'Administrator approval was cancelled or failed.'
        return 1
    }
}

function Show-Usage {
    Write-Host @'
Hotspot-saver - pause updates while you are on a metered hotspot

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File src\HotspotSaver.ps1 <command>

Commands:
  install          Install the background watcher (asks for administrator rights)
  uninstall        Remove the watcher and restore all settings
  status           Show Wi-Fi, hotspot match, protection and task state
  add <ssid>       Add a hotspot name to config.json
  remove <ssid>    Remove a hotspot name from config.json
  list             List hotspot names in config.json
  sync             Run one check now (needs administrator rights)
  watch            Run the watcher loop in this window (used by the task)
'@
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

function Install-Saver {
    if (-not (Test-IsAdmin)) {
        Write-Host 'Requesting administrator rights...'
        exit (Start-ElevatedSelf -ElevatedCommand 'install')
    }

    if (-not (Test-Path -LiteralPath $configPath)) {
        if (Test-Path -LiteralPath $exampleConfigPath) {
            Copy-Item -LiteralPath $exampleConfigPath -Destination $configPath
            Write-Host "Created config.json from config.example.json."
        } else {
            Write-SaverConfig -Config (Get-DefaultSaverConfig) -Path $configPath
        }
    }

    $config = Read-SaverConfig -Path $configPath
    if (@($config.hotspots).Count -eq 0) {
        Write-Host 'Note: config.json has no hotspot names yet. Protection stays off until you add one:'
        Write-Host '  ... HotspotSaver.ps1 add "<your hotspot name>"'
    }

    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
    }

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $taskArgs = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" watch' -f $scriptPath

    try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }

    $action = New-ScheduledTaskAction -Execute $psExe -Argument $taskArgs
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force `
        -Description 'Hotspot-saver: blocks updates while connected to a listed hotspot.' | Out-Null

    # Apply protection right away, then start the background watcher.
    $state = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath
    Start-ScheduledTask -TaskName $taskName

    $ssid = Get-CurrentWifiSsid
    Write-Host "Installed scheduled task '$taskName' (runs as SYSTEM at startup)."
    Write-Host ("Current Wi-Fi : {0}" -f $(if ($ssid) { $ssid } else { '(not connected to Wi-Fi)' }))
    Write-Host ("Protection    : {0}" -f $(if ($state.active) { "ACTIVE on `"$($state.hotspot)`"" } else { 'off' }))
    Write-Host ("Data folder   : {0}" -f $dataDir)
}

function Uninstall-Saver {
    if (-not (Test-IsAdmin)) {
        Write-Host 'Requesting administrator rights...'
        exit (Start-ElevatedSelf -ElevatedCommand 'uninstall')
    }

    try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
    Start-Sleep -Milliseconds 600
    try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    Write-Host "Removed scheduled task '$taskName'."

    $state = Read-SaverState -StatePath $statePath
    if ($state.active) {
        $ok = Invoke-SaverRestore -State $state -LogPath $logPath
        if ($ok) {
            Write-Host 'Restored firewall rules, Windows Update pause and Microsoft Store setting.'
        } else {
            Write-Host 'Some items could not be restored. See the log:'
            Write-Host ("  {0}" -f $logPath)
        }
    } else {
        # Remove any leftover rules from an interrupted run.
        try { Disable-HotspotFirewall -LogPath $logPath } catch { }
        Write-Host 'No active protection to restore.'
    }

    if (Test-Path -LiteralPath $dataDir) {
        Remove-Item -LiteralPath $dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Show-SaverStatus {
    $config = $null
    $configError = $null
    try { $config = Read-SaverConfig -Path $configPath } catch { $configError = $_.Exception.Message }

    $state = Read-SaverState -StatePath $statePath
    $ssid = Get-CurrentWifiSsid
    $hotspots = @()
    $pollSeconds = 5
    if ($config) {
        $hotspots = @($config.hotspots)
        $pollSeconds = [int]$config.pollSeconds
    }
    $isHotspot = Test-HotspotMatch -Ssid $ssid -Hotspots $hotspots

    $watcherState = 'not running (run install)'
    $heartbeat = Read-SaverHeartbeat -Path $heartbeatPath
    if ($heartbeat) {
        $age = ((Get-Date).ToUniversalTime() - $heartbeat.Utc).TotalSeconds
        if ($age -lt 0) { $age = 0 }
        $limit = [math]::Max(20, $pollSeconds * 3)
        if ($age -le $limit) {
            $watcherState = 'running (pid {0}, last check {1} s ago)' -f $heartbeat.ProcessId, [math]::Round($age)
        } else {
            $watcherState = 'not running (last check {0} min ago)' -f [math]::Round($age / 60)
        }
    }

    $ruleCount = 0
    try { $ruleCount = @(Get-ExistingHotspotFirewallRules).Count } catch { }

    $pauseText = 'not set'
    $pauseSnap = @(Get-RegistrySnapshot -KeyPath (Get-DefaultPauseKey) -Names @('PauseUpdatesExpiryTime'))
    if ($pauseSnap.Count -gt 0 -and $pauseSnap[0].Exists) {
        $pauseText = "until $($pauseSnap[0].Value)"
    }

    $storeText = 'not set'
    $storeSnap = @(Get-RegistrySnapshot -KeyPath (Get-DefaultStoreKey) -Names @('AutoDownload'))
    if ($storeSnap.Count -gt 0 -and $storeSnap[0].Exists) {
        $storeText = "$($storeSnap[0].Value) (2 = automatic updates off)"
    }

    if ($state.active) {
        $protection = "ACTIVE on `"$($state.hotspot)`" (since $($state.appliedAt))"
    } else {
        $protection = 'off'
    }

    Write-Host ''
    Write-Host 'Hotspot-saver status'
    Write-Host '--------------------'
    Write-Host ("Config file        : {0}" -f $(if ($configError) { "ERROR: $configError" } else { $configPath }))
    Write-Host ("Hotspots           : {0}" -f $(if ($hotspots.Count -gt 0) { $hotspots -join ', ' } else { '(none)' }))
    Write-Host ("Current Wi-Fi SSID : {0}" -f $(if ($ssid) { $ssid } else { '(not connected to Wi-Fi)' }))
    Write-Host ("On a listed hotspot: {0}" -f $(if ($isHotspot) { 'yes' } else { 'no' }))
    Write-Host ("Protection         : {0}" -f $protection)
    Write-Host ("Watcher            : {0}" -f $watcherState)
    Write-Host ("Firewall rules     : {0} active" -f $ruleCount)
    Write-Host ("Windows Update     : {0}" -f $pauseText)
    Write-Host ("Store auto-updates : {0}" -f $storeText)
    Write-Host ("Log file           : {0}" -f $logPath)
    Write-Host ''
}

function Add-Hotspot {
    $ssid = ($Arguments -join ' ').Trim()
    if ($ssid.Length -eq 0) {
        Write-Host 'Usage: add <ssid>'
        exit 1
    }
    $config = Read-SaverConfig -Path $configPath
    $list = @($config.hotspots)
    $exists = $false
    foreach ($h in $list) {
        if ([string]::Equals([string]$h, $ssid, [System.StringComparison]::OrdinalIgnoreCase)) { $exists = $true; break }
    }
    if (-not $exists) {
        $list += $ssid
        $config.hotspots = $list
        Write-SaverConfig -Config $config -Path $configPath
        Write-Host ("Added hotspot: {0}" -f $ssid)
    } else {
        Write-Host ("Hotspot already in config: {0}" -f $ssid)
    }
    Write-Host ("Hotspots: {0}" -f (@($config.hotspots) -join ', '))
}

function Remove-Hotspot {
    $ssid = ($Arguments -join ' ').Trim()
    if ($ssid.Length -eq 0) {
        Write-Host 'Usage: remove <ssid>'
        exit 1
    }
    $config = Read-SaverConfig -Path $configPath
    $kept = @()
    $removed = $false
    foreach ($h in @($config.hotspots)) {
        if ([string]::Equals([string]$h, $ssid, [System.StringComparison]::OrdinalIgnoreCase)) {
            $removed = $true
        } else {
            $kept += [string]$h
        }
    }
    if ($removed) {
        $config.hotspots = $kept
        Write-SaverConfig -Config $config -Path $configPath
        Write-Host ("Removed hotspot: {0}" -f $ssid)
    } else {
        Write-Host ("Hotspot not found: {0}" -f $ssid)
    }
    if ($kept.Count -gt 0) {
        Write-Host ("Hotspots: {0}" -f ($kept -join ', '))
    } else {
        Write-Host 'Hotspots: (none)'
    }
}

function Show-HotspotList {
    $config = Read-SaverConfig -Path $configPath
    $list = @($config.hotspots)
    if ($list.Count -eq 0) {
        Write-Host 'Hotspots: (none)'
    } else {
        foreach ($h in $list) { Write-Host $h }
    }
}

function Start-SaverWatch {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\HotspotSaverWatcher')
    $hasHandle = $false
    try {
        $hasHandle = $mutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $hasHandle = $true
    }
    if (-not $hasHandle) {
        Write-SaverLog -LogPath $logPath -Message 'Watcher already running, this instance exits'
        return
    }

    try {
        Write-SaverLog -LogPath $logPath -Message "Watcher started (pid $PID)"
        Write-SaverHeartbeat -Path $heartbeatPath -ProcessId $PID
        while ($true) {
            $sleepSeconds = 5
            try {
                $config = Read-SaverConfig -Path $configPath
                $sleepSeconds = [int]$config.pollSeconds
                if ($sleepSeconds -lt 1) { $sleepSeconds = 5 }
                Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath | Out-Null
            } catch {
                Write-SaverLog -LogPath $logPath -Message ("Watcher error: " + $_.Exception.Message)
            }
            Write-SaverHeartbeat -Path $heartbeatPath -ProcessId $PID
            Start-Sleep -Seconds $sleepSeconds
        }
    } finally {
        if ($hasHandle) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

$cmd = $Command.ToLowerInvariant()
switch ($cmd) {
    'install' { Install-Saver }
    'uninstall' { Uninstall-Saver }
    'status' { Show-SaverStatus }
    'sync' {
        if (-not (Test-IsAdmin)) {
            Write-Host 'sync needs administrator rights. Run install instead, or use an elevated PowerShell.'
            exit 1
        }
        $config = Read-SaverConfig -Path $configPath
        $state = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath
        if ($state.active) {
            Write-Host ("Protection ACTIVE on `"$($state.hotspot)`"")
        } else {
            Write-Host 'Protection off'
        }
    }
    'watch' { Start-SaverWatch }
    'add' { Add-Hotspot }
    'remove' { Remove-Hotspot }
    'list' { Show-HotspotList }
    'help' { Show-Usage }
    '-h' { Show-Usage }
    '--help' { Show-Usage }
    default {
        Write-Host ("Unknown command: {0}" -f $Command)
        Show-Usage
        exit 1
    }
}
