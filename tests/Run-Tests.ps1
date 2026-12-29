#Requires -Version 5.1
# Tests for Hotspot-saver. Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
# No administrator rights and no Pester needed.

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'src\HotspotSaver.Core.ps1')

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:Passed++
    } else {
        $script:Failed++
        Write-Host ("FAIL: " + $Message) -ForegroundColor Red
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ([string]$Actual -eq [string]$Expected) {
        $script:Passed++
    } else {
        $script:Failed++
        Write-Host ("FAIL: {0} (expected '{1}', got '{2}')" -f $Message, $Expected, $Actual) -ForegroundColor Red
    }
}

$workDir = Join-Path $env:TEMP ('HotspotSaverTests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$regRoot = 'HKCU:\Software\HotspotSaverTests'

try {
    # -----------------------------------------------------------------------
    # netsh parsing
    # -----------------------------------------------------------------------
    $connected = @(
        ''
        'There is 1 interface on the system:'
        ''
        '    Name                   : Wi-Fi'
        '    Description            : Intel(R) Wi-Fi 6 AX201 160MHz'
        '    State                  : connected'
        '    SSID                   : Richard''s S24'
        '    AP BSSID               : c6:d8:4e:21:f1:e9'
        '    Profile                : Richard''s S24'
    )
    Assert-Equal (ConvertFrom-NetshWlanInterfaces -Lines $connected) "Richard's S24" 'Parses connected SSID'

    $colon = @('    SSID : My:Net   ', '    BSSID : aa:bb:cc:dd:ee:ff')
    Assert-Equal (ConvertFrom-NetshWlanInterfaces -Lines $colon) 'My:Net' 'Parses SSID with colon and trims'

    $bssidOnly = @('    AP BSSID : c6:d8:4e:21:f1:e9')
    Assert-True ($null -eq (ConvertFrom-NetshWlanInterfaces -Lines $bssidOnly)) 'BSSID line is not an SSID'

    $disconnected = @('    State : disconnected', '    Profile : Home')
    Assert-True ($null -eq (ConvertFrom-NetshWlanInterfaces -Lines $disconnected)) 'Disconnected gives null'

    $noWifi = @('There is no wireless interface on the system.')
    Assert-True ($null -eq (ConvertFrom-NetshWlanInterfaces -Lines $noWifi)) 'No wireless interface gives null'

    # -----------------------------------------------------------------------
    # hotspot matching
    # -----------------------------------------------------------------------
    $hotspots = @("Richard's S24", 'Cafe Hotspot')
    Assert-True (Test-HotspotMatch -Ssid "Richard's S24" -Hotspots $hotspots) 'Exact hotspot matches'
    Assert-True (Test-HotspotMatch -Ssid "  richard's s24  " -Hotspots $hotspots) 'Match is trimmed and case-insensitive'
    Assert-True (-not (Test-HotspotMatch -Ssid 'Richard' -Hotspots $hotspots)) 'Partial name does not match'
    Assert-True (-not (Test-HotspotMatch -Ssid '' -Hotspots $hotspots)) 'Empty SSID does not match'
    Assert-True (-not (Test-HotspotMatch -Ssid $null -Hotspots $hotspots)) 'Null SSID does not match'
    Assert-True (-not (Test-HotspotMatch -Ssid 'HomeWiFi' -Hotspots $hotspots)) 'Other network does not match'

    # -----------------------------------------------------------------------
    # config
    # -----------------------------------------------------------------------
    $defaults = Read-SaverConfig -Path (Join-Path $workDir 'missing.json')
    Assert-Equal (@($defaults.hotspots).Count) 0 'Missing config gives empty hotspots'
    Assert-Equal $defaults.pollSeconds 5 'Missing config gives default poll seconds'
    Assert-Equal (@($defaults.blockedServices) -join ',') 'wuauserv,DoSvc,UsoSvc' 'Default blocked services'
    Assert-True ([bool]$defaults.pauseWindowsUpdate) 'Pause Windows Update is on by default'
    Assert-True ([bool]$defaults.blockStoreAutoUpdates) 'Store block is on by default'

    $partialPath = Join-Path $workDir 'partial.json'
    [System.IO.File]::WriteAllText($partialPath, '{ "hotspots": [" Cafe ", ""], "pollSeconds": 0, "unknown": 1 }')
    $partial = Read-SaverConfig -Path $partialPath
    Assert-Equal (@($partial.hotspots) -join '|') 'Cafe' 'Hotspot list is trimmed and empty names dropped'
    Assert-Equal $partial.pollSeconds 5 'Invalid pollSeconds falls back to 5'

    $badPath = Join-Path $workDir 'bad.json'
    [System.IO.File]::WriteAllText($badPath, '{ not json')
    $threw = $false
    try { Read-SaverConfig -Path $badPath | Out-Null } catch { $threw = $true }
    Assert-True $threw 'Invalid JSON throws'

    $roundTripPath = Join-Path $workDir 'config.json'
    $single = Get-DefaultSaverConfig
    $single.hotspots = @("Richard's S24")
    $single.blockedPrograms = @('C:\Tools\updater.exe')
    Write-SaverConfig -Config $single -Path $roundTripPath
    $roundTrip = Read-SaverConfig -Path $roundTripPath
    Assert-Equal (@($roundTrip.hotspots).Count) 1 'Single hotspot survives write and read as an array'
    Assert-Equal $roundTrip.hotspots[0] "Richard's S24" 'Hotspot name with apostrophe survives JSON'
    Assert-Equal $roundTrip.blockedPrograms[0] 'C:\Tools\updater.exe' 'Blocked program path survives JSON'

    # -----------------------------------------------------------------------
    # pause values
    # -----------------------------------------------------------------------
    $now = [datetime]::Parse('2026-12-29T16:00:00Z', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    $desired = @(Get-DesiredPauseValues -Now $now)
    Assert-Equal $desired.Count 6 'Six pause values are written'
    $byName = @{}
    foreach ($d in $desired) { $byName[$d.Name] = $d.Value }
    Assert-Equal $byName['PauseUpdatesStartTime'] '2026-12-29T16:00:00Z' 'Pause start time is now in UTC'
    Assert-Equal $byName['PauseUpdatesExpiryTime'] '2027-02-02T16:00:00Z' 'Pause expiry is now + 35 days'
    Assert-Equal $byName['PauseFeatureUpdatesStartTime'] '2026-12-29T16:00:00Z' 'Feature pause start time'
    Assert-Equal $byName['PauseQualityUpdatesEndTime'] '2027-02-02T16:00:00Z' 'Quality pause end time'

    $parsed = ConvertFrom-PauseTimestamp -Value '2027-02-02T16:00:00Z'
    Assert-Equal $parsed.ToString('yyyy-MM-ddTHH:mm:ssZ') '2027-02-02T16:00:00Z' 'Pause timestamp parses as UTC'
    Assert-Equal (ConvertFrom-PauseTimestamp -Value 'garbage') ([datetime]::MinValue) 'Bad pause timestamp gives MinValue'

    # -----------------------------------------------------------------------
    # registry snapshot, compare, restore
    # -----------------------------------------------------------------------
    $regTest = Join-Path $regRoot 'Reg'
    New-Item -Path $regTest -Force | Out-Null
    Set-ItemProperty -Path $regTest -Name 'S' -Value 'hello' -Type String
    Set-ItemProperty -Path $regTest -Name 'D' -Value 4 -Type DWord

    $names = @('S', 'D', 'Missing')
    $snapshot = @(Get-RegistrySnapshot -KeyPath $regTest -Names $names)
    Assert-Equal $snapshot.Count 3 'Snapshot has one entry per name'
    Assert-True ([bool]($snapshot | Where-Object { $_.Name -eq 'S' }).Exists) 'Existing string value is found'
    Assert-Equal ($snapshot | Where-Object { $_.Name -eq 'S' }).Kind 'String' 'String kind is detected'
    Assert-Equal ($snapshot | Where-Object { $_.Name -eq 'D' }).Kind 'DWord' 'DWord kind is detected'
    Assert-True (-not [bool]($snapshot | Where-Object { $_.Name -eq 'Missing' }).Exists) 'Missing value is marked absent'

    $changed = @(
        [pscustomobject]@{ Name = 'S'; Exists = $true; Value = 'new'; Kind = 'String' }
        [pscustomobject]@{ Name = 'D'; Exists = $true; Value = 9; Kind = 'DWord' }
        [pscustomobject]@{ Name = 'Missing'; Exists = $true; Value = 'added'; Kind = 'String' }
    )
    Set-RegistrySnapshotValues -KeyPath $regTest -Values $changed
    Assert-True (-not (Test-RegistrySnapshotEquals -Actual (Get-RegistrySnapshot -KeyPath $regTest -Names $names) -Expected $snapshot)) 'Changed state differs from snapshot'

    Set-RegistrySnapshotValues -KeyPath $regTest -Values $changed
    $current = @(Get-RegistrySnapshot -KeyPath $regTest -Names $names)
    Assert-True (Test-RegistrySnapshotEquals -Actual $current -Expected $changed) 'Same state equals expected'

    Set-RegistrySnapshotValues -KeyPath $regTest -Values $snapshot
    $afterRestore = @(Get-RegistrySnapshot -KeyPath $regTest -Names $names)
    Assert-Equal ($afterRestore | Where-Object { $_.Name -eq 'S' }).Value 'hello' 'String value restored'
    Assert-Equal ($afterRestore | Where-Object { $_.Name -eq 'D' }).Value 4 'DWord value restored'
    Assert-True (-not [bool]($afterRestore | Where-Object { $_.Name -eq 'Missing' }).Exists) 'Value added by the tool is removed'

    $missingKey = Join-Path $regRoot 'DoesNotExist'
    $missingSnap = @(Get-RegistrySnapshot -KeyPath $missingKey -Names @('A', 'B'))
    Assert-True ($null -ne $missingSnap -and $missingSnap.Count -eq 2) 'Snapshot of missing key still returns entries'
    Assert-True (-not [bool]$missingSnap[0].Exists) 'Missing key values are marked absent'

    # -----------------------------------------------------------------------
    # watcher heartbeat
    # -----------------------------------------------------------------------
    $heartbeatPath = Join-Path $workDir 'heartbeat.txt'
    Assert-True ($null -eq (Read-SaverHeartbeat -Path $heartbeatPath)) 'Missing heartbeat reads as null'
    Write-SaverHeartbeat -Path $heartbeatPath -ProcessId 4242
    $heartbeat = Read-SaverHeartbeat -Path $heartbeatPath
    Assert-True ($null -ne $heartbeat) 'Heartbeat is written and read'
    Assert-Equal $heartbeat.ProcessId 4242 'Heartbeat keeps the process id'
    Assert-True ([math]::Abs(((Get-Date).ToUniversalTime() - $heartbeat.Utc).TotalSeconds) -lt 10) 'Heartbeat timestamp is current UTC'
    [System.IO.File]::WriteAllText($heartbeatPath, 'garbage')
    Assert-True ($null -eq (Read-SaverHeartbeat -Path $heartbeatPath)) 'Bad heartbeat file reads as null'

    # -----------------------------------------------------------------------
    # sync lifecycle with mocked Wi-Fi and firewall
    # -----------------------------------------------------------------------
    $script:MockSsid = $null
    $script:MockFirewallOn = $false
    function Get-CurrentWifiSsid { return $script:MockSsid }
    function Enable-HotspotFirewall { param($Config, [string]$LogPath) $script:MockFirewallOn = $true }
    function Disable-HotspotFirewall { param([string]$LogPath) $script:MockFirewallOn = $false }
    function Test-HotspotFirewall { param($Config) return $script:MockFirewallOn }

    $statePath = Join-Path $workDir 'state.json'
    $logPath = Join-Path $workDir 'test.log'
    $pauseKey = Join-Path $regRoot 'Pause'
    $storeKey = Join-Path $regRoot 'Store'

    New-Item -Path $pauseKey -Force | Out-Null
    Set-ItemProperty -Path $pauseKey -Name 'PauseUpdatesStartTime' -Value '2026-12-29T13:40:02Z' -Type String
    Set-ItemProperty -Path $pauseKey -Name 'PauseUpdatesExpiryTime' -Value '2027-02-02T13:40:02Z' -Type String
    Set-ItemProperty -Path $pauseKey -Name 'OtherValue' -Value 'keep' -Type String

    $config = Get-DefaultSaverConfig
    $config.hotspots = @("Richard's S24")

    $script:MockSsid = "Richard's S24"
    $state = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-True ([bool]$state.active) 'Connecting to the hotspot activates protection'
    Assert-True $script:MockFirewallOn 'Firewall block is enabled on hotspot'
    Assert-Equal (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json).active $true 'Active state is saved to disk'

    $pauseNow = @{}
    foreach ($e in @(Get-RegistrySnapshot -KeyPath $pauseKey -Names @(Get-PauseValueNames))) { $pauseNow[$e.Name] = $e }
    Assert-Equal $pauseNow['PauseUpdatesStartTime'].Value '2026-12-29T16:00:00Z' 'Pause start is set on hotspot'
    Assert-Equal $pauseNow['PauseUpdatesExpiryTime'].Value '2027-02-02T16:00:00Z' 'Pause expiry is set on hotspot'
    Assert-Equal $pauseNow['PauseQualityUpdatesEndTime'].Value '2027-02-02T16:00:00Z' 'Quality pause end is set on hotspot'
    Assert-True ($pauseNow['PauseUpdatesStartTime'].Kind -eq 'String') 'Pause value is stored as a string'
    Assert-Equal (Get-ItemProperty -Path $pauseKey -Name 'OtherValue').OtherValue 'keep' 'Unrelated registry value is untouched'

    $storeAfterApply = @(Get-RegistrySnapshot -KeyPath $storeKey -Names @('AutoDownload'))
    Assert-True ([bool]$storeAfterApply[0].Exists) 'Store AutoDownload is set on hotspot'
    Assert-Equal $storeAfterApply[0].Value 2 'Store AutoDownload is 2'
    Assert-Equal $storeAfterApply[0].Kind 'DWord' 'Store AutoDownload is a DWord'

    # A second sync on the hotspot must not rewrite or lose the snapshot.
    $stateAgain = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-True ([bool]$stateAgain.active) 'Repeated sync stays active'
    Assert-Equal (@($stateAgain.pause.snapshot).Count) 6 'Original pause snapshot is kept across syncs'

    # Self-heal: someone removes the Store policy while still on the hotspot.
    Remove-ItemProperty -Path $storeKey -Name 'AutoDownload'
    $healed = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-Equal (Get-ItemProperty -Path $storeKey -Name 'AutoDownload').AutoDownload 2 'Store policy is re-applied on the hotspot'
    Assert-True ([bool]$healed.active) 'State stays active after self-heal'

    # Move to a normal Wi-Fi: everything goes back.
    $script:MockSsid = 'HomeWiFi'
    $stateOff = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-True (-not [bool]$stateOff.active) 'Leaving the hotspot turns protection off'
    Assert-True (-not $script:MockFirewallOn) 'Firewall block is disabled when protection is off'

    $pauseBack = @{}
    foreach ($e in @(Get-RegistrySnapshot -KeyPath $pauseKey -Names @(Get-PauseValueNames))) { $pauseBack[$e.Name] = $e }
    Assert-Equal $pauseBack['PauseUpdatesStartTime'].Value '2026-12-29T13:40:02Z' 'Original pause start is restored'
    Assert-Equal $pauseBack['PauseUpdatesExpiryTime'].Value '2027-02-02T13:40:02Z' 'Original pause expiry is restored'
    Assert-True (-not [bool]$pauseBack['PauseQualityUpdatesEndTime'].Exists) 'Pause value added by the tool is removed on restore'
    Assert-Equal (Get-ItemProperty -Path $pauseKey -Name 'OtherValue').OtherValue 'keep' 'Unrelated registry value is still untouched'

    $storeBack = @(Get-RegistrySnapshot -KeyPath $storeKey -Names @('AutoDownload'))
    Assert-True (-not [bool]$storeBack[0].Exists) 'Store AutoDownload is removed when it did not exist before'

    # On a normal Wi-Fi, sync must do nothing.
    $stateIdle = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-True (-not [bool]$stateIdle.active) 'Stays off on normal Wi-Fi'

    # If the user changes the pause manually while protected, restore leaves it alone.
    $script:MockSsid = "Richard's S24"
    Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey | Out-Null
    Set-ItemProperty -Path $pauseKey -Name 'PauseUpdatesExpiryTime' -Value '2027-01-15T00:00:00Z' -Type String
    $script:MockSsid = 'HomeWiFi'
    $stateManual = Invoke-SaverSync -Config $config -StatePath $statePath -LogPath $logPath -Now $now -PauseKey $pauseKey -StoreKey $storeKey
    Assert-True (-not [bool]$stateManual.active) 'Protection still turns off after a manual edit'
    Assert-Equal (Get-ItemProperty -Path $pauseKey -Name 'PauseUpdatesExpiryTime').PauseUpdatesExpiryTime '2027-01-15T00:00:00Z' 'Manual pause edit is not overwritten on restore'
    $storeManualBack = @(Get-RegistrySnapshot -KeyPath $storeKey -Names @('AutoDownload'))
    Assert-True (-not [bool]$storeManualBack[0].Exists) 'Store policy is still restored after a manual pause edit'

    Assert-True (Test-Path -LiteralPath $logPath) 'Log file is written'
    $logText = Get-Content -LiteralPath $logPath -Raw
    Assert-True ($logText -match 'protection ON') 'Log records protection ON'
    Assert-True ($logText -match 'protection OFF') 'Log records protection OFF'
} finally {
    if (Test-Path -LiteralPath $regRoot) {
        Remove-Item -LiteralPath $regRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host ("Passed: {0}  Failed: {1}" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
exit 0
