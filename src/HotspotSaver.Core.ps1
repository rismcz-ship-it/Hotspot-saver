# HotspotSaver.Core.ps1 - core logic for Hotspot-saver.
# Windows PowerShell 5.1 compatible. No external modules.
#
# Dot-source this file from HotspotSaver.ps1 or from tests/Run-Tests.ps1.

function Get-SaverFirewallGroup {
    return 'HotspotSaver'
}

function Get-DefaultPauseKey {
    return 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
}

function Get-DefaultStoreKey {
    return 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
}

function Get-PauseValueNames {
    return @(
        'PauseUpdatesStartTime'
        'PauseUpdatesExpiryTime'
        'PauseFeatureUpdatesStartTime'
        'PauseFeatureUpdatesEndTime'
        'PauseQualityUpdatesStartTime'
        'PauseQualityUpdatesEndTime'
    )
}

function Get-StoreValueNames {
    return @('AutoDownload')
}

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

function Get-DefaultSaverConfig {
    return [pscustomobject]@{
        hotspots              = @()
        pollSeconds           = 5
        pauseWindowsUpdate    = $true
        blockStoreAutoUpdates = $true
        blockedServices       = @('wuauserv', 'DoSvc', 'UsoSvc')
        blockedPrograms       = @()
    }
}

function ConvertTo-StringArray {
    param($Value)
    $out = @()
    foreach ($v in @($Value)) {
        if ($null -eq $v) { continue }
        $text = ([string]$v).Trim()
        if ($text.Length -gt 0) { $out += $text }
    }
    return $out
}

function Read-SaverConfig {
    param([string]$Path)
    $cfg = Get-DefaultSaverConfig
    if (-not (Test-Path -LiteralPath $Path)) { return $cfg }

    $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($text)) { return $cfg }

    try {
        $raw = $text | ConvertFrom-Json
    } catch {
        throw "Config file is not valid JSON: $Path ($($_.Exception.Message))"
    }

    $known = @($cfg.PSObject.Properties.Name)
    foreach ($name in @($raw.PSObject.Properties.Name)) {
        if ($known -notcontains $name) { continue }
        $cfg.$name = $raw.$name
    }

    $cfg.hotspots = @(ConvertTo-StringArray $cfg.hotspots)
    $cfg.blockedServices = @(ConvertTo-StringArray $cfg.blockedServices)
    $cfg.blockedPrograms = @(ConvertTo-StringArray $cfg.blockedPrograms)

    $poll = 0
    if (-not [int]::TryParse([string]$cfg.pollSeconds, [ref]$poll) -or $poll -lt 1) {
        $poll = 5
    }
    $cfg.pollSeconds = $poll
    $cfg.pauseWindowsUpdate = [bool]$cfg.pauseWindowsUpdate
    $cfg.blockStoreAutoUpdates = [bool]$cfg.blockStoreAutoUpdates
    return $cfg
}

function Write-SaverConfig {
    param($Config, [string]$Path)
    $json = $Config | ConvertTo-Json -Depth 6
    $json = $json.Replace('\u0027', "'")
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, $utf8NoBom)
}

# ---------------------------------------------------------------------------
# Wi-Fi detection
# ---------------------------------------------------------------------------

function ConvertFrom-NetshWlanInterfaces {
    param([string[]]$Lines)
    foreach ($line in @($Lines)) {
        if ($null -eq $line) { continue }
        if ($line -match '^\s*SSID\s*:\s*(.+?)\s*$') {
            $ssid = $Matches[1].Trim()
            if ($ssid.Length -gt 0) { return $ssid }
        }
    }
    return $null
}

function Get-CurrentWifiSsid {
    try {
        $lines = & netsh.exe wlan show interfaces 2>$null
        if ($LASTEXITCODE -ne 0 -or $null -eq $lines) { return $null }
        return (ConvertFrom-NetshWlanInterfaces -Lines @($lines))
    } catch {
        return $null
    }
}

function Test-HotspotMatch {
    param([string]$Ssid, $Hotspots)
    if ([string]::IsNullOrWhiteSpace($Ssid)) { return $false }
    $needle = $Ssid.Trim()
    foreach ($h in @($Hotspots)) {
        if ($null -eq $h) { continue }
        $candidate = ([string]$h).Trim()
        if ([string]::Equals($needle, $candidate, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

# ---------------------------------------------------------------------------
# Registry helpers
# ---------------------------------------------------------------------------

function Get-RegistryValueKind {
    param([string]$KeyPath, [string]$Name)
    try {
        $key = Get-Item -LiteralPath $KeyPath -ErrorAction Stop
        return [string]$key.GetValueKind($Name)
    } catch {
        return 'String'
    }
}

function Get-RegistrySnapshot {
    param([string]$KeyPath, [string[]]$Names)
    $item = $null
    if (Test-Path -LiteralPath $KeyPath) {
        $item = Get-ItemProperty -LiteralPath $KeyPath -ErrorAction SilentlyContinue
    }
    $result = @()
    foreach ($name in @($Names)) {
        $exists = $false
        $value = $null
        $kind = $null
        if ($null -ne $item -and @($item.PSObject.Properties.Name) -contains $name) {
            $exists = $true
            $value = $item.$name
            $kind = Get-RegistryValueKind -KeyPath $KeyPath -Name $name
        }
        $result += [pscustomobject]@{ Name = $name; Exists = $exists; Value = $value; Kind = $kind }
    }
    return $result
}

function ConvertTo-ComparableValue {
    param($Value)
    if ($null -eq $Value) { return '' }
    return [string]$Value
}

function Test-RegistrySnapshotEquals {
    param($Actual, $Expected, [string[]]$Names)
    $actualList = @($Actual)
    $expectedList = @($Expected)
    foreach ($exp in $expectedList) {
        if ($Names -and ($Names -notcontains $exp.Name)) { continue }
        $act = $null
        foreach ($a in $actualList) {
            if ($a.Name -eq $exp.Name) { $act = $a; break }
        }
        if ($null -eq $act) { return $false }
        if ([bool]$act.Exists -ne [bool]$exp.Exists) { return $false }
        if ([bool]$exp.Exists) {
            if ((ConvertTo-ComparableValue $act.Value) -ne (ConvertTo-ComparableValue $exp.Value)) {
                return $false
            }
        }
    }
    return $true
}

function Set-RegistrySnapshotValues {
    param([string]$KeyPath, $Values)
    foreach ($v in @($Values)) {
        if (-not [bool]$v.Exists) {
            if (Test-Path -LiteralPath $KeyPath) {
                Remove-ItemProperty -LiteralPath $KeyPath -Name $v.Name -ErrorAction SilentlyContinue
            }
            continue
        }
        if (-not (Test-Path -LiteralPath $KeyPath)) {
            New-Item -Path $KeyPath -Force | Out-Null
        }
        $kind = 'String'
        if ($v.Kind) { $kind = [string]$v.Kind }
        if ($kind -eq 'DWord') {
            Set-ItemProperty -LiteralPath $KeyPath -Name $v.Name -Value ([int]$v.Value) -Type DWord
        } else {
            Set-ItemProperty -LiteralPath $KeyPath -Name $v.Name -Value ([string]$v.Value) -Type String
        }
    }
}

function Get-DesiredPauseValues {
    param([datetime]$Now = (Get-Date))
    $utc = $Now.ToUniversalTime()
    $format = 'yyyy-MM-ddTHH:mm:ssZ'
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $start = $utc.ToString($format, $culture)
    $end = $utc.AddDays(35).ToString($format, $culture)

    $values = @()
    foreach ($name in @(Get-PauseValueNames)) {
        $val = $end
        if ($name -match 'StartTime$') { $val = $start }
        $values += [pscustomobject]@{ Name = $name; Exists = $true; Value = $val; Kind = 'String' }
    }
    return $values
}

function Get-DesiredStoreValues {
    return @([pscustomobject]@{ Name = 'AutoDownload'; Exists = $true; Value = 2; Kind = 'DWord' })
}

function ConvertFrom-PauseTimestamp {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return [datetime]::MinValue }
    $parsed = [datetime]::MinValue
    $ok = [datetime]::TryParseExact(
        $Value,
        'yyyy-MM-ddTHH:mm:ssZ',
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::AdjustToUniversal,
        [ref]$parsed
    )
    if ($ok) { return $parsed }
    return [datetime]::MinValue
}

# ---------------------------------------------------------------------------
# Firewall (Windows Defender Firewall outbound block rules)
# ---------------------------------------------------------------------------

function Get-FirewallRuleSpecs {
    param($Config)
    $group = Get-SaverFirewallGroup
    $specs = @()
    foreach ($svc in @($Config.blockedServices)) {
        $name = ([string]$svc).Trim()
        if ($name.Length -eq 0) { continue }
        $specs += [pscustomobject]@{
            Name        = "$group-$name"
            DisplayName = "$group block service $name"
            Service     = $name
            Program     = $null
        }
    }
    $i = 0
    foreach ($prog in @($Config.blockedPrograms)) {
        $path = ([string]$prog).Trim()
        if ($path.Length -eq 0) { continue }
        $specs += [pscustomobject]@{
            Name        = "$group-program-$i"
            DisplayName = "$group block $path"
            Service     = $null
            Program     = $path
        }
        $i++
    }
    return $specs
}

function Get-ExistingHotspotFirewallRules {
    $group = Get-SaverFirewallGroup
    try {
        return @(Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue)
    } catch {
        return @()
    }
}

function Test-HotspotFirewall {
    param($Config)
    $existingNames = @(Get-ExistingHotspotFirewallRules | ForEach-Object { $_.Name })
    foreach ($spec in @(Get-FirewallRuleSpecs -Config $Config)) {
        if ($spec.Service) {
            if (-not (Get-Service -Name $spec.Service -ErrorAction SilentlyContinue)) { continue }
        } elseif ($spec.Program) {
            if (-not (Test-Path -LiteralPath $spec.Program)) { continue }
        }
        if ($existingNames -notcontains $spec.Name) { return $false }
    }
    return $true
}

function Disable-HotspotFirewall {
    param([string]$LogPath)
    foreach ($rule in @(Get-ExistingHotspotFirewallRules)) {
        try {
            Remove-NetFirewallRule -Name $rule.Name -ErrorAction Stop
        } catch {
            Write-SaverLog -LogPath $LogPath -Message "Firewall: could not remove rule $($rule.Name): $($_.Exception.Message)"
        }
    }
}

function Enable-HotspotFirewall {
    param($Config, [string]$LogPath)
    Disable-HotspotFirewall -LogPath $LogPath
    $group = Get-SaverFirewallGroup
    foreach ($spec in @(Get-FirewallRuleSpecs -Config $Config)) {
        if ($spec.Service) {
            if (-not (Get-Service -Name $spec.Service -ErrorAction SilentlyContinue)) {
                Write-SaverLog -LogPath $LogPath -Message "Firewall: service $($spec.Service) not found, skipped"
                continue
            }
            New-NetFirewallRule -Name $spec.Name -DisplayName $spec.DisplayName -Group $group `
                -Direction Outbound -Action Block -Profile Any -Enabled True `
                -Service $spec.Service -ErrorAction Stop | Out-Null
        } elseif ($spec.Program) {
            if (-not (Test-Path -LiteralPath $spec.Program)) {
                Write-SaverLog -LogPath $LogPath -Message "Firewall: program $($spec.Program) not found, skipped"
                continue
            }
            New-NetFirewallRule -Name $spec.Name -DisplayName $spec.DisplayName -Group $group `
                -Direction Outbound -Action Block -Profile Any -Enabled True `
                -Program $spec.Program -ErrorAction Stop | Out-Null
        }
    }
}

# ---------------------------------------------------------------------------
# State and log files
# ---------------------------------------------------------------------------

function New-SaverState {
    return [pscustomobject]@{
        active     = $false
        hotspot    = $null
        appliedAt  = $null
        updatedAt  = $null
        restoredAt = $null
        pause      = $null
        store      = $null
    }
}

function Read-SaverState {
    param([string]$StatePath)
    if (-not (Test-Path -LiteralPath $StatePath)) { return (New-SaverState) }
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return (New-SaverState)
    }
    $state = New-SaverState
    foreach ($name in @($state.PSObject.Properties.Name)) {
        if (@($raw.PSObject.Properties.Name) -contains $name) {
            $state.$name = $raw.$name
        }
    }
    return $state
}

function Save-SaverState {
    param($State, [string]$StatePath)
    $dir = Split-Path -Parent $StatePath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $State | ConvertTo-Json -Depth 8
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($StatePath, $json + [Environment]::NewLine, $utf8NoBom)
}

function Write-SaverHeartbeat {
    param([string]$Path, [int]$ProcessId)
    if (-not $Path) { return }
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $text = '{0}|{1}' -f $ProcessId, (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($Path, $text, $utf8NoBom)
    } catch {
        # A missing heartbeat must never stop the watcher.
    }
}

function Read-SaverHeartbeat {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $text = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8).Trim()
        $parts = $text -split '\|'
        if ($parts.Count -ne 2) { return $null }
        $hbPid = 0
        if (-not [int]::TryParse($parts[0], [ref]$hbPid)) { return $null }
        $utc = [datetime]::MinValue
        $ok = [datetime]::TryParseExact(
            $parts[1],
            'yyyy-MM-ddTHH:mm:ssZ',
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AdjustToUniversal,
            [ref]$utc
        )
        if (-not $ok) { return $null }
        return [pscustomobject]@{ ProcessId = $hbPid; Utc = $utc }
    } catch {
        return $null
    }
}

function Write-SaverLog {
    param([string]$LogPath, [string]$Message)
    if (-not $LogPath) { return }
    try {
        if (-not (Test-Path -LiteralPath $LogPath)) {
            $dir = Split-Path -Parent $LogPath
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
            }
        }
        if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 512KB)) {
            Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.old') -Force
        }
        $line = '[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    } catch {
        # Logging must never break protection.
    }
}

# ---------------------------------------------------------------------------
# Protection apply / restore
# ---------------------------------------------------------------------------

function Invoke-SaverRestore {
    param(
        $State,
        [string]$LogPath,
        [string]$PauseKey = (Get-DefaultPauseKey),
        [string]$StoreKey = (Get-DefaultStoreKey)
    )
    $ok = $true

    try {
        Disable-HotspotFirewall -LogPath $LogPath
    } catch {
        $ok = $false
        Write-SaverLog -LogPath $LogPath -Message "Restore: firewall rules could not be removed: $($_.Exception.Message)"
    }

    if ($State.pause) {
        try {
            $current = @(Get-RegistrySnapshot -KeyPath $PauseKey -Names @(Get-PauseValueNames))
            if (Test-RegistrySnapshotEquals -Actual $current -Expected @($State.pause.written)) {
                Set-RegistrySnapshotValues -KeyPath $PauseKey -Values @($State.pause.snapshot)
                Write-SaverLog -LogPath $LogPath -Message 'Windows Update pause restored to the previous state'
            } else {
                Write-SaverLog -LogPath $LogPath -Message 'Windows Update pause was changed outside Hotspot-saver, left as is'
            }
        } catch {
            $ok = $false
            Write-SaverLog -LogPath $LogPath -Message "Restore: Windows Update pause failed: $($_.Exception.Message)"
        }
    }

    if ($State.store) {
        try {
            $current = @(Get-RegistrySnapshot -KeyPath $StoreKey -Names @(Get-StoreValueNames))
            if (Test-RegistrySnapshotEquals -Actual $current -Expected @($State.store.written)) {
                Set-RegistrySnapshotValues -KeyPath $StoreKey -Values @($State.store.snapshot)
                Write-SaverLog -LogPath $LogPath -Message 'Microsoft Store auto-update setting restored'
            } else {
                Write-SaverLog -LogPath $LogPath -Message 'Microsoft Store auto-update setting was changed outside Hotspot-saver, left as is'
            }
        } catch {
            $ok = $false
            Write-SaverLog -LogPath $LogPath -Message "Restore: Microsoft Store setting failed: $($_.Exception.Message)"
        }
    }

    return $ok
}

# ---------------------------------------------------------------------------
# Sync: one evaluation of the current Wi-Fi against the config
# ---------------------------------------------------------------------------

function Invoke-SaverSync {
    param(
        $Config,
        [string]$StatePath,
        [string]$LogPath,
        [datetime]$Now = (Get-Date),
        [string]$PauseKey = (Get-DefaultPauseKey),
        [string]$StoreKey = (Get-DefaultStoreKey)
    )

    $ssid = Get-CurrentWifiSsid
    $state = Read-SaverState -StatePath $StatePath
    $isHotspot = Test-HotspotMatch -Ssid $ssid -Hotspots $Config.hotspots
    $stamp = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    if ($isHotspot) {
        $cleanSsid = $ssid.Trim()

        if (-not $state.active) {
            $state = New-SaverState
            $state.active = $true
            $state.hotspot = $cleanSsid
            $state.appliedAt = $stamp
            $state.updatedAt = $stamp

            if ([bool]$Config.pauseWindowsUpdate) {
                $snapshot = @(Get-RegistrySnapshot -KeyPath $PauseKey -Names @(Get-PauseValueNames))
                $written = @(Get-DesiredPauseValues -Now $Now)
                $state.pause = [pscustomobject]@{ snapshot = $snapshot; written = $written }
            }
            if ([bool]$Config.blockStoreAutoUpdates) {
                $snapshot = @(Get-RegistrySnapshot -KeyPath $StoreKey -Names @(Get-StoreValueNames))
                $written = @(Get-DesiredStoreValues)
                $state.store = [pscustomobject]@{ snapshot = $snapshot; written = $written }
            }

            # Save first, so a crash or a failed step can still be restored.
            Save-SaverState -State $state -StatePath $StatePath

            try {
                Enable-HotspotFirewall -Config $Config -LogPath $LogPath
            } catch {
                Write-SaverLog -LogPath $LogPath -Message "Apply: firewall rules failed: $($_.Exception.Message)"
            }
            if ($state.pause) {
                try {
                    Set-RegistrySnapshotValues -KeyPath $PauseKey -Values @($state.pause.written)
                } catch {
                    Write-SaverLog -LogPath $LogPath -Message "Apply: Windows Update pause failed: $($_.Exception.Message)"
                }
            }
            if ($state.store) {
                try {
                    Set-RegistrySnapshotValues -KeyPath $StoreKey -Values @($state.store.written)
                } catch {
                    Write-SaverLog -LogPath $LogPath -Message "Apply: Microsoft Store setting failed: $($_.Exception.Message)"
                }
            }

            Write-SaverLog -LogPath $LogPath -Message "Hotspot `"$cleanSsid`": protection ON"
        } else {
            # Already active: check that everything is still in place (self-heal).
            $changed = $false
            if ($state.hotspot -ne $cleanSsid) {
                $state.hotspot = $cleanSsid
                $changed = $true
            }

            if (-not (Test-HotspotFirewall -Config $Config)) {
                try {
                    Enable-HotspotFirewall -Config $Config -LogPath $LogPath
                    Write-SaverLog -LogPath $LogPath -Message 'Self-heal: firewall rules re-applied'
                    $changed = $true
                } catch {
                    Write-SaverLog -LogPath $LogPath -Message "Self-heal: firewall failed: $($_.Exception.Message)"
                }
            }

            if ($state.pause) {
                $written = @($state.pause.written)
                $expiryEntry = $null
                foreach ($w in $written) {
                    if ($w.Name -eq 'PauseUpdatesExpiryTime') { $expiryEntry = $w; break }
                }
                $expiry = [datetime]::MinValue
                if ($expiryEntry) { $expiry = ConvertFrom-PauseTimestamp -Value ([string]$expiryEntry.Value) }
                if ($expiry -lt $Now.ToUniversalTime().AddDays(30)) {
                    $state.pause.written = @(Get-DesiredPauseValues -Now $Now)
                    $written = @($state.pause.written)
                    $changed = $true
                    Write-SaverLog -LogPath $LogPath -Message 'Windows Update pause renewed'
                }
                $current = @(Get-RegistrySnapshot -KeyPath $PauseKey -Names @(Get-PauseValueNames))
                if (-not (Test-RegistrySnapshotEquals -Actual $current -Expected $written)) {
                    try {
                        Set-RegistrySnapshotValues -KeyPath $PauseKey -Values $written
                        Write-SaverLog -LogPath $LogPath -Message 'Self-heal: Windows Update pause re-applied'
                        $changed = $true
                    } catch {
                        Write-SaverLog -LogPath $LogPath -Message "Self-heal: Windows Update pause failed: $($_.Exception.Message)"
                    }
                }
            }

            if ($state.store) {
                $written = @($state.store.written)
                $current = @(Get-RegistrySnapshot -KeyPath $StoreKey -Names @(Get-StoreValueNames))
                if (-not (Test-RegistrySnapshotEquals -Actual $current -Expected $written)) {
                    try {
                        Set-RegistrySnapshotValues -KeyPath $StoreKey -Values $written
                        Write-SaverLog -LogPath $LogPath -Message 'Self-heal: Microsoft Store setting re-applied'
                        $changed = $true
                    } catch {
                        Write-SaverLog -LogPath $LogPath -Message "Self-heal: Microsoft Store setting failed: $($_.Exception.Message)"
                    }
                }
            }

            if ($changed) {
                $state.updatedAt = $stamp
                Save-SaverState -State $state -StatePath $StatePath
            }
        }
    } elseif ($state.active) {
        $ok = Invoke-SaverRestore -State $state -LogPath $LogPath -PauseKey $PauseKey -StoreKey $StoreKey
        if ($ok) {
            $wasHotspot = $state.hotspot
            $state.active = $false
            $state.hotspot = $null
            $state.pause = $null
            $state.store = $null
            $state.restoredAt = $stamp
            $state.updatedAt = $stamp
            Save-SaverState -State $state -StatePath $StatePath
            Write-SaverLog -LogPath $LogPath -Message "Hotspot `"$wasHotspot`": protection OFF (restored)"
        }
    }

    return $state
}
